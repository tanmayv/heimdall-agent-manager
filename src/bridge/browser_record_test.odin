#+build !windows
package main

import "base:runtime"

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import cfg_lib "odin_test:lib/config"
import contracts "odin_test:contracts"

@(private = "file")
RECORD_TEST_CALLER :: Browser_Agent_Caller{owner = "owner_1", instance = "inst_a", run_count = 1}

// A JPEG with only a start-of-frame header: 1280x800.
@(private = "file")
RECORD_TEST_JPEG :: [?]byte{0xff, 0xd8, 0xff, 0xe0, 0x00, 0x04, 0x4a, 0x46, 0xff, 0xc0, 0x00, 0x11, 0x08, 0x03, 0x20, 0x05, 0x00, 0x03, 0x01, 0x22, 0x00, 0xff, 0xd9}

@(private = "file")
record_test_no_ffmpeg :: proc(_: string) -> string { return "" }

@(private = "file")
record_test_ffmpeg :: proc(_: string) -> string { return strings.clone("/usr/bin/ffmpeg") }

@(test)
test_browser_record_concat_list_keeps_durations :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// The first frame arrived 150 ms in: the video starts with it at 0.
	list := browser_record_concat_list([]i64{150, 650, 2663}, 3900)
	want := "ffconcat version 1.0\n" +
		"file 'f000000.jpg'\noption framerate 1000\nduration 0.650\n" +
		"file 'f000001.jpg'\noption framerate 1000\nduration 2.013\n" +
		"file 'f000002.jpg'\noption framerate 1000\nduration 1.237\n" +
		"file 'f000002.jpg'\noption framerate 1000\n"
	testing.expect_value(t, list, want)
	// A frame at the very end still lasts a millisecond.
	testing.expect(t, strings.contains(browser_record_concat_list([]i64{0, 500}, 500), "file 'f000001.jpg'\noption framerate 1000\nduration 0.001\n"))
	args := browser_record_ffmpeg_args("/bin/ffmpeg", "libx264", "/r/list", "/r/out.mp4", 1279, 801, 4000)
	joined := strings.join(args, " ")
	testing.expect(t, strings.contains(joined, "-f concat -safe 0 -i /r/list") && strings.contains(joined, "scale=1278:800:") &&
		strings.contains(joined, "-fps_mode vfr -c:v libx264 -preset veryfast -crf 28 -maxrate 4000k -bufsize 8000k") && strings.contains(joined, "-bf 0") && strings.has_suffix(joined, "+faststart /r/out.mp4"), joined)
	openh264 := strings.join(browser_record_ffmpeg_args("ff", "libopenh264", "l", "o", 2, 2, 420), " ")
	testing.expect(t, !strings.contains(openh264, "-preset") && strings.contains(openh264, "-b:v 420k"), openh264)
}

@(test)
test_browser_record_bitrate_cap_fits_every_capture :: proc(t: ^testing.T) {
	// The cap times the length, with the MP4's overhead, stays under the reply
	// limit for every length the limits allow.
	for seconds in ([]i64{1, 5, 30, 42, 120, 300, 599, 600}) {
		kbps := browser_record_max_kbps(seconds * 1000)
		testing.expect(t, kbps >= BROWSER_RECORD_MIN_KBPS && kbps <= BROWSER_RECORD_MAX_KBPS, "bounded")
		budget := i64(kbps) * 1000 / 8 * seconds
		testing.expectf(t, budget <= i64(BROWSER_RECORD_MAX_OUTPUT) * 3 / 4 + 1000, "%d s at %d kbit/s is %d bytes", seconds, kbps, budget)
	}
	testing.expect_value(t, browser_record_max_kbps(600_000), 419)
	testing.expect_value(t, browser_record_max_kbps(10_000), BROWSER_RECORD_MAX_KBPS)
	testing.expect_value(t, browser_record_max_kbps(0), BROWSER_RECORD_MAX_KBPS)
}

@(test)
test_browser_record_keep_moves_large_video :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root, root_err := os.make_directory_temp("", "ham-record-keep-*", context.temp_allocator)
	if !testing.expect(t, root_err == nil) do return
	defer _ = os.remove_all(root)
	dir := fmt.tprintf("%s/%s/bs_keep", root, BROWSER_RECORD_DIR)
	testing.expect(t, os.make_directory_all(dir) == nil)
	video := fmt.tprintf("%s/recording.mp4", dir)
	testing.expect(t, os.write_entire_file(video, transmute([]byte)string("mp4")) == nil)
	kept, code, _ := browser_record_keep(dir, video)
	testing.expect_value(t, code, "")
	testing.expect(t, strings.has_prefix(kept, fmt.tprintf("%s/%s/%s/bs_keep-", root, BROWSER_RECORD_DIR, BROWSER_RECORD_KEPT_DIR)) && strings.has_suffix(kept, ".mp4"), kept)
	testing.expect(t, os.exists(kept) && !os.exists(video), "moved out of the frames dir")
	// Stop's cleanup of the frames dir leaves it; startup cleanup removes it.
	testing.expect(t, os.remove_all(dir) == nil)
	testing.expect(t, os.exists(kept))
	browser_record_remove_all(fmt.tprintf("%s/profile", root))
	testing.expect(t, !os.exists(kept), "startup removes kept videos")
}

@(test)
test_browser_record_jpeg_size_and_limits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	jpeg := RECORD_TEST_JPEG
	w, h, ok := browser_jpeg_size(jpeg[:])
	testing.expect(t, ok && w == 1280 && h == 800, "size from the SOF header")
	_, _, ok = browser_jpeg_size(transmute([]byte)string("\x89PNG not a jpeg"))
	testing.expect(t, !ok)
	_, _, ok = browser_jpeg_size([]byte{0xff, 0xd8, 0xff, 0xd9})
	testing.expect(t, !ok, "no frame header")

	seconds, seconds_ok := browser_record_seconds(0)
	testing.expect(t, seconds_ok && seconds == BROWSER_RECORD_DEFAULT_SECONDS)
	seconds, seconds_ok = browser_record_seconds(600)
	testing.expect(t, seconds_ok && seconds == 600)
	for bad in ([?]int{-1, 601}) {
		_, seconds_ok = browser_record_seconds(bad)
		testing.expectf(t, !seconds_ok, "%d seconds is refused", bad)
	}

	binary, problem := browser_record_encoder_resolve("", record_test_no_ffmpeg)
	testing.expect(t, binary == "" && strings.contains(problem, "ffmpeg is not installed") && strings.contains(problem, "video_encoder"), problem)
	binary, problem = browser_record_encoder_resolve("/nonexistent/ffmpeg", record_test_ffmpeg)
	testing.expect(t, binary == "" && strings.contains(problem, "video_encoder is set"), "a configured encoder must exist")
	binary, problem = browser_record_encoder_resolve("", record_test_ffmpeg)
	testing.expect_value(t, binary, "/usr/bin/ffmpeg")

	// [bridge] video_encoder comes from the bridge config.
	dir, dir_err := os.make_directory_temp("", "ham-record-config-*", context.temp_allocator)
	if !testing.expect(t, dir_err == nil) do return
	defer _ = os.remove_all(dir)
	path := fmt.tprintf("%s/config.toml", dir)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string("[bridge]\nvideo_encoder = \"/opt/ffmpeg/bin/ffmpeg\"\n")) == nil)
	loaded, loaded_ok := cfg_lib.load(path)
	testing.expect(t, loaded_ok && loaded.config.bridge.video_encoder == "/opt/ffmpeg/bin/ffmpeg", "video_encoder parsed")
}

// Frames go to numbered files with their arrival time; limits stop the capture.
@(test)
test_browser_record_add_frames_and_limits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	defer _ = os.remove_all(root)
	jpeg := RECORD_TEST_JPEG
	encoded := base64.encode(jpeg[:])
	r := Browser_Recording{dir = root, limit = 10 * time.Second}
	r.started = time.tick_now()
	r.offsets = make([dynamic]i64)
	at :: proc(r: Browser_Recording, ms: i64) -> time.Tick { return time.tick_add(r.started, time.Duration(ms) * time.Millisecond) }
	testing.expect(t, !browser_record_add(&r, encoded, at(r, 120)))
	testing.expect(t, !browser_record_add(&r, encoded, at(r, 120)), "same millisecond")
	testing.expect(t, !browser_record_add(&r, "not base64 at all!", at(r, 200)), "a bad frame is skipped")
	testing.expect(t, !browser_record_add(&r, encoded, at(r, 900)))
	testing.expectf(t, len(r.offsets) == 2 && r.offsets[0] == 120 && r.offsets[1] == 900, "the newer frame of one millisecond replaces the older: %v", r.offsets)
	testing.expect(t, r.width == 1280 && r.height == 800)
	testing.expect(t, os.exists(fmt.tprintf("%s/f000000.jpg", root)) && os.exists(fmt.tprintf("%s/f000001.jpg", root)))
	testing.expect(t, !os.exists(fmt.tprintf("%s/f000002.jpg", root)))
	// The time limit: the frame after it ends the capture at the limit.
	testing.expect(t, browser_record_add(&r, encoded, at(r, 10_001)))
	testing.expect(t, r.stopped == BROWSER_RECORD_STOPPED_TIME && r.end_ms == 10_000 && len(r.offsets) == 2)
	testing.expect(t, !browser_record_add(&r, encoded, at(r, 10_002)), "nothing after the capture stopped")
	// The disk cap.
	d := Browser_Recording{dir = root, limit = 10 * time.Second, started = r.started, bytes = BROWSER_RECORD_MAX_DISK}
	testing.expect(t, browser_record_add(&d, encoded, at(r, 50)))
	testing.expect(t, d.stopped == BROWSER_RECORD_STOPPED_DISK && d.end_ms == 50)
}

@(private = "file")
record_test_session :: proc(slot: int, id, profile: string) -> ^Browser_Session {
	s := new(Browser_Session, runtime.heap_allocator())
	s.id = strings.clone(id, runtime.heap_allocator())
	s.owner = strings.clone("owner_1", runtime.heap_allocator())
	s.state.session_id = s.id
	s.cdp_profile = strings.clone(profile, runtime.heap_allocator())
	s.opened = true
	s.commands = make([dynamic]Browser_Command, runtime.heap_allocator())
	s.results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
	browser_control_init(&s.control)
	browser_sessions[slot] = s
	return s
}

// Start and stop without a browser: who may record, one per tab, two per
// bridge, the encoder check, and the frames directory going away on stop,
// on expiry and when the session is freed.
@(test)
test_browser_record_start_stop_rules :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	context.allocator = context.temp_allocator
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	defer _ = os.remove_all(root)
	profile := fmt.tprintf("%s/profile", root)
	ids := [?]string{"10000000000000000000000000000001", "20000000000000000000000000000002", "30000000000000000000000000000003"}
	sync.mutex_lock(&browser_mu)
	for id, i in ids do _ = record_test_session(i, id, profile)
	sync.mutex_unlock(&browser_mu)
	defer {
		sync.mutex_lock(&browser_mu)
		for &slot in browser_sessions {
			if slot == nil do continue
			browser_session_free(slot)
			slot = nil
		}
		sync.mutex_unlock(&browser_mu)
	}
	start :: proc(id: string, seconds := 0, caller := RECORD_TEST_CALLER, lookup: Browser_Binary_Lookup = record_test_ffmpeg) -> string {
		_, code, _ := browser_record_start({session_id = id, max_seconds = seconds}, caller, "", lookup)
		return code
	}
	testing.expect_value(t, start(ids[0], lookup = record_test_no_ffmpeg), "encoder_missing")
	testing.expect_value(t, start(ids[0], seconds = 601), "bad_request")
	testing.expect_value(t, start("40000000000000000000000000000004"), "not_found")
	testing.expect_value(t, start(ids[0], caller = {owner = "owner_2", instance = "inst_a", run_count = 1}), "not_found")
	// Listed but not yet attached to the browser.
	sync.mutex_lock(&browser_mu)
	saved := browser_sessions[0].cdp_profile
	browser_sessions[0].cdp_profile = ""
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, start(ids[0]), "not_ready")
	sync.mutex_lock(&browser_mu)
	browser_sessions[0].cdp_profile = saved
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, start(ids[0]), "")
	testing.expect_value(t, start(ids[0]), "busy")
	testing.expect_value(t, start(ids[1], seconds = 1), "")
	testing.expect_value(t, start(ids[2]), "limit")
	dir0 := fmt.tprintf("%s/recordings/%s", root, ids[0])
	testing.expect(t, os.is_dir(dir0), "frames live beside the profile")
	sync.mutex_lock(&browser_mu)
	s0, s1 := browser_sessions[0], browser_sessions[1]
	testing.expect(t, s0.record_live && s0.record_generation == 1 && s0.recording.limit == BROWSER_RECORD_DEFAULT_SECONDS * time.Second)
	// The second recording's time runs out without frames: the capture stops.
	browser_record_expire_locked(s1, time.tick_add(time.tick_now(), 2 * time.Second))
	testing.expect(t, !s1.record_live && s1.record_generation == 2 && s1.recording.stopped == BROWSER_RECORD_STOPPED_TIME && s1.recording.end_ms == 1000)
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, start(ids[2]), "limit") // Stopped capturing, but not stopped: it still counts.

	// Stop: nothing was captured, so there is no video; the directory goes.
	_, code, message := browser_record_stop({session_id = ids[0]}, RECORD_TEST_CALLER)
	testing.expectf(t, code == "no_frames", "%s %s", code, message)
	testing.expect(t, !os.exists(dir0), "stop removes the frames")
	sync.mutex_lock(&browser_mu)
	testing.expect(t, s0.recording == nil && !s0.record_live && s0.record_generation == 2)
	sync.mutex_unlock(&browser_mu)
	_, code, _ = browser_record_stop({session_id = ids[0]}, RECORD_TEST_CALLER)
	testing.expect_value(t, code, "not_recording")
	testing.expect_value(t, start(ids[2]), "")

	// A session that is freed with a recording leaves no frames behind.
	dir2 := fmt.tprintf("%s/recordings/%s", root, ids[2])
	testing.expect(t, os.is_dir(dir2))
	sync.mutex_lock(&browser_mu)
	browser_session_free(browser_sessions[2])
	browser_sessions[2] = nil
	sync.mutex_unlock(&browser_mu)
	testing.expect(t, !os.exists(dir2), "the session's end removes the frames")

	// The bridge's startup cleanup removes everything under recordings/.
	testing.expect(t, os.is_dir(fmt.tprintf("%s/recordings/%s", root, ids[1])))
	browser_record_remove_all(profile)
	testing.expect(t, !os.exists(fmt.tprintf("%s/recordings", root)), "startup removes leftover recordings")

	// A desktop webview session has no profile of its own: it can be recorded
	// once the desktop app bound its view, and its frames go beside the
	// bridge's own profile (where startup cleanup finds them).
	desk_id := "50000000000000000000000000000005"
	sync.mutex_lock(&browser_mu)
	desk := record_test_session(2, desk_id, "")
	desk.desktop = true
	sync.mutex_unlock(&browser_mu)
	desk_start :: proc(id, bridge_profile: string) -> string {
		_, code, _ := browser_record_start({session_id = id}, RECORD_TEST_CALLER, "", record_test_ffmpeg, bridge_profile)
		return code
	}
	testing.expect_value(t, desk_start(desk_id, profile), "not_ready")
	sync.mutex_lock(&browser_mu)
	desk.target = strings.clone("VIEWTARGET1", runtime.heap_allocator())
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, desk_start(desk_id, profile), "")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/recordings/%s", root, desk_id)), "a desktop tab records beside the bridge's profile")
	sync.mutex_lock(&browser_mu)
	testing.expect(t, desk.record_live && desk.record_generation == 1, "the worker starts a recording screencast")
	sync.mutex_unlock(&browser_mu)
	browser_record_remove_all(profile)
}
