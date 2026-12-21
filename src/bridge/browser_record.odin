package main

import "base:runtime"

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

// Recording a browser session's tab to MP4 (`ham-ctl browser record start|stop`,
// docs/shared-browser.md "Recording a tab").
//
// A recording tees the session's own screencast: it never starts a second one.
// While a recording captures, the session worker keeps the screencast running
// (with or without viewers) at full size and still quality, and writes each
// frame it receives as a JPEG with its arrival time into a directory under
// the bridge's browser state (<profile parent>/recordings/<session id>). Stop
// encodes those frames with ffmpeg into an H.264 MP4 with variable frame rate:
// every frame lasts until the next one arrived, so a page that does not move
// costs one frame, and the video lasts exactly as long as the capture.
//
// Limits: one recording per session, BROWSER_RECORD_MAX_PER_BRIDGE per bridge,
// a capture time limit (--max-seconds, default 120, at most 600) and a disk cap
// on the frames. Reaching a limit stops the capture; stop still encodes what
// was captured. Frame directories are removed on stop, when the session ends
// and when the bridge starts.

BROWSER_RECORD_DEFAULT_SECONDS :: 120
BROWSER_RECORD_MAX_SECONDS :: 600
BROWSER_RECORD_MAX_PER_BRIDGE :: 2
// Frames on disk per recording. A busy 1280x800 page at full quality is about
// 100-200 KiB a frame, so this holds several minutes of constant motion.
BROWSER_RECORD_MAX_DISK :: 512 * 1024 * 1024
// The MP4 goes back to ham-ctl base64 in one local reply (64 MiB line cap).
// The encoder's bitrate is capped from the capture's length so that every
// capture the limits allow fits (browser_record_max_kbps); a video that still
// comes out larger is kept on disk and its path returned instead.
BROWSER_RECORD_MAX_OUTPUT :: 40 * 1024 * 1024
// Videos too large for the reply, beside the frames under recordings/.
BROWSER_RECORD_KEPT_DIR :: "kept"
// Bitrate cap bounds, in kbit/s. The floor is only reached past ten minutes.
BROWSER_RECORD_MIN_KBPS :: 150
BROWSER_RECORD_MAX_KBPS :: 8000
BROWSER_RECORD_ENCODE_TIMEOUT :: 5 * time.Minute
BROWSER_RECORD_DIR :: "recordings"
// H.264 encoders in order of preference; the second is a fallback for ffmpeg
// builds without libx264.
BROWSER_RECORD_ENCODERS :: [?]string{"libx264", "libopenh264"}

// Why a capture stopped before `record stop`.
BROWSER_RECORD_STOPPED_TIME :: "max_seconds"
BROWSER_RECORD_STOPPED_DISK :: "disk"
BROWSER_RECORD_STOPPED_WRITE :: "write_failed"

// One recording. The session holds it under browser_mu (Browser_Session.recording);
// its own fields are guarded by mu, which is taken after browser_mu and never
// before it. Strings and the frame list are heap-owned.
Browser_Recording :: struct {
	mu: sync.Mutex,
	dir, encoder: string,
	started: time.Tick,
	limit: time.Duration,
	offsets: [dynamic]i64, // Milliseconds since start; frame i is f<i>.jpg.
	bytes: int,
	width, height: int, // Pixel size of the first frame.
	stopped: string, // A BROWSER_RECORD_STOPPED_* reason once the capture stopped early.
	end_ms: i64, // When the capture stopped early.
}

browser_record_free :: proc(r: ^Browser_Recording) {
	if r == nil do return
	delete(r.dir, runtime.heap_allocator())
	delete(r.encoder, runtime.heap_allocator())
	delete(r.offsets)
	free(r, runtime.heap_allocator())
}

// Removes a recording's frames and frees it. The caller owns r: it is no
// longer reachable from any session.
browser_record_discard :: proc(r: ^Browser_Recording) {
	if r == nil do return
	if r.dir != "" do _ = os.remove_all(r.dir)
	browser_record_free(r)
}

// Where recordings of a browser profile live: beside the profile directory,
// in the bridge's browser state.
browser_record_root :: proc(profile: string, allocator := context.allocator) -> string {
	if profile == "" do return ""
	parent: string
	{
		context.allocator = context.temp_allocator
		parent = filepath.dir(profile)
	}
	joined, err := filepath.join({parent, BROWSER_RECORD_DIR}, allocator)
	return "" if err != nil else joined
}

// Frames left by a bridge that stopped while recording belong to nobody.
browser_record_startup_cleanup :: proc() {
	profile := bridge_browser_profile_dir(bridge_config.data_dir, bridge_config.daemon_id)
	if profile == "" do return
	defer delete(profile)
	browser_record_remove_all(profile)
}

// Removes every recording kept beside profile.
browser_record_remove_all :: proc(profile: string) {
	root := browser_record_root(profile, context.temp_allocator)
	if root != "" && os.exists(root) do _ = os.remove_all(root)
}

// The ffmpeg binary: [bridge].video_encoder when set (it must exist), else
// ffmpeg on PATH.
browser_record_encoder_resolve :: proc(configured: string, lookup: Browser_Binary_Lookup = bridge_runtime_find_on_path,
	allocator := context.allocator) -> (binary, problem: string) {
	if configured != "" {
		expanded := bridge_expand_home(configured)
		defer if raw_data(expanded) != raw_data(configured) do delete(expanded)
		if !browser_file_exists(expanded) do return "", "[bridge] video_encoder is set but is not an existing file"
		return strings.clone(expanded, allocator), ""
	}
	found := lookup("ffmpeg")
	if found == "" do return "", "ffmpeg is not installed: put ffmpeg on the bridge's PATH or set [bridge] video_encoder to its path"
	defer delete(found)
	return strings.clone(found, allocator), ""
}

// ---- Start and stop (agent.browser.record_start / record_stop) -----------

browser_record_seconds :: proc(requested: int) -> (seconds: int, ok: bool) {
	if requested == 0 do return BROWSER_RECORD_DEFAULT_SECONDS, true
	if requested < 0 || requested > BROWSER_RECORD_MAX_SECONDS do return 0, false
	return requested, true
}

// bridge_profile: the bridge's shared-browser profile, where a desktop
// session's frames go (it has no profile of its own); empty resolves it from
// the bridge config. Tests pass a fixture path.
browser_record_start :: proc(p: Browser_Agent_Params, caller: Browser_Agent_Caller, configured_encoder: string,
	lookup: Browser_Binary_Lookup = bridge_runtime_find_on_path, bridge_profile := "") -> (data, code, message: string) {
	seconds, seconds_ok := browser_record_seconds(p.max_seconds)
	if !seconds_ok do return "", "bad_request", fmt.tprintf("--max-seconds is 1 to %d", BROWSER_RECORD_MAX_SECONDS)
	encoder, problem := browser_record_encoder_resolve(configured_encoder, lookup, runtime.heap_allocator())
	if encoder == "" do return "", "encoder_missing", problem
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_locked(p.session_id)
	if !browser_agent_visible_locked(s, caller) {
		delete(encoder, runtime.heap_allocator())
		return "", "not_found", "no such browser session (see `ham-ctl browser tabs`)"
	}
	profile := s.cdp_profile
	if s.desktop {
		// A desktop webview is reached through the desktop app's relay, so it has
		// no shared-browser profile (cdp_profile stays empty). Its worker runs the
		// same screencast through the relay; the frames go beside the bridge's own
		// profile, so startup cleanup covers them too. Ready once the app bound it.
		if s.target == "" {
			delete(encoder, runtime.heap_allocator())
			return "", "not_ready", "the desktop app has not shown this tab yet; try again in a moment"
		}
		profile = bridge_profile
		if profile == "" {
			resolved := bridge_browser_profile_dir(bridge_config.data_dir, bridge_config.daemon_id)
			profile = strings.clone(resolved, context.temp_allocator)
			delete(resolved)
		}
	} else if profile == "" {
		// Listed, but its worker has not reached the browser yet.
		delete(encoder, runtime.heap_allocator())
		return "", "not_ready", "this tab is not ready to record yet; try again in a moment"
	}
	if s.recording != nil {
		delete(encoder, runtime.heap_allocator())
		return "", "busy", "this tab is already being recorded; stop that recording first"
	}
	running := 0
	for other in browser_sessions do if other != nil && other.recording != nil do running += 1
	if running >= BROWSER_RECORD_MAX_PER_BRIDGE {
		delete(encoder, runtime.heap_allocator())
		return "", "limit", fmt.tprintf("%d recordings are already running on this bridge; stop one first", BROWSER_RECORD_MAX_PER_BRIDGE)
	}
	root := browser_record_root(profile, context.temp_allocator)
	dir, join_err := filepath.join({root, s.id}, runtime.heap_allocator())
	if root == "" || join_err != nil {
		delete(encoder, runtime.heap_allocator())
		return "", "unavailable", "no place to keep the recording"
	}
	_ = os.remove_all(dir)
	if err := os.make_directory_all(dir); err != nil {
		delete(dir, runtime.heap_allocator())
		delete(encoder, runtime.heap_allocator())
		return "", "unavailable", "could not create the recording directory"
	}
	r := new(Browser_Recording, runtime.heap_allocator())
	r.dir, r.encoder = dir, encoder
	r.offsets = make([dynamic]i64, runtime.heap_allocator())
	r.started, r.limit = time.tick_now(), time.Duration(seconds) * time.Second
	s.recording = r
	s.record_live = true
	s.record_generation += 1 // The worker restarts the screencast for the recording.
	encoded, _ := json.marshal(struct {recording: bool, max_seconds: int}{true, seconds})
	return string(encoded), "", ""
}

Browser_Record_Result :: struct {
	data: string, // Base64 MP4, or "" when the video was too large for the reply:
	path: string, // then it is kept here, on the bridge's disk.
	bytes, frames, width, height: int,
	duration_ms: i64,
	stopped_early: string, // A BROWSER_RECORD_STOPPED_* reason, or "".
	url, title: string,
}

browser_record_stop :: proc(p: Browser_Agent_Params, caller: Browser_Agent_Caller) -> (data, code, message: string) {
	sync.mutex_lock(&browser_mu)
	s := browser_find_locked(p.session_id)
	if !browser_agent_visible_locked(s, caller) {
		sync.mutex_unlock(&browser_mu)
		return "", "not_found", "no such browser session (see `ham-ctl browser tabs`)"
	}
	r := s.recording
	if r == nil {
		sync.mutex_unlock(&browser_mu)
		return "", "not_recording", "this tab is not being recorded; start with `ham-ctl browser record start`"
	}
	url, title := strings.clone(s.state.url), strings.clone(s.state.title)
	s.recording = nil
	s.record_live = false
	s.record_generation += 1 // Back to the viewers' screencast (or none).
	sync.mutex_unlock(&browser_mu)
	// A frame being written finishes first; after that nothing else holds r.
	sync.mutex_lock(&r.mu)
	sync.mutex_unlock(&r.mu)
	defer browser_record_discard(r)
	end_ms := r.end_ms
	if r.stopped == "" do end_ms = i64(min(time.tick_since(r.started), r.limit) / time.Millisecond)
	if len(r.offsets) == 0 do return "", "no_frames", "the tab showed no frames while recording"
	mp4: []byte
	kept: string
	size: int
	if mp4, kept, size, code, message = browser_record_encode(r, end_ms); code != "" do return
	if kept != "" && bridge_sandbox_request_is_channel() {
		// A sandbox box has no view of the bridge's disk, and gets no host path.
		_ = os.remove(kept)
		return "", "too_large", "the recording is too large to return to a sandbox; record a shorter clip"
	}
	result := Browser_Record_Result{
		data = base64.encode(mp4) if kept == "" else "", path = kept, bytes = size, frames = len(r.offsets),
		width = browser_record_even(r.width), height = browser_record_even(r.height),
		duration_ms = end_ms, stopped_early = r.stopped, url = url, title = title,
	}
	encoded, _ := json.marshal(result)
	return string(encoded), "", ""
}

// ---- Capture (session worker) ------------------------------------------------

// Tees one screencast frame (base64 JPEG) into the session's recording.
// Returns true when this frame ended the capture (a limit was reached): the
// worker then returns the screencast to what viewers need.
browser_record_frame :: proc(s: ^Browser_Session, encoded: string, now: time.Tick) -> (capture_ended: bool) {
	sync.mutex_lock(&browser_mu)
	r := s.recording
	// A frame taken during a full-page capture shows a layout nobody sees.
	if r == nil || !s.record_live || s.capture_holds > 0 {
		sync.mutex_unlock(&browser_mu)
		return false
	}
	sync.mutex_lock(&r.mu)
	sync.mutex_unlock(&browser_mu)
	ended := browser_record_add(r, encoded, now)
	sync.mutex_unlock(&r.mu)
	if ended {
		// Compared, never dereferenced: a stop may have taken r meanwhile.
		sync.mutex_lock(&browser_mu)
		if s.recording == r && s.record_live {
			s.record_live = false
			s.record_generation += 1
		}
		sync.mutex_unlock(&browser_mu)
	}
	return ended
}

// Ends a capture whose time ran out while the page showed no new frames.
// Called by the worker with browser_mu held.
browser_record_expire_locked :: proc(s: ^Browser_Session, now: time.Tick) {
	r := s.recording
	if r == nil || !s.record_live do return
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)
	if r.stopped == "" && time.tick_diff(r.started, now) < r.limit do return
	if r.stopped == "" {
		r.stopped = BROWSER_RECORD_STOPPED_TIME
		r.end_ms = i64(r.limit / time.Millisecond)
	}
	s.record_live = false
	s.record_generation += 1
}

// Adds one frame (r.mu held). Returns true when the capture stopped.
browser_record_add :: proc(r: ^Browser_Recording, encoded: string, now: time.Tick) -> (stopped: bool) {
	if r.stopped != "" do return false
	elapsed := time.tick_diff(r.started, now)
	if elapsed >= r.limit {
		r.stopped, r.end_ms = BROWSER_RECORD_STOPPED_TIME, i64(r.limit / time.Millisecond)
		return true
	}
	ms := i64(elapsed / time.Millisecond)
	if r.bytes + len(encoded) / 4 * 3 > BROWSER_RECORD_MAX_DISK {
		r.stopped, r.end_ms = BROWSER_RECORD_STOPPED_DISK, ms
		return true
	}
	jpeg, err := base64.decode(encoded, allocator = context.temp_allocator)
	if err != nil || len(jpeg) == 0 do return false // Not a frame; skip it.
	width, height, is_jpeg := browser_jpeg_size(jpeg)
	if !is_jpeg do return false
	// Two frames in the same millisecond: the newer one replaces the older.
	index := len(r.offsets)
	if index > 0 && r.offsets[index - 1] >= ms do index -= 1
	if write_err := os.write_entire_file(browser_record_frame_path(r.dir, index), jpeg); write_err != nil {
		r.stopped, r.end_ms = BROWSER_RECORD_STOPPED_WRITE, ms
		return true
	}
	if index == len(r.offsets) {
		append(&r.offsets, ms)
	}
	if index == 0 do r.width, r.height = width, height
	r.bytes += len(jpeg)
	return false
}

browser_record_frame_name :: proc(index: int) -> string {
	return fmt.tprintf("f%06d.jpg", index)
}

browser_record_frame_path :: proc(dir: string, index: int) -> string {
	return strings.concatenate({dir, "/", browser_record_frame_name(index)}, context.temp_allocator)
}

// The pixel size of a JPEG from its start-of-frame marker.
browser_jpeg_size :: proc(data: []byte) -> (width, height: int, ok: bool) {
	if len(data) < 4 || data[0] != 0xff || data[1] != 0xd8 do return 0, 0, false
	i := 2
	for i + 4 <= len(data) {
		if data[i] != 0xff { i += 1; continue }
		marker := data[i + 1]
		if marker == 0xff { i += 1; continue }
		if marker == 0xd8 || marker == 0x01 || marker >= 0xd0 && marker <= 0xd7 { i += 2; continue }
		length := int(data[i + 2]) << 8 | int(data[i + 3])
		if length < 2 do return 0, 0, false
		switch marker {
		case 0xc0 ..= 0xc3, 0xc5 ..= 0xc7, 0xc9 ..= 0xcb, 0xcd ..= 0xcf:
			if i + 9 > len(data) do return 0, 0, false
			height = int(data[i + 5]) << 8 | int(data[i + 6])
			width = int(data[i + 7]) << 8 | int(data[i + 8])
			return width, height, width > 0 && height > 0
		case 0xd9, 0xda:
			return 0, 0, false // End of image or start of scan before any frame header.
		}
		i += 2 + length
	}
	return 0, 0, false
}

// ---- Encoding ------------------------------------------------------------------

browser_record_even :: proc(n: int) -> int {
	return max(2, n - n % 2)
}

// The ffconcat list: each frame lasts until the next one arrived and the last
// until end_ms. Every entry reads its JPEG at a 1000 fps time base, so
// durations keep their milliseconds. The last frame is listed once more,
// because the concat demuxer drops the duration of the final entry.
browser_record_concat_list :: proc(offsets: []i64, end_ms: i64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "ffconcat version 1.0\n")
	for offset, i in offsets {
		start := i64(0) if i == 0 else offset // The video starts with the first frame.
		next := end_ms if i + 1 == len(offsets) else offsets[i + 1]
		duration := max(next - start, 1)
		fmt.sbprintf(&b, "file '%s'\noption framerate 1000\nduration %d.%03d\n", browser_record_frame_name(i), duration / 1000, duration % 1000)
	}
	if len(offsets) > 0 {
		fmt.sbprintf(&b, "file '%s'\noption framerate 1000\n", browser_record_frame_name(len(offsets) - 1))
	}
	return strings.to_string(b)
}

// The bitrate cap for a capture of duration_ms: BROWSER_RECORD_MAX_OUTPUT
// spread over the video with a quarter left for the container and the rate
// control overshooting, bounded by BROWSER_RECORD_MIN/MAX_KBPS. 600 s gets
// about 420 kbit/s, plenty for a screen at 1280x800.
browser_record_max_kbps :: proc(duration_ms: i64) -> int {
	ms := max(duration_ms, 1000)
	kbps := i64(BROWSER_RECORD_MAX_OUTPUT) * 8 * 3 / 4 / ms // bits per ms = kbit/s
	return int(clamp(kbps, BROWSER_RECORD_MIN_KBPS, BROWSER_RECORD_MAX_KBPS))
}

browser_record_ffmpeg_args :: proc(encoder, codec, list, out: string, width, height, max_kbps: int, allocator := context.temp_allocator) -> []string {
	w, h := browser_record_even(width), browser_record_even(height)
	filter := fmt.aprintf("scale=%d:%d:force_original_aspect_ratio=decrease,pad=%d:%d:(ow-iw)/2:(oh-ih)/2,format=yuv420p", w, h, w, h, allocator = allocator)
	args := make([dynamic]string, allocator)
	append(&args, encoder, "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
		"-f", "concat", "-safe", "0", "-i", list,
		"-vf", filter, "-fps_mode", "vfr", "-c:v", codec)
	rate := fmt.aprintf("%dk", max_kbps, allocator = allocator)
	if codec == "libx264" {
		// Quality target crf 28, never above the cap.
		append(&args, "-preset", "veryfast", "-crf", "28", "-maxrate", rate, "-bufsize", fmt.aprintf("%dk", 2 * max_kbps, allocator = allocator))
	} else {
		append(&args, "-b:v", rate)
	}
	// No B-frames: with them the MP4 edit list misstates the duration of a
	// variable frame rate video.
	append(&args, "-bf", "0", "-video_track_timescale", "1000", "-movflags", "+faststart", out)
	return args[:]
}

// Encodes r's frames into an MP4 and returns its bytes (from context; the
// local call's arena), or, when it is over BROWSER_RECORD_MAX_OUTPUT, moves it
// to recordings/kept/ (which the stop's cleanup leaves alone and the bridge
// clears at startup) and returns that path. size is the MP4's size either way.
browser_record_encode :: proc(r: ^Browser_Recording, end_ms: i64) -> (mp4: []byte, kept: string, size: int, code, message: string) {
	list_path := strings.concatenate({r.dir, "/frames.ffconcat"}, context.temp_allocator)
	out_path := strings.concatenate({r.dir, "/recording.mp4"}, context.temp_allocator)
	log_path := strings.concatenate({r.dir, "/ffmpeg.log"}, context.temp_allocator)
	list := browser_record_concat_list(r.offsets[:], end_ms, context.temp_allocator)
	if err := os.write_entire_file(list_path, transmute([]byte)list); err != nil {
		return nil, "", 0, "encode_failed", "could not write the frame list"
	}
	width, height := r.width, r.height
	if width <= 0 || height <= 0 do width, height = contracts.BROWSER_DEFAULT_WIDTH, contracts.BROWSER_DEFAULT_HEIGHT
	detail := ""
	for codec in BROWSER_RECORD_ENCODERS {
		ok: bool
		ok, detail = browser_record_run(browser_record_ffmpeg_args(r.encoder, codec, list_path, out_path, width, height, browser_record_max_kbps(end_ms)), log_path)
		if ok do break
		// Only a missing encoder is worth another try.
		if !strings.contains(detail, codec) do return nil, "", 0, "encode_failed", fmt.tprintf("ffmpeg failed: %s", detail)
	}
	info, stat_err := os.stat(out_path, context.temp_allocator)
	if stat_err != nil || info.size <= 0 do return nil, "", 0, "encode_failed", fmt.tprintf("ffmpeg made no video: %s", detail)
	size = int(info.size)
	if size > BROWSER_RECORD_MAX_OUTPUT {
		kept, code, message = browser_record_keep(r.dir, out_path)
		return nil, kept, size, code, message
	}
	data, read_err := os.read_entire_file(out_path, context.allocator)
	if read_err != nil do return nil, "", 0, "encode_failed", "could not read the encoded video"
	return data, "", size, "", ""
}

// Moves a finished video out of a recording's directory (dir, which stop
// removes) to <recordings>/kept/<session>-<ms>.mp4 and returns that path.
browser_record_keep :: proc(dir, video: string) -> (kept, code, message: string) {
	root: string
	{
		context.allocator = context.temp_allocator
		root = filepath.dir(dir)
	}
	kept_dir := strings.concatenate({root, "/", BROWSER_RECORD_KEPT_DIR}, context.temp_allocator)
	if err := os.make_directory_all(kept_dir); err != nil && !os.is_dir(kept_dir) {
		return "", "encode_failed", "the video is too large to return and could not be kept"
	}
	session := filepath.base(dir)
	kept = fmt.aprintf("%s/%s-%d.mp4", kept_dir, session, time.now()._nsec / 1_000_000)
	if err := os.rename(video, kept); err != nil {
		return "", "encode_failed", "the video is too large to return and could not be kept"
	}
	return kept, "", ""
}

// Runs ffmpeg with its stderr in log_path, killing it after
// BROWSER_RECORD_ENCODE_TIMEOUT. detail is the end of its error output.
browser_record_run :: proc(args: []string, log_path: string) -> (ok: bool, detail: string) {
	log, log_err := os.open(log_path, {.Write, .Create, .Trunc})
	if log_err != nil do return false, "could not open the encoder log"
	null_path := "NUL" when ODIN_OS == .Windows else "/dev/null"
	null, null_err := os.open(null_path, os.O_WRONLY)
	if null_err != nil {
		os.close(log)
		return false, "could not open the null device"
	}
	process, start_err := os.process_start({command = args, stdout = null, stderr = log})
	os.close(null)
	os.close(log)
	if start_err != nil do return false, "could not start ffmpeg"
	state, wait_err := os.process_wait(process, BROWSER_RECORD_ENCODE_TIMEOUT)
	if wait_err != nil || !state.exited {
		_ = os.process_kill(process)
		_, _ = os.process_wait(process)
		return false, "ffmpeg took too long"
	}
	if state.success && state.exit_code == 0 do return true, ""
	text, _ := os.read_entire_file(log_path, context.temp_allocator)
	detail = strings.trim_space(string(text))
	if len(detail) > 400 do detail = detail[len(detail) - 400:]
	if detail == "" do detail = fmt.tprintf("exit code %d", state.exit_code)
	return false, detail
}
