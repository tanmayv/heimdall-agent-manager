#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"

// Sandbox runtime selection and the Apple Containerization runtime (approved
// plan task_18f2f1845df8f7ed, REQ-SBX-APL-1..3; S2 report
// art_18f2ef7846045ff0).
//
// [bridge].sandbox_runtime (env HEIMDALL_SANDBOX_RUNTIME wins) is auto, apple
// or podman. Linux always runs Podman. On a Mac:
//   - podman: the Podman VM path (sandbox_vm.odin), as before;
//   - apple:  Apple's `container` (one micro-VM per box). Needs Apple silicon,
//             macOS 26+ and container >= 1.8. Anything missing or unhealthy
//             fails closed: never a host launch, never a silent switch to Podman;
//   - auto:   Apple when sandbox_auto_prefers_apple (off until the A4 end-to-end
//             run passes) and the Mac is eligible and `container` is healthy,
//             otherwise Podman.
// The selection is made once per bridge process at the first detection and is
// sticky after that, so boxes never move between runtimes under a running bridge.
//
// Apple supervision: `container system start` registers launchd services that
// outlive the bridge, so (unlike the Podman VM) no detached child is needed. The
// bridge starts them if they are down and probes health every
// SANDBOX_APPLE_MONITOR_EVERY: healthy means the API server reports "running"
// AND answers `container list`. While unhealthy every launch fails closed.
//
// Image: the box image is looked up by its configured ref (repo@sha256:<d>).
// Missing images are pulled (registry refs) or, for local development refs
// (localhost/...), exported from the host's Podman store as an OCI archive and
// loaded. The stored index digest is pinned: a registry ref must be stored
// under exactly its own digest; a local ref (whose OCI archive gets a new index
// digest on export) is pinned in <state>/sandbox-apple/image-pins and must match
// afterwards. Its first pin always comes from a fresh export of the image the
// ref names in Podman (content-addressed there), replacing anything already
// stored under that name, so the first pin needs the host Podman (VM) up. This
// is trust-on-first-use for development refs only; release builds use registry
// refs. The org.heimdall.version label must equal the bridge version, as for
// Podman. Health becomes true only through a full ensure (services AND image),
// never from a service probe alone. A3 must launch by the pinned digest.

Sandbox_Runtime :: enum u8 {
	None, // no usable runtime: launches fail closed
	Podman,
	Apple,
}

SANDBOX_RUNTIME_AUTO   :: "auto"
SANDBOX_RUNTIME_APPLE  :: "apple"
SANDBOX_RUNTIME_PODMAN :: "podman"

SANDBOX_APPLE_MIN_MAJOR       :: 1
SANDBOX_APPLE_MIN_MINOR       :: 8
SANDBOX_APPLE_MIN_MACOS       :: 26
SANDBOX_APPLE_MONITOR_EVERY   :: 30 * time.Second
SANDBOX_APPLE_START_TIMEOUT_S :: "60"
SANDBOX_APPLE_PINS_FILE       :: "image-pins"

// sandbox_auto_prefers_apple: `auto` picks Apple on an eligible Mac. Off until
// the A4 end-to-end validation passes (plan: the default flips only then).
sandbox_auto_prefers_apple := false

// sandbox_apple_launch_ready: the Apple launcher (argv, channel, reap) exists.
// Until A3 lands an Apple-selected bridge verifies its runtime and image but
// does not advertise sandbox launches, so the hub never routes one here.
sandbox_apple_launch_ready := false

// Command budgets. Probes are short; the service start outlives its own
// --timeout; image transfers move a ~264 MB OCI archive (S2 image) and get minutes.
SANDBOX_APPLE_PROBE_TIMEOUT :: 20 * time.Second
SANDBOX_APPLE_START_BUDGET  :: 90 * time.Second // > SANDBOX_APPLE_START_TIMEOUT_S
SANDBOX_APPLE_IMAGE_BUDGET  :: 10 * time.Minute // pull, podman save, image load

// sandbox_apple_runner runs a host command for the Apple runtime within a
// budget (fake in tests). Returns stdout (caller-owned) and exit 0.
sandbox_apple_runner: proc(args: []string, budget: time.Duration) -> (string, bool) = sandbox_apple_run_default

@(private = "file")
sandbox_apple_run_default :: proc(args: []string, budget: time.Duration) -> (string, bool) {
	out, err_out, ok := vcs_run_capture(args, budget)
	delete(err_out)
	return out, ok
}

sandbox_apple_healthy: bool // atomic

@(private = "file")
sandbox_runtime_mutex: sync.Mutex
@(private = "file")
sandbox_runtime_chosen: Sandbox_Runtime // under sandbox_runtime_mutex; .None until chosen
@(private = "file")
sandbox_runtime_reason: string // heap-owned, under sandbox_runtime_mutex

// ---- selection --------------------------------------------------------------------

Sandbox_Runtime_Host :: struct {
	darwin:       bool,
	arm64:        bool,
	macos_major:  int,  // 0 when unknown
	container_ok: bool, // `container` >= 1.8 found (and, for auto, healthy)
}

// bridge_sandbox_runtime_setting: the configured setting, normalised ("" = auto).
// HEIMDALL_SANDBOX_RUNTIME overrides [bridge].sandbox_runtime.
bridge_sandbox_runtime_setting :: proc() -> string {
	s := strings.trim_space(os.get_env("HEIMDALL_SANDBOX_RUNTIME", context.temp_allocator))
	if s == "" do s = strings.trim_space(bridge_config.sandbox_runtime)
	if s == "" do return SANDBOX_RUNTIME_AUTO
	return strings.to_lower(s, context.temp_allocator)
}

// bridge_sandbox_runtime_select is the pure selection rule. .None (with the
// reason) means no sandbox launches on this bridge.
bridge_sandbox_runtime_select :: proc(setting: string, host: Sandbox_Runtime_Host, auto_prefers_apple: bool) -> (rt: Sandbox_Runtime, reason: string) {
	eligible := host.darwin && host.arm64 && host.macos_major >= SANDBOX_APPLE_MIN_MACOS
	switch setting {
	case SANDBOX_RUNTIME_PODMAN:
		return .Podman, "sandbox_runtime = podman"
	case SANDBOX_RUNTIME_APPLE:
		if !host.darwin do return .None, "sandbox_runtime = apple needs macOS; this bridge runs Podman only on Linux"
		if !eligible do return .None, "sandbox_runtime = apple needs Apple silicon and macOS 26 or later"
		if !host.container_ok do return .None, "sandbox_runtime = apple but Apple's container CLI 1.8 or later was not found"
		return .Apple, "sandbox_runtime = apple"
	case SANDBOX_RUNTIME_AUTO:
		if !host.darwin do return .Podman, "auto: Linux uses Podman"
		if !auto_prefers_apple do return .Podman, "auto: Podman (Apple containers are not yet the macOS default)"
		if !eligible do return .Podman, "auto: Podman (Apple containers need Apple silicon and macOS 26 or later)"
		if !host.container_ok do return .Podman, "auto: Podman (Apple's container CLI 1.8 or later is not installed or not healthy)"
		return .Apple, "auto: Apple containers"
	}
	return .None, "sandbox_runtime must be auto, apple or podman"
}

// bridge_sandbox_runtime_current: the chosen runtime and its reason (temp
// string). .None before the first detection or when nothing is usable.
bridge_sandbox_runtime_current :: proc() -> (rt: Sandbox_Runtime, reason: string) {
	sync.mutex_lock(&sandbox_runtime_mutex)
	defer sync.mutex_unlock(&sandbox_runtime_mutex)
	return sandbox_runtime_chosen, strings.clone(sandbox_runtime_reason, context.temp_allocator)
}

bridge_sandbox_runtime_name :: proc(rt: Sandbox_Runtime) -> string {
	switch rt {
	case .Podman: return SANDBOX_RUNTIME_PODMAN
	case .Apple:  return SANDBOX_RUNTIME_APPLE
	case .None:   return ""
	}
	return ""
}

// sandbox_runtime_record stores the choice (first call wins; later calls with
// a different runtime are ignored, so the runtime is sticky per process) and
// logs it once.
@(private = "file")
sandbox_runtime_record :: proc(rt: Sandbox_Runtime, reason: string) -> Sandbox_Runtime {
	sync.mutex_lock(&sandbox_runtime_mutex)
	defer sync.mutex_unlock(&sandbox_runtime_mutex)
	if sandbox_runtime_chosen != .None do return sandbox_runtime_chosen
	if rt == .None do return .None
	sandbox_runtime_chosen = rt
	delete(sandbox_runtime_reason, runtime.heap_allocator())
	sandbox_runtime_reason = strings.clone(reason, runtime.heap_allocator())
	fmt.println("bridge sandbox: runtime", bridge_sandbox_runtime_name(rt), "-", reason)
	return rt
}

// bridge_sandbox_runtime_reset_for_tests clears the sticky choice.
bridge_sandbox_runtime_reset_for_tests :: proc() {
	sync.mutex_lock(&sandbox_runtime_mutex)
	defer sync.mutex_unlock(&sandbox_runtime_mutex)
	sandbox_runtime_chosen = .None
	delete(sandbox_runtime_reason, runtime.heap_allocator())
	sandbox_runtime_reason = ""
}

// bridge_sandbox_runtime_resolve picks the runtime for this process (sticky
// once chosen). For auto on an eligible Mac the Apple runtime must also come
// up healthy, otherwise auto settles on Podman; an explicit apple never does.
bridge_sandbox_runtime_resolve :: proc() -> (rt: Sandbox_Runtime, reason: string) {
	if cur, why := bridge_sandbox_runtime_current(); cur != .None do return cur, why
	setting := bridge_sandbox_runtime_setting()
	host := Sandbox_Runtime_Host{darwin = ODIN_OS == .Darwin, arm64 = ODIN_ARCH == .arm64}
	container := ""
	if host.darwin && setting != SANDBOX_RUNTIME_PODMAN {
		host.macos_major = sandbox_apple_macos_major()
		container = bridge_sandbox_apple_container_path()
		host.container_ok = container != "" && bridge_sandbox_apple_version_ok(container)
	}
	rt, reason = bridge_sandbox_runtime_select(setting, host, sync.atomic_load(&sandbox_auto_prefers_apple))
	if rt == .Apple && setting == SANDBOX_RUNTIME_AUTO && !bridge_sandbox_apple_ensure_running(container) {
		host.container_ok = false
		rt, reason = bridge_sandbox_runtime_select(setting, host, true)
	}
	if rt == .None {
		sandbox_runtime_log_none_once(reason)
		return .None, reason
	}
	return sandbox_runtime_record(rt, reason), reason
}

@(private = "file")
sandbox_runtime_none_logged: string // heap-owned, under sandbox_runtime_mutex

// sandbox_runtime_log_none_once: detection retries; say why only when it changes.
@(private = "file")
sandbox_runtime_log_none_once :: proc(reason: string) {
	sync.mutex_lock(&sandbox_runtime_mutex)
	defer sync.mutex_unlock(&sandbox_runtime_mutex)
	if sandbox_runtime_none_logged == reason do return
	delete(sandbox_runtime_none_logged, runtime.heap_allocator())
	sandbox_runtime_none_logged = strings.clone(reason, runtime.heap_allocator())
	fmt.println("bridge sandbox: no sandbox runtime -", reason)
}

// ---- the container CLI ------------------------------------------------------------

// bridge_sandbox_apple_container_path: Apple's container CLI. A launchd-started
// bridge has a short PATH, so the Homebrew and /usr/local locations are tried too.
bridge_sandbox_apple_container_path :: proc() -> string {
	if p := strings.trim_space(os.get_env("HEIMDALL_CONTAINER", context.temp_allocator)); strings.has_prefix(p, "/") do return p
	path := os.get_env("PATH", context.temp_allocator)
	for dir in strings.split(path, ":", context.temp_allocator) {
		if dir == "" do continue
		cand, _ := filepath.join({dir, "container"}, context.temp_allocator)
		if os.exists(cand) do return cand
	}
	for cand in ([]string{"/opt/homebrew/bin/container", "/usr/local/bin/container"}) {
		if os.exists(cand) do return cand
	}
	return ""
}

// bridge_sandbox_apple_parse_version reads `container --version`
// ("container CLI version 1.8.0 (build: release, ...)"). Anything else (another
// program called container) is not ok.
bridge_sandbox_apple_parse_version :: proc(out: string) -> (major, minor: int, ok: bool) {
	PREFIX :: "container CLI version "
	s := strings.trim_space(out)
	if !strings.has_prefix(s, PREFIX) do return
	v := s[len(PREFIX):]
	if sp := strings.index_any(v, " \t\n("); sp >= 0 do v = v[:sp]
	parts := strings.split(v, ".", context.temp_allocator)
	if len(parts) < 2 do return
	ma, ma_ok := strconv.parse_int(parts[0], 10)
	mi, mi_ok := strconv.parse_int(parts[1], 10)
	if !ma_ok || !mi_ok || ma < 0 || mi < 0 do return
	return ma, mi, true
}

bridge_sandbox_apple_version_at_least :: proc(major, minor: int) -> bool {
	return major > SANDBOX_APPLE_MIN_MAJOR || (major == SANDBOX_APPLE_MIN_MAJOR && minor >= SANDBOX_APPLE_MIN_MINOR)
}

// bridge_sandbox_apple_version_ok: container is Apple's CLI at 1.8 or later.
bridge_sandbox_apple_version_ok :: proc(container: string) -> bool {
	out, ok := sandbox_apple_runner({container, "--version"}, SANDBOX_APPLE_PROBE_TIMEOUT)
	defer delete(out)
	if !ok do return false
	ma, mi, parsed := bridge_sandbox_apple_parse_version(out)
	if !parsed {
		fmt.println("bridge sandbox:", container, "is not Apple's container CLI")
		return false
	}
	if !bridge_sandbox_apple_version_at_least(ma, mi) {
		fmt.printfln("bridge sandbox: Apple's container CLI %d.%d is too old (need %d.%d or later)", ma, mi, SANDBOX_APPLE_MIN_MAJOR, SANDBOX_APPLE_MIN_MINOR)
		return false
	}
	return true
}

// bridge_sandbox_apple_parse_macos_major reads `sw_vers -productVersion`.
bridge_sandbox_apple_parse_macos_major :: proc(out: string) -> int {
	s := strings.trim_space(out)
	if dot := strings.index_byte(s, '.'); dot >= 0 do s = s[:dot]
	n, ok := strconv.parse_int(s, 10)
	return n if ok && n > 0 else 0
}

@(private = "file")
sandbox_apple_macos_major :: proc() -> int {
	out, ok := sandbox_apple_runner({"/usr/bin/sw_vers", "-productVersion"}, SANDBOX_APPLE_PROBE_TIMEOUT)
	defer delete(out)
	return bridge_sandbox_apple_parse_macos_major(out) if ok else 0
}

// ---- supervision ------------------------------------------------------------------

// bridge_sandbox_apple_parse_status reads `container system status --format json`.
bridge_sandbox_apple_parse_status :: proc(out: string) -> (running: bool, ok: bool) {
	Status :: struct { status: string }
	st: Status
	if json.unmarshal_string(out, &st, allocator = context.temp_allocator) != nil do return false, false
	return st.status == "running", true
}

// sandbox_apple_probe: healthy = the API server says running AND answers a list.
@(private = "file")
sandbox_apple_probe :: proc(container: string) -> bool {
	if container == "" do return false
	out, ok := sandbox_apple_runner({container, "system", "status", "--format", "json"}, SANDBOX_APPLE_PROBE_TIMEOUT)
	defer delete(out)
	if !ok do return false
	running, parsed := bridge_sandbox_apple_parse_status(strings.clone(out, context.temp_allocator))
	if !parsed || !running do return false
	list, listed := sandbox_apple_runner({container, "list", "--all", "--format", "json"}, SANDBOX_APPLE_PROBE_TIMEOUT)
	defer delete(list)
	if !listed do return false
	return bridge_sandbox_apple_list_ok(strings.clone(list, context.temp_allocator))
}

// bridge_sandbox_apple_list_ok: `container list --format json` printed an array.
bridge_sandbox_apple_list_ok :: proc(out: string) -> bool {
	v, err := json.parse_string(out, allocator = context.temp_allocator)
	if err != nil do return false
	_, is_array := v.(json.Array)
	return is_array
}

// bridge_sandbox_apple_ensure_running starts the container services when they
// are down and reports whether they are healthy afterwards. The kernel is never
// downloaded from here (--disable-kernel-install): a Mac without one needs a
// one-off interactive `container system start`.
bridge_sandbox_apple_ensure_running :: proc(container: string) -> bool {
	if container == "" {
		fmt.println("bridge sandbox: Apple's container CLI not found (PATH, /opt/homebrew/bin, /usr/local/bin; HEIMDALL_CONTAINER)")
		return false
	}
	if sandbox_apple_probe(container) do return true
	fmt.println("bridge sandbox: starting Apple container services")
	out, started := sandbox_apple_runner({container, "system", "start", "--disable-kernel-install", "--timeout", SANDBOX_APPLE_START_TIMEOUT_S}, SANDBOX_APPLE_START_BUDGET)
	delete(out)
	if started && sandbox_apple_probe(container) do return true
	fmt.println("bridge sandbox: Apple container services did not come up; if this Mac has no container kernel yet, run `container system start` once in a terminal")
	return false
}

// bridge_sandbox_apple_set_healthy flips health and, on a change, has the
// bridge re-advertise its features (as for the Podman VM). Returns the old value.
bridge_sandbox_apple_set_healthy :: proc(healthy: bool) -> bool {
	was := sync.atomic_exchange(&sandbox_apple_healthy, healthy)
	if was != healthy do sync.atomic_store(&bridge_acp_features_dirty, true)
	return was
}

@(private = "file")
sandbox_apple_monitor_running: bool

// bridge_sandbox_apple_monitor_start re-verifies the runtime every
// SANDBOX_APPLE_MONITOR_EVERY (bridge_sandbox_apple_monitor_tick).
bridge_sandbox_apple_monitor_start :: proc() {
	if _, won := sync.atomic_compare_exchange_strong(&sandbox_apple_monitor_running, false, true); !won do return
	thread.run(proc() {
		for {
			time.sleep(SANDBOX_APPLE_MONITOR_EVERY)
			bridge_sandbox_apple_monitor_tick(bridge_sandbox_image_ref_configured(), bridge_sandbox_apple_container_path())
			free_all(context.temp_allocator)
		}
	})
}

// bridge_sandbox_apple_monitor_tick: health comes only from a full
// bridge_sandbox_apple_ensure_image (services answering AND the image present,
// pinned and version-matched), never from a service probe alone, so a refused
// image can never read as healthy. Stopped services are restarted on the way.
bridge_sandbox_apple_monitor_tick :: proc(image_ref, container: string) -> bool {
	return bridge_sandbox_apple_ensure_image(image_ref, container)
}

// ---- image ------------------------------------------------------------------------

Sandbox_Apple_Image :: struct {
	index_digest:  string, // sha256:<64 hex> of the stored image (temp)
	version_label: string, // org.heimdall.version of the arm64 variant (temp)
}

// bridge_sandbox_apple_parse_image reads `container image inspect <ref>`: the
// entry named exactly ref, its stored descriptor digest and the arm64 variant's
// org.heimdall.version label.
bridge_sandbox_apple_parse_image :: proc(out, ref: string) -> (img: Sandbox_Apple_Image, ok: bool) {
	Variant_Config :: struct { Labels: map[string]string }
	Variant :: struct { config: struct { architecture: string, config: Variant_Config } }
	Entry :: struct {
		configuration: struct { name: string, descriptor: struct { digest: string } },
		variants:      []Variant,
	}
	entries: []Entry
	if json.unmarshal_string(out, &entries, allocator = context.temp_allocator) != nil do return
	for e in entries {
		if e.configuration.name != ref do continue
		d := e.configuration.descriptor.digest
		if !bridge_sandbox_apple_digest_valid(d) do return
		for v in e.variants {
			if v.config.architecture != "arm64" do continue
			return {index_digest = d, version_label = v.config.config.Labels["org.heimdall.version"]}, true
		}
		return
	}
	return
}

// bridge_sandbox_apple_digest_valid: sha256:<64 lowercase hex>.
bridge_sandbox_apple_digest_valid :: proc(d: string) -> bool {
	if !strings.has_prefix(d, "sha256:") || len(d) != len("sha256:") + 64 do return false
	for c in d[len("sha256:"):] do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	return true
}

// bridge_sandbox_apple_ref_is_local: a development ref from the host's own
// Podman store (no registry to pull from).
bridge_sandbox_apple_ref_is_local :: proc(ref: string) -> bool {
	return strings.has_prefix(ref, "localhost/")
}

// bridge_sandbox_apple_pin_lookup finds ref in the pins document ("<ref>
// <digest>" lines). "" when absent.
bridge_sandbox_apple_pin_lookup :: proc(pins, ref: string) -> string {
	for line in strings.split_lines(pins, context.temp_allocator) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) == 2 && f[0] == ref do return f[1]
	}
	return ""
}

Sandbox_Apple_Pin_Verdict :: enum u8 {
	Ok,       // matches the ref or its recorded pin
	Pin_New,  // local ref seen for the first time: record the pin
	Mismatch, // refuse
}

// bridge_sandbox_apple_pin_check: a registry ref must be stored under its own
// digest; a local ref must match its recorded pin (first use records it).
bridge_sandbox_apple_pin_check :: proc(ref, stored_digest, pinned: string) -> Sandbox_Apple_Pin_Verdict {
	if !bridge_sandbox_apple_digest_valid(stored_digest) do return .Mismatch
	if !bridge_sandbox_apple_ref_is_local(ref) {
		at := strings.last_index(ref, "@")
		return .Ok if at > 0 && ref[at + 1:] == stored_digest else .Mismatch
	}
	if pinned == "" do return .Pin_New
	return .Ok if pinned == stored_digest else .Mismatch
}

@(private = "file")
sandbox_apple_inspect :: proc(container, ref: string) -> (Sandbox_Apple_Image, bool) {
	out, ok := sandbox_apple_runner({container, "image", "inspect", "--", ref}, SANDBOX_APPLE_PROBE_TIMEOUT)
	defer delete(out)
	if !ok do return {}, false
	return bridge_sandbox_apple_parse_image(strings.clone(out, context.temp_allocator), ref)
}

// sandbox_apple_load brings the image in: pull a registry ref, or export a
// local ref from the host Podman store as an OCI archive (0700 state dir,
// removed afterwards) and load it. replace drops an image already stored under
// the ref, but only once the export has succeeded.
@(private = "file")
sandbox_apple_load :: proc(container, ref, state_dir: string, replace := false) -> bool {
	if !bridge_sandbox_apple_ref_is_local(ref) {
		out, ok := sandbox_apple_runner({container, "image", "pull", "--", ref}, SANDBOX_APPLE_IMAGE_BUDGET)
		delete(out)
		if !ok do fmt.println("bridge sandbox: cannot pull", ref, "into Apple's container store")
		return ok
	}
	podman := bridge_sandbox_vm_podman_path()
	if podman == "" {
		fmt.println("bridge sandbox:", ref, "is a local image and no podman is available to export it")
		return false
	}
	at := strings.last_index(ref, "@sha256:")
	archive, _ := filepath.join({state_dir, strings.concatenate({"image-", ref[at + len("@sha256:"):][:16], ".oci.tar"}, context.temp_allocator)}, context.temp_allocator)
	defer os.remove(archive)
	saved_out, saved := sandbox_apple_runner({podman, "save", "--format", "oci-archive", "-o", archive, "--", ref}, SANDBOX_APPLE_IMAGE_BUDGET)
	delete(saved_out)
	if !saved {
		fmt.println("bridge sandbox: cannot export", ref, "from the host Podman store")
		return false
	}
	if replace {
		del_out, _ := sandbox_apple_runner({container, "image", "delete", "--", ref}, SANDBOX_APPLE_PROBE_TIMEOUT)
		delete(del_out)
	}
	out, loaded := sandbox_apple_runner({container, "image", "load", "-i", archive}, SANDBOX_APPLE_IMAGE_BUDGET)
	delete(out)
	if !loaded do fmt.println("bridge sandbox: cannot load", ref, "into Apple's container store")
	return loaded
}

@(private = "file")
sandbox_apple_pin_record :: proc(pins_path, ref, digest: string) -> bool {
	existing, _ := os.read_entire_file(pins_path, context.temp_allocator)
	tmp := strings.concatenate({pins_path, ".tmp"}, context.temp_allocator)
	f, err := os.open(tmp, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
	if err != nil do return false
	_, w1 := os.write(f, existing)
	_, w2 := os.write(f, transmute([]byte)strings.concatenate({ref, " ", digest, "\n"}, context.temp_allocator))
	os.close(f)
	if w1 != nil || w2 != nil do return false
	return os.rename(tmp, pins_path) == nil
}

// bridge_sandbox_apple_ensure_image brings the Apple runtime to healthy for
// image_ref: services running, the image present (loaded if missing), its
// stored digest pinned and its version label matching this bridge. It is the
// only way health becomes true; any missing piece sets it false, so launches
// fail closed. A refusal is logged once per distinct reason (the monitor
// re-runs this every 30 s).
bridge_sandbox_apple_ensure_image :: proc(image_ref, container: string) -> bool {
	digest, why := sandbox_apple_verify(image_ref, container)
	ok := why == ""
	was := bridge_sandbox_apple_set_healthy(ok)
	sandbox_apple_log_refusal_once(why)
	if ok && !was do fmt.println("bridge sandbox: Apple container runtime healthy with", image_ref, "(", digest, ")")
	if !ok && was do fmt.println("bridge sandbox: Apple container runtime unhealthy; sandbox launches fail until it is back")
	return ok
}

@(private = "file")
sandbox_apple_refusal_logged: string // heap-owned, under sandbox_runtime_mutex

@(private = "file")
sandbox_apple_log_refusal_once :: proc(why: string) {
	sync.mutex_lock(&sandbox_runtime_mutex)
	defer sync.mutex_unlock(&sandbox_runtime_mutex)
	if sandbox_apple_refusal_logged == why do return
	delete(sandbox_apple_refusal_logged, runtime.heap_allocator())
	sandbox_apple_refusal_logged = strings.clone(why, runtime.heap_allocator())
	if why != "" do fmt.println("bridge sandbox:", why)
}

// sandbox_apple_verify: "" when healthy (with the stored index digest), else
// why not (temp string).
@(private = "file")
sandbox_apple_verify :: proc(image_ref, container: string) -> (digest: string, why: string) {
	if !bridge_sandbox_image_ref_pinned(image_ref) do return "", fmt.tprint("the sandbox image must be referenced by digest:", image_ref)
	if !bridge_sandbox_apple_ensure_running(container) do return "", "Apple container services are not running"
	state_dir := bridge_sandbox_state_dir("sandbox-apple")
	if state_dir == "" do return "", "no bridge state directory for the Apple runtime"
	_ = os.make_directory_all(state_dir)
	_ = os.chmod(state_dir, {.Read_User, .Write_User, .Execute_User})
	pins_path, _ := filepath.join({state_dir, SANDBOX_APPLE_PINS_FILE}, context.temp_allocator)
	pins, _ := os.read_entire_file(pins_path, context.temp_allocator)
	pinned := bridge_sandbox_apple_pin_lookup(string(pins), image_ref)
	img, have := sandbox_apple_inspect(container, image_ref)
	// A local ref's first pin always comes from the image the ref names in the
	// host Podman store, never from whatever already sits under that name in
	// container's store.
	fresh_local := bridge_sandbox_apple_ref_is_local(image_ref) && pinned == ""
	if !have || fresh_local {
		if !sandbox_apple_load(container, image_ref, state_dir, replace = have) do return "", fmt.tprint("cannot bring", image_ref, "into Apple's container store")
		img, have = sandbox_apple_inspect(container, image_ref)
		if !have do return "", fmt.tprint(image_ref, "is not in Apple's container store after loading (or has no arm64 variant)")
	}
	switch bridge_sandbox_apple_pin_check(image_ref, img.index_digest, pinned) {
	case .Mismatch:
		return "", fmt.tprint("refused", image_ref, "- Apple's container store holds it under", img.index_digest, "which does not match its pin; remove the image or", pins_path, "to re-pin")
	case .Pin_New:
		if !sandbox_apple_pin_record(pins_path, image_ref, img.index_digest) do return "", fmt.tprint("cannot record the image pin in", pins_path)
		fmt.println("bridge sandbox: pinned", image_ref, "as", img.index_digest, "in Apple's container store")
	case .Ok:
	}
	if r := bridge_sandbox_image_check(image_ref, img.version_label); r != .None {
		return "", fmt.tprint("refused", image_ref, "-", bridge_sandbox_image_refusal_text(r))
	}
	return img.index_digest, ""
}

// ---- reverse channel paths (REQ-SBX-APL-4/5) --------------------------------------

// The published host socket must fit a unix sun_path (104 bytes on macOS), and
// the bridge state dir is usually too deep for that. Sockets therefore live
// under a short bridge-owned root, $TMPDIR/ham-sbx (macOS gives every user a
// private 0700 $TMPDIR), one 0700 directory per instance. The secret file lives
// in a separate 0700 directory under the state dir, mounted read-only into the
// box at contracts.SANDBOX_APPLE_BOX_SECRET_DIR.

SANDBOX_APPLE_SOCK_ROOT_NAME :: "ham-sbx"

// bridge_sandbox_apple_owned_dir makes dir (mode 0700) and checks it is a real
// directory owned by this user with no group/other access: a pre-planted
// directory or symlink is refused.
bridge_sandbox_apple_owned_dir :: proc(dir: string) -> bool {
	_ = os.make_directory_all(dir)
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	st: posix.stat_t
	if posix.lstat(cdir, &st) != .OK do return false
	if !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.getuid() do return false
	if posix.chmod(cdir, {.IRUSR, .IWUSR, .IXUSR}) != .OK do return false
	return true
}

// bridge_sandbox_apple_sock_root: $TMPDIR/ham-sbx, or /private/tmp/ham-sbx-<uid>
// when TMPDIR is unset (a launchd job may not have it). Either way the
// directory must pass bridge_sandbox_apple_owned_dir before use.
bridge_sandbox_apple_sock_root :: proc() -> string {
	tmp := strings.trim_right(strings.trim_space(os.get_env("TMPDIR", context.temp_allocator)), "/")
	if strings.has_prefix(tmp, "/") {
		root, _ := filepath.join({tmp, SANDBOX_APPLE_SOCK_ROOT_NAME}, context.temp_allocator)
		return root
	}
	return fmt.tprintf("/private/tmp/%s-%d", SANDBOX_APPLE_SOCK_ROOT_NAME, posix.getuid())
}

// bridge_sandbox_apple_channel_paths prepares an instance's channel paths: the
// host path the box's socket is published to, and the secret directory and
// file. ok = false (launch refused) when any directory is not bridge-owned or
// the socket path does not fit.
bridge_sandbox_apple_channel_paths :: proc(instance_id: string) -> (sock_path, secret_dir, secret_file: string, ok: bool) {
	if instance_id == "" || strings.contains_any(instance_id, "/\\. \t\n") do return
	root := bridge_sandbox_apple_sock_root()
	state := bridge_sandbox_state_dir("sandbox-apple")
	if root == "" || state == "" do return
	sock_dir, _ := filepath.join({root, instance_id}, context.temp_allocator)
	sock_path, _ = filepath.join({sock_dir, "ch.sock"}, context.temp_allocator)
	if !local_socket.path_fits(sock_path) do return
	launches, _ := filepath.join({state, "launch"}, context.temp_allocator)
	secret_dir, _ = filepath.join({launches, instance_id}, context.temp_allocator)
	secret_file, _ = filepath.join({secret_dir, contracts.SANDBOX_APPLE_SECRET_FILE_NAME}, context.temp_allocator)
	for d in ([]string{state, root, sock_dir, launches, secret_dir}) do if !bridge_sandbox_apple_owned_dir(d) do return
	// A stale socket from an earlier run of this instance would make the
	// publish fail; the directory is ours, so clear it.
	_ = os.remove(sock_path)
	return sock_path, secret_dir, secret_file, true
}

// bridge_sandbox_apple_channel_cleanup removes an instance's channel paths
// (stop, reap): the secret file (if the dialer did not already), the secret
// and socket directories.
bridge_sandbox_apple_channel_cleanup :: proc(instance_id: string) {
	if instance_id == "" || strings.contains_any(instance_id, "/\\. \t\n") do return
	if state := bridge_sandbox_state_dir("sandbox-apple"); state != "" {
		dir, _ := filepath.join({state, "launch", instance_id}, context.temp_allocator)
		_ = os.remove_all(dir)
	}
	if root := bridge_sandbox_apple_sock_root(); root != "" {
		dir, _ := filepath.join({root, instance_id}, context.temp_allocator)
		_ = os.remove_all(dir)
	}
}

// bridge_sandbox_apple_sweep_channel_leftovers runs once at bridge start: every
// dialer lived in the previous bridge process, so any secret file or socket
// directory still on disk belongs to a launch that can never complete (its
// box is reaped by bridge_sandbox_reap_orphans). Remove them all.
bridge_sandbox_apple_sweep_channel_leftovers :: proc() {
	when ODIN_OS != .Darwin do return // the Apple runtime exists only on macOS
	if state := bridge_sandbox_state_dir("sandbox-apple"); state != "" {
		dir, _ := filepath.join({state, "launch"}, context.temp_allocator)
		_ = os.remove_all(dir)
	}
	if root := bridge_sandbox_apple_sock_root(); root != "" && os.exists(root) && bridge_sandbox_apple_owned_dir(root) {
		handle, err := os.open(root)
		if err != nil do return
		defer os.close(handle)
		entries, _ := os.read_dir(handle, -1, context.temp_allocator)
		for e in entries do _ = os.remove_all(e.fullpath)
	}
}
