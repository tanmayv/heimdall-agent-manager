//! Daemon-owned stdio transport. Stdout is a bounded, acknowledged log; neither
//! socket writes nor disconnects consume it. No terminal machinery lives here.
use std::collections::{HashMap, VecDeque};
use std::hash::BuildHasher;
use std::io::{Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
#[cfg(test)]
use std::time::Instant;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::daemon::ReplySink;
use crate::dproto::{CtlReply, SpawnRequest, MAX_PIPE_DATA};
use anyhow::{anyhow, Context, Result};

const REPLAY_BYTES: usize = 16 * 1024 * 1024;
// At most 65,536 entries. Charge allocation capacity (minimum 256 bytes)
// plus a separate entry cap: retained payload capacity <=16 MiB and deque
// slots <=2 MiB on 64-bit targets (18 MiB total, excluding allocator metadata).
const REPLAY_ENTRY_CHARGE: usize = 256;
const REPLAY_ENTRIES: usize = REPLAY_BYTES / REPLAY_ENTRY_CHARGE;
const STDIN_BYTES: usize = 4 * 1024 * 1024;
const STDERR_BYTES: usize = 64 * 1024;
const RECEIPTS: usize = 65_536;
const TICK: Duration = Duration::from_millis(5);

// PDEATHSIG is tied to the thread that forked, not the thread group.
// Spawn on one permanent parent thread so closing a control socket doesn't
// signal the child when that socket's reader thread exits.
#[cfg(target_os = "linux")]
fn spawn_pipe_child(cmd: Command) -> std::io::Result<Child> {
    use std::sync::{mpsc, OnceLock};
    type Work = (Command, mpsc::SyncSender<std::io::Result<Child>>);
    static PARENT: OnceLock<std::io::Result<mpsc::Sender<Work>>> = OnceLock::new();
    let parent = PARENT.get_or_init(|| {
        let (send, receive) = mpsc::channel::<Work>();
        std::thread::Builder::new()
            .name("pipe-child-parent".into())
            .spawn(move || {
                while let Ok((mut command, result)) = receive.recv() {
                    let _ = result.send(command.spawn());
                }
            })?;
        Ok(send)
    }).as_ref().map_err(|err| std::io::Error::new(err.kind(), err.to_string()))?;
    let (send, receive) = mpsc::sync_channel(1);
    parent.send((cmd, send)).map_err(std::io::Error::other)?;
    receive.recv().map_err(std::io::Error::other)?
}
#[cfg(not(target_os = "linux"))]
fn spawn_pipe_child(mut cmd: Command) -> std::io::Result<Child> {
    cmd.spawn()
}

/// macOS stand-in for `PR_SET_PDEATHSIG(SIGTERM)`. Runs in the forked child before
/// exec (process group already set): forks a watchdog that stays in the child's
/// process group, holds no inherited descriptor, and waits on kqueue for the
/// daemon and the child. Daemon first: SIGTERM to the child's process group, as
/// the daemon's own `Close` sends. Child first: it just exits. Its membership
/// keeps the group id from being reused while it can still signal it. The child
/// execs only once the watch is armed; a daemon already gone fails the spawn
/// (ESRCH), like the Linux path. Async-signal-safe calls only.
#[cfg(target_os = "macos")]
unsafe fn parent_death_watchdog(daemon: libc::pid_t) -> std::io::Result<()> {
    let child = libc::getpid();
    let mut ready = [0 as libc::c_int; 2];
    if libc::pipe(ready.as_mut_ptr()) != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let watchdog = libc::fork();
    if watchdog < 0 {
        let err = std::io::Error::last_os_error();
        libc::close(ready[0]);
        libc::close(ready[1]);
        return Err(err);
    }
    if watchdog == 0 {
        watchdog_run(daemon, child, ready[1]);
    }
    libc::close(ready[1]);
    // The watchdog reports 0 once armed, else the errno that stopped it.
    let mut status: libc::c_int = libc::EIO;
    let mut got = 0usize;
    let want = std::mem::size_of::<libc::c_int>();
    while got < want {
        let n = libc::read(ready[0], (&mut status as *mut libc::c_int as *mut u8).add(got) as *mut libc::c_void, want - got);
        if n > 0 {
            got += n as usize;
        } else if n < 0 && *libc::__error() == libc::EINTR {
            continue;
        } else {
            status = libc::EIO;
            break;
        }
    }
    libc::close(ready[0]);
    if status != 0 {
        return Err(std::io::Error::from_raw_os_error(status));
    }
    Ok(())
}

#[cfg(target_os = "macos")]
unsafe fn watchdog_run(daemon: libc::pid_t, child: libc::pid_t, report: libc::c_int) -> ! {
    // No inherited descriptor: the child's stdio pipes must close when it exits,
    // and the daemon's sockets and listeners are none of the watchdog's business.
    for fd in 0..libc::getdtablesize() {
        if fd != report {
            libc::close(fd);
        }
    }
    let send = |status: libc::c_int| {
        let _ = libc::write(report, &status as *const libc::c_int as *const libc::c_void, std::mem::size_of::<libc::c_int>());
        libc::close(report);
    };
    let kq = libc::kqueue();
    if kq < 0 {
        send(*libc::__error());
        libc::_exit(0);
    }
    let watch = |pid: libc::pid_t| libc::kevent {
        ident: pid as libc::uintptr_t,
        filter: libc::EVFILT_PROC,
        flags: libc::EV_ADD | libc::EV_RECEIPT,
        fflags: libc::NOTE_EXIT,
        data: 0,
        udata: std::ptr::null_mut(),
    };
    let changes = [watch(daemon), watch(child)];
    let mut receipts: [libc::kevent; 2] = std::mem::zeroed();
    if libc::kevent(kq, changes.as_ptr(), 2, receipts.as_mut_ptr(), 2, std::ptr::null()) != 2 {
        send(*libc::__error());
        libc::_exit(0);
    }
    // EV_RECEIPT: one EV_ERROR entry per change, data = errno (0 armed).
    for r in &receipts {
        if r.flags & libc::EV_ERROR != 0 && r.data != 0 {
            // ESRCH for the daemon: it died before the child could exec.
            send(r.data as libc::c_int);
            libc::_exit(0);
        }
    }
    send(0);
    let mut event: libc::kevent = std::mem::zeroed();
    loop {
        let n = libc::kevent(kq, std::ptr::null(), 0, &mut event, 1, std::ptr::null());
        if n == 1 {
            break;
        }
        if n < 0 && *libc::__error() != libc::EINTR {
            // Cannot watch any more; never signal on a guess.
            libc::_exit(0);
        }
    }
    if event.ident == daemon as libc::uintptr_t {
        libc::killpg(child, libc::SIGTERM);
    }
    libc::_exit(0);
}

struct Owner {
    id: u64,
    sink: ReplySink,
    cursor: u64,
    stderr_cursor: usize,
    ready: bool,
}
struct Receipt {
    hash: [u64; 2],
    done: bool,
}
struct PendingInput {
    id: String,
    data: Vec<u8>,
}
struct State {
    stdout: VecDeque<(u64, Vec<u8>)>,
    stdout_bytes: usize,
    stdout_charge: usize,
    published: u64,
    last: u64,
    acked: u64,
    stderr: VecDeque<u8>,
    stderr_dropped: usize,
    input: VecDeque<PendingInput>,
    input_bytes: usize,
    receipts: HashMap<String, Receipt>,
    owner: Option<Owner>,
    unusable: bool,
}
struct Shared {
    state: Mutex<State>,
    changed: Condvar,
    stop: AtomicBool,
    alive: Arc<AtomicBool>,
    code: AtomicI32,
    child: Mutex<Child>,
    pid: i32,
    instance: String,
    generation: String,
    activity: Arc<AtomicU64>,
    #[cfg(unix)]
    cancel_read: std::os::unix::net::UnixStream,
    #[cfg(unix)]
    cancel_write: std::os::unix::net::UnixStream,
    hashers: [std::collections::hash_map::RandomState; 2],
    #[cfg(windows)]
    job: crate::job::Job,
}

impl Shared {
    fn signal(&self, signal: u8) -> Result<()> {
        // Serializes reaping and signalling: never target a reused process id.
        let _child = self.child.lock().unwrap();
        #[cfg(unix)]
        if !self.alive.load(Ordering::SeqCst) {
            return Ok(());
        }
        #[cfg(unix)]
        if unsafe { libc::killpg(self.pid, signal as i32) } != 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        #[cfg(windows)]
        match signal {
            0 => (),
            1 | 2 | 9 | 15 => self.job.terminate()?,
            _ => return Err(anyhow!("unsupported pipe signal")),
        }
        Ok(())
    }
    fn reply(&self, seq: u64, stream: u8, data: Vec<u8>) -> CtlReply {
        CtlReply::PipeOutput {
            instance: self.instance.clone(),
            generation: self.generation.clone(),
            seq,
            stream,
            data,
        }
    }
    fn done(&self, id: &str) -> CtlReply {
        CtlReply::PipeInputDone {
            instance: self.instance.clone(),
            generation: self.generation.clone(),
            delivery_id: id.into(),
        }
    }
}

pub struct PipeHost {
    shared: Arc<Shared>,
    threads: Vec<JoinHandle<()>>,
    #[cfg(all(test, target_os = "linux"))]
    tids: Arc<Mutex<Vec<i32>>>,
}

impl PipeHost {
    pub fn spawn(spec: &SpawnRequest, activity: Arc<AtomicU64>) -> Result<Self> {
        let mut cmd = Command::new(&spec.argv[0]);
        cmd.args(&spec.argv[1..])
            .env_clear()
            .envs(crate::host::child_env_with(
                crate::host::build_child_env()
                    .into_iter()
                    .filter(|(key, _)| {
                        !matches!(
                            key.as_str(),
                            "HEIMDALL_AGENT_TOKEN" | "HEIMDALL_STARTUP_KEY"
                        )
                    })
                    .collect(),
                &spec.env,
            ));
        if let Some(cwd) = &spec.cwd {
            cmd.current_dir(cwd);
        }
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            cmd.process_group(0);
            #[cfg(target_os = "linux")]
            {
                let daemon = unsafe { libc::getpid() };
                // Install before exec, then close the fork/prctl window. The
                // child must not run provider code if its daemon already died.
                unsafe {
                    cmd.pre_exec(move || {
                        if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) != 0 {
                            return Err(std::io::Error::last_os_error());
                        }
                        if libc::getppid() != daemon {
                            return Err(std::io::Error::from_raw_os_error(libc::ESRCH));
                        }
                        Ok(())
                    });
                }
            }
            // macOS has no PDEATHSIG: a piped child that ignores stdin EOF (Chrome) would
            // outlive a killed daemon, re-parented to launchd and outside any roster (F4).
            // A watchdog armed before exec gives it the Linux semantics.
            #[cfg(target_os = "macos")]
            {
                let daemon = unsafe { libc::getpid() };
                unsafe {
                    cmd.pre_exec(move || {
                        if libc::getppid() != daemon {
                            return Err(std::io::Error::from_raw_os_error(libc::ESRCH));
                        }
                        parent_death_watchdog(daemon)
                    });
                }
            }
        }
        #[cfg(unix)]
        let (cancel_read, cancel_write) = std::os::unix::net::UnixStream::pair()?;
        let mut child = spawn_pipe_child(cmd).context("spawn piped child")?;
        let stdin = child.stdin.take().unwrap();
        let stdout = child.stdout.take().unwrap();
        let stderr = child.stderr.take().unwrap();
        #[cfg(windows)]
        let job = {
            use std::os::windows::io::AsRawHandle;
            match crate::job::Job::assign(child.as_raw_handle() as _) {
                Ok(job) => job,
                Err(e) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(e.into());
                }
            }
        };
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            for fd in [stdin.as_raw_fd(), stdout.as_raw_fd(), stderr.as_raw_fd()] {
                if unsafe { libc::fcntl(fd, libc::F_SETFL, libc::O_NONBLOCK) } < 0 {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(std::io::Error::last_os_error().into());
                }
            }
        }
        let random = std::collections::hash_map::RandomState::new();
        let generation = format!("{:016x}{:016x}", random.hash_one(0u8), random.hash_one(1u8));
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                stdout: VecDeque::new(),
                stdout_bytes: 0,
                stdout_charge: 0,
                published: 0,
                last: 0,
                acked: 0,
                stderr: VecDeque::new(),
                stderr_dropped: 0,
                input: VecDeque::new(),
                input_bytes: 0,
                receipts: HashMap::new(),
                owner: None,
                unusable: false,
            }),
            changed: Condvar::new(),
            stop: AtomicBool::new(false),
            alive: Arc::new(AtomicBool::new(true)),
            code: AtomicI32::new(-1),
            pid: child.id() as i32,
            child: Mutex::new(child),
            instance: spec.instance.clone(),
            generation,
            activity,
            #[cfg(unix)]
            cancel_read,
            #[cfg(unix)]
            cancel_write,
            hashers: [
                std::collections::hash_map::RandomState::new(),
                std::collections::hash_map::RandomState::new(),
            ],
            #[cfg(windows)]
            job,
        });
        let mut host = Self {
            shared,
            threads: Vec::new(),
            #[cfg(all(test, target_os = "linux"))]
            tids: Arc::new(Mutex::new(Vec::new())),
        };
        // Each failed thread start drops host, stopping/reaping the child and
        // joining workers already started. No orphan on resource exhaustion.
        let s = host.shared.clone();
        host.start(move || read_output(s, stdout, false))?;
        let s = host.shared.clone();
        host.start(move || read_output(s, stderr, true))?;
        let s = host.shared.clone();
        host.start(move || write_input(s, stdin))?;
        let s = host.shared.clone();
        host.start(move || dispatch(s))?;
        let s = host.shared.clone();
        host.start(move || wait_child(s))?;
        Ok(host)
    }
    fn start(&mut self, f: impl FnOnce() + Send + 'static) -> Result<()> {
        #[cfg(all(test, target_os = "linux"))]
        let tids = self.tids.clone();
        self.threads
            .push(std::thread::Builder::new().spawn(move || {
                #[cfg(all(test, target_os = "linux"))]
                tids.lock()
                    .unwrap()
                    .push(unsafe { libc::syscall(libc::SYS_gettid) as i32 });
                f();
            })?);
        Ok(())
    }
    pub fn generation(&self) -> &str {
        &self.shared.generation
    }
    pub fn pid(&self) -> i32 {
        self.shared.pid
    }
    pub fn alive_flag(&self) -> Arc<AtomicBool> {
        self.shared.alive.clone()
    }
    pub fn exit_code(&self) -> Option<i32> {
        (!self.shared.alive.load(Ordering::SeqCst)).then(|| self.shared.code.load(Ordering::SeqCst))
    }
    pub fn signal(&self, signal: u8) -> Result<()> {
        self.shared.signal(signal)
    }
    pub fn terminate(&self) {
        let _ = self.signal(15);
    }
    pub fn kill(&self) {
        let _ = self.signal(9);
    }
    pub fn wait_timeout(&self, timeout: Duration) -> Option<i32> {
        let state = self.shared.state.lock().unwrap();
        let _guard = self
            .shared
            .changed
            .wait_timeout_while(state, timeout, |_| self.shared.alive.load(Ordering::SeqCst))
            .unwrap();
        self.exit_code()
    }
    fn check_generation(&self, generation: &str) -> Result<()> {
        if generation != self.generation() {
            return Err(anyhow!("stale_pipe_generation"));
        }
        Ok(())
    }
    pub(crate) fn attach(
        &self,
        id: u64,
        generation: &str,
        after: u64,
        sink: ReplySink,
    ) -> Result<Option<CtlReply>> {
        self.check_generation(generation)?;
        sink.mark_pipe();
        let mut s = self.shared.state.lock().unwrap();
        if after > s.last {
            return Err(anyhow!("pipe_cursor_ahead"));
        }
        if after < s.acked {
            // The control reader queues this after releasing host/state locks.
            // Waiting for socket capacity here could stall the liveness roster.
            return Ok(Some(CtlReply::PipeGap {
                instance: self.shared.instance.clone(),
                generation: generation.into(),
                first_seq: s.acked + 1,
            }));
        }
        if let Some(old) = s.owner.take() {
            if old.id != id {
                old.sink.fence();
            }
        }
        s.published = s.published.max(after);
        s.owner = Some(Owner {
            id,
            sink,
            cursor: after,
            stderr_cursor: 0,
            ready: false,
        });
        self.shared.changed.notify_all();
        Ok(None)
    }
    pub fn detach(&self, id: u64, generation: &str) -> Result<()> {
        self.check_generation(generation)?;
        let mut s = self.shared.state.lock().unwrap();
        if s.owner.as_ref().is_some_and(|o| o.id == id) {
            s.owner = None;
        }
        self.shared.changed.notify_all();
        Ok(())
    }
    pub fn ack(&self, id: u64, generation: &str, through: u64) -> Result<()> {
        self.check_generation(generation)?;
        let mut s = self.shared.state.lock().unwrap();
        let owner = s
            .owner
            .as_ref()
            .filter(|o| o.id == id)
            .ok_or_else(|| anyhow!("pipe_owner_fenced"))?;
        if through > owner.cursor {
            return Err(anyhow!("pipe_ack_ahead"));
        }
        while s.stdout.front().is_some_and(|(seq, _)| *seq <= through) {
            let (_, bytes) = s.stdout.pop_front().unwrap();
            s.stdout_bytes -= bytes.len();
            s.stdout_charge -= bytes.capacity().max(REPLAY_ENTRY_CHARGE);
        }
        s.acked = s.acked.max(through);
        self.shared.changed.notify_all();
        Ok(())
    }
    pub fn input(&self, id: u64, generation: &str, delivery: String, data: Vec<u8>) -> Result<()> {
        self.check_generation(generation)?;
        if data.len() > MAX_PIPE_DATA || delivery.is_empty() || delivery.len() > 4096 {
            return Err(anyhow!("invalid_pipe_input"));
        }
        let hash = [
            self.shared.hashers[0].hash_one(&data),
            self.shared.hashers[1].hash_one(&data),
        ];
        let mut s = self.shared.state.lock().unwrap();
        s.owner
            .as_ref()
            .filter(|o| o.id == id)
            .ok_or_else(|| anyhow!("pipe_owner_fenced"))?;
        if let Some(receipt) = s.receipts.get(&delivery) {
            if receipt.hash != hash {
                return Err(anyhow!("pipe_delivery_mismatch"));
            }
            if receipt.done {
                // Dispatcher emits receipts without risking overflow/disconnect.
                if !s.input.iter().any(|p| p.id == delivery) {
                    s.input.push_back(PendingInput {
                        id: delivery,
                        data: Vec::new(),
                    });
                }
                self.shared.changed.notify_all();
            }
            return Ok(());
        }
        if s.unusable || !self.shared.alive.load(Ordering::SeqCst) {
            return Err(anyhow!("pipe_generation_unusable"));
        }
        if s.receipts.len() >= RECEIPTS {
            return Err(anyhow!("pipe_receipts_exhausted"));
        }
        if data.len() > STDIN_BYTES - s.input_bytes {
            return Err(anyhow!("pipe_input_queue_full_retryable"));
        }
        s.input_bytes += data.len();
        s.receipts
            .insert(delivery.clone(), Receipt { hash, done: false });
        s.input.push_back(PendingInput { id: delivery, data });
        self.shared.changed.notify_all();
        Ok(())
    }
    pub fn stop_io(&self) {
        self.shared.stop.store(true, Ordering::SeqCst);
        #[cfg(unix)]
        let _ = self.shared.cancel_write.shutdown(std::net::Shutdown::Both);
        if let Some(owner) = self.shared.state.lock().unwrap().owner.take() {
            owner.sink.fence();
        }
        self.shared.changed.notify_all();
    }
}

impl Drop for PipeHost {
    fn drop(&mut self) {
        self.stop_io();
        self.kill();
        // Reap here as well if the wait thread could not be started.
        let _ = self.shared.child.lock().unwrap().wait();
        for t in self.threads.drain(..) {
            let _ = t.join();
        }
    }
}

/// How often a stopped child is re-checked (macOS `waitid` reports it at once).
const STOPPED_POLL: Duration = Duration::from_millis(50);

/// Blocks until the child has terminated, without reaping it. Returns false
/// when the wait itself failed (for example, the child was already reaped).
#[cfg(unix)]
fn wait_terminated(pid: i32) -> bool {
    loop {
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let rc = unsafe {
            libc::waitid(libc::P_PID, pid as _, &mut info, libc::WEXITED | libc::WNOWAIT)
        };
        if rc != 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return false;
        }
        // macOS also returns (immediately and repeatedly, si_code CLD_STOPPED)
        // while the child is stopped, though WSTOPPED was not asked for. Only a
        // real termination counts; poll gently until the child runs or dies.
        if matches!(info.si_code, libc::CLD_EXITED | libc::CLD_KILLED | libc::CLD_DUMPED) {
            return true;
        }
        std::thread::sleep(STOPPED_POLL);
    }
}

#[cfg(windows)]
fn wait_terminated(s: &Shared) -> bool {
    use std::os::windows::io::AsRawHandle;
    let handle = s.child.lock().unwrap().as_raw_handle();
    unsafe {
        windows_sys::Win32::System::Threading::WaitForSingleObject(handle as _, u32::MAX);
    }
    true
}

// Wait without reaping so signal() remains serialized with the actual reap:
// a PID cannot be reused between its alive check and killpg. The reap under
// the child lock never blocks, so signal() (Stop, Close) can always proceed.
fn wait_child(s: Arc<Shared>) {
    loop {
        #[cfg(unix)]
        let terminated = wait_terminated(s.pid);
        #[cfg(windows)]
        let terminated = wait_terminated(&s);
        let mut child = s.child.lock().unwrap();
        match child.try_wait() {
            Ok(Some(status)) => {
                #[cfg(unix)]
                {
                    use std::os::unix::process::ExitStatusExt;
                    s.code.store(
                        status
                            .code()
                            .unwrap_or_else(|| 128 + status.signal().unwrap_or(0)),
                        Ordering::SeqCst,
                    );
                }
                #[cfg(windows)]
                s.code.store(status.code().unwrap_or(-1), Ordering::SeqCst);
            }
            Ok(None) => {
                // Not terminated after all: release the lock and wait again,
                // backing off if the wait itself is failing.
                drop(child);
                if !terminated {
                    std::thread::sleep(STOPPED_POLL);
                }
                continue;
            }
            // Already reaped elsewhere, or unwaitable: no code to record. Drop
            // still kills and reaps under this lock, so no zombie is left.
            Err(_) => (),
        }
        // Still holding the child lock (lock order child -> state): signal()
        // must see alive=false before it can killpg a reaped, reusable pid.
        let _state = s.state.lock().unwrap();
        s.alive.store(false, Ordering::SeqCst);
        s.changed.notify_all();
        return;
    }
}

#[cfg(unix)]
trait PipeRead: Read + std::os::fd::AsRawFd {}
#[cfg(unix)]
impl<T: Read + std::os::fd::AsRawFd> PipeRead for T {}
#[cfg(not(unix))]
trait PipeRead: Read {}
#[cfg(not(unix))]
impl<T: Read> PipeRead for T {}

// Only the owning reader closes its descriptor. Shutdown wakes poll through a
// separate cancellation socket, including when descendants retain stdout.
fn read_output(s: Arc<Shared>, mut reader: impl PipeRead, stderr: bool) {
    let mut buf = [0; MAX_PIPE_DATA];
    loop {
        if s.stop.load(Ordering::SeqCst) {
            return;
        }
        if !stderr {
            let mut state = s.state.lock().unwrap();
            while (state.stdout_charge > REPLAY_BYTES - MAX_PIPE_DATA
                || state.stdout.len() >= REPLAY_ENTRIES)
                && !s.stop.load(Ordering::SeqCst)
            {
                state = s.changed.wait(state).unwrap();
            }
            if s.stop.load(Ordering::SeqCst) {
                return;
            }
        }
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            let mut fds = [
                libc::pollfd {
                    fd: reader.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                },
                libc::pollfd {
                    fd: s.cancel_read.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                },
            ];
            let rc = unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) };
            if s.stop.load(Ordering::SeqCst) || fds[1].revents != 0 {
                return;
            }
            if rc < 0 {
                if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return;
            }
        }
        match reader.read(&mut buf) {
            Ok(0) => return,
            Ok(n) => {
                s.activity.store(
                    SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_secs(),
                    Ordering::SeqCst,
                );
                let mut state = s.state.lock().unwrap();
                if stderr {
                    let excess = (state.stderr.len() + n).saturating_sub(STDERR_BYTES);
                    for _ in 0..excess {
                        state.stderr.pop_front();
                    }
                    state.stderr_dropped += excess;
                    state.stderr.extend(&buf[..n]);
                } else {
                    append_stdout(&mut state, &buf[..n]);
                }
                s.changed.notify_all();
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => (),
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => (),
            Err(_) => return,
        }
    }
}

// Never mutate a published sequence: reconnect must replay identical bytes.
fn append_stdout(state: &mut State, data: &[u8]) {
    let published = state.published;
    if let Some((seq, tail)) = state.stdout.back_mut() {
        if *seq > published && tail.len() + data.len() <= MAX_PIPE_DATA {
            let old = tail.capacity().max(REPLAY_ENTRY_CHARGE);
            tail.extend_from_slice(data);
            state.stdout_charge += tail.capacity().max(REPLAY_ENTRY_CHARGE) - old;
            state.stdout_bytes += data.len();
            return;
        }
    }
    state.last += 1;
    let chunk = data.to_vec();
    state.stdout_charge += chunk.capacity().max(REPLAY_ENTRY_CHARGE);
    state.stdout_bytes += chunk.len();
    state.stdout.push_back((state.last, chunk));
}

// One attempt only. Even a failure after a successful prefix poisons the
// generation; the caller must never create a receipt or retry the remainder.
fn write_pending(s: &Shared, writer: &mut impl Write, data: &[u8]) -> bool {
    let mut offset = 0;
    while offset < data.len() {
        if s.stop.load(Ordering::SeqCst) {
            return false;
        }
        match writer.write(&data[offset..]) {
            Ok(n) if n > 0 => offset += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => (),
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => std::thread::sleep(TICK),
            _ => {
                s.state.lock().unwrap().unusable = true;
                let _ = s.signal(9);
                return false;
            }
        }
    }
    true
}

fn write_input(s: Arc<Shared>, mut writer: impl Write) {
    loop {
        let mut state = s.state.lock().unwrap();
        while state.input.is_empty() && !s.stop.load(Ordering::SeqCst) {
            state = s.changed.wait(state).unwrap();
        }
        if s.stop.load(Ordering::SeqCst) {
            return;
        }
        let pending = state.input.pop_front().unwrap();
        let already_done = state.receipts[&pending.id].done;
        drop(state);
        if !already_done && !write_pending(&s, &mut writer, &pending.data) {
            return;
        }
        let mut state = s.state.lock().unwrap();
        state.input_bytes -= pending.data.len();
        state.receipts.get_mut(&pending.id).unwrap().done = true;
        // A completed receipt is retained even with no socket. Retrying the
        // persisted id after reattachment returns it without writing again.
        loop {
            if s.stop.load(Ordering::SeqCst) {
                return;
            }
            let Some(owner) = &state.owner else {
                break;
            };
            if !owner.ready {
                state = s.changed.wait(state).unwrap();
                continue;
            }
            match owner.sink.try_send_pipe(s.done(&pending.id)) {
                Ok(true) | Err(()) => break,
                Ok(false) => {
                    state = s.changed.wait_timeout(state, TICK).unwrap().0;
                }
            }
        }
    }
}

fn dispatch(s: Arc<Shared>) {
    loop {
        let mut state = s.state.lock().unwrap();
        if s.stop.load(Ordering::SeqCst) {
            return;
        }
        if let Some(owner) = &state.owner {
            let reply = if !owner.ready {
                Some(CtlReply::PipeReady {
                    instance: s.instance.clone(),
                    generation: s.generation.clone(),
                    first_seq: state.acked + 1,
                    last_seq: state.last,
                })
            } else if let Some((seq, data)) = state.stdout.front().and_then(|(front, _)| {
                owner
                    .cursor
                    .checked_add(1)?
                    .checked_sub(*front)
                    .and_then(|index| usize::try_from(index).ok())
                    .and_then(|index| state.stdout.get(index))
            }) {
                Some(s.reply(*seq, 1, data.clone()))
            } else if owner.stderr_cursor < state.stderr_dropped {
                Some(
                    s.reply(
                        0,
                        2,
                        format!(
                            "[ham-pty-host: stderr truncated {} bytes]\n",
                            state.stderr_dropped - owner.stderr_cursor
                        )
                        .into_bytes(),
                    ),
                )
            } else if owner.stderr_cursor < state.stderr_dropped + state.stderr.len() {
                let skip = owner.stderr_cursor - state.stderr_dropped;
                Some(s.reply(0, 2, state.stderr.iter().skip(skip).copied().collect()))
            } else {
                None
            };
            if let Some(reply) = reply {
                match owner.sink.try_send_pipe(reply.clone()) {
                    Ok(true) => {
                        match reply {
                            CtlReply::PipeReady { .. } => {
                                state.owner.as_mut().unwrap().ready = true;
                                s.changed.notify_all();
                            }
                            CtlReply::PipeOutput { seq, stream: 1, .. } => {
                                state.owner.as_mut().unwrap().cursor = seq;
                                state.published = state.published.max(seq);
                            }
                            _ => {
                                // Retain the diagnostic tail independently of
                                // socket delivery. Each new owner sees it once.
                                let cursor = state.owner.as_ref().unwrap().stderr_cursor;
                                let through = if cursor < state.stderr_dropped {
                                    state.stderr_dropped
                                } else {
                                    state.stderr_dropped + state.stderr.len()
                                };
                                state.owner.as_mut().unwrap().stderr_cursor = through;
                            }
                        }
                        continue;
                    }
                    Err(()) => {
                        state.owner = None;
                    }
                    Ok(false) => {
                        // Only a full subscriber queue needs a timed retry.
                        // Idle dispatchers wait indefinitely below.
                        drop(s.changed.wait_timeout(state, TICK).unwrap());
                        continue;
                    }
                }
            }
        }
        drop(s.changed.wait(state).unwrap());
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::daemon::reply_channel;
    use crate::dproto::{read_ctl_reply, SpawnMode};
    use std::io::Cursor;

    fn spawn(script: &str) -> PipeHost {
        PipeHost::spawn(
            &SpawnRequest {
                instance: "pipe-unit".into(),
                mode: SpawnMode::Pipe,
                argv: vec!["sh".into(), "-c".into(), script.into()],
                ..Default::default()
            },
            Arc::new(AtomicU64::new(0)),
        )
        .unwrap()
    }
    fn wait(pred: impl Fn() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(8);
        while !pred() {
            assert!(Instant::now() < deadline, "condition timed out");
            std::thread::sleep(TICK);
        }
    }

    #[test]
    fn pipe_one_byte_unacked_replay_has_bounded_allocations_and_coalesces() {
        let h = spawn("exec cat");
        let mut state = h.shared.state.lock().unwrap();
        for _ in 0..MAX_PIPE_DATA {
            append_stdout(&mut state, b"x");
        }
        assert_eq!(state.stdout.len(), 1);
        assert_eq!(state.stdout[0].1.len(), MAX_PIPE_DATA);
        // Published chunks must be immutable, even after detaching.
        state.published = state.last;
        while state.stdout_charge <= REPLAY_BYTES - MAX_PIPE_DATA
            && state.stdout.len() < REPLAY_ENTRIES
        {
            append_stdout(&mut state, b"x");
            state.published = state.last;
        }
        assert_eq!(state.stdout[0].1.len(), MAX_PIPE_DATA);
        assert!(state.stdout.len() <= REPLAY_ENTRIES);
        assert!(state.stdout_charge <= REPLAY_BYTES);
        let payload_capacity: usize = state.stdout.iter().map(|(_, v)| v.capacity()).sum();
        let slots = state.stdout.capacity() * std::mem::size_of::<(u64, Vec<u8>)>();
        assert!(payload_capacity + slots <= 18 * 1024 * 1024);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn pipe_idle_workers_have_no_periodic_wakeups() {
        let h = spawn("exec cat");
        let (sink, rx) = reply_channel(None);
        h.attach(1, h.generation(), 0, sink).unwrap();
        drop(rx.recv_timeout(Duration::from_secs(3)).unwrap());
        wait(|| h.tids.lock().unwrap().len() == 5);
        // Let startup and attach notifications finish before measuring.
        std::thread::sleep(Duration::from_millis(100));
        let switches = || {
            h.tids
                .lock()
                .unwrap()
                .iter()
                .map(|tid| {
                    let status =
                        std::fs::read_to_string(format!("/proc/self/task/{tid}/status")).unwrap();
                    status
                        .lines()
                        .filter(|line| line.contains("ctxt_switches:"))
                        .map(|line| {
                            line.split_whitespace()
                                .last()
                                .unwrap()
                                .parse::<u64>()
                                .unwrap()
                        })
                        .sum::<u64>()
                })
                .collect::<Vec<_>>()
        };
        let before = switches();
        std::thread::sleep(Duration::from_millis(150));
        assert_eq!(before, switches(), "idle pipe workers must remain blocked");
    }

    #[test]
    fn pipe_full_replay_pauses_then_delivers_every_byte_and_keeps_exit_tail() {
        let h = spawn("printf '%131072s' d >&2; i=0; while test \"$i\" -lt 5120; do printf '%4096s' x; i=$((i+1)); done");
        wait(|| h.shared.state.lock().unwrap().stdout_charge > REPLAY_BYTES - MAX_PIPE_DATA);
        {
            let s = h.shared.state.lock().unwrap();
            assert!(s.stdout_bytes <= REPLAY_BYTES);
            assert_eq!(s.stderr.len(), STDERR_BYTES);
            assert!(s.stderr_dropped > 0);
        }
        assert!(h.exit_code().is_none(), "child must block, not lose output");
        let (sink, rx) = reply_channel(None);
        h.attach(1, h.generation(), 0, sink.clone()).unwrap();
        wait(|| sink.queue_state().0 > 512 * 1024);
        assert!(sink.queue_state().0 <= 1024 * 1024);
        assert!(
            !sink.queue_state().1,
            "full pipe subscription must stay connected"
        );
        let frame = rx.recv_timeout(Duration::from_secs(3)).unwrap();
        assert!(matches!(
            read_ctl_reply(&mut Cursor::new(&frame.bytes)).unwrap(),
            Some(CtlReply::PipeReady { .. })
        ));
        drop(frame);
        let mut bytes = 0;
        let mut last = 0;
        while bytes < 5120 * 4096 {
            let frame = rx.recv_timeout(Duration::from_secs(5)).unwrap();
            match read_ctl_reply(&mut Cursor::new(&frame.bytes))
                .unwrap()
                .unwrap()
            {
                CtlReply::PipeOutput {
                    seq,
                    stream: 1,
                    data,
                    ..
                } => {
                    assert_eq!(seq, last + 1);
                    last = seq;
                    bytes += data.len();
                    h.ack(1, h.generation(), seq).unwrap();
                }
                CtlReply::PipeOutput {
                    seq: 0, stream: 2, ..
                } => (),
                r => panic!("{r:?}"),
            }
        }
        assert_eq!(bytes, 20 * 1024 * 1024);
        wait(|| h.exit_code().is_some());
        assert_eq!(h.exit_code(), Some(0));
        assert_eq!(h.shared.state.lock().unwrap().stdout_bytes, 0);
    }

    #[test]
    fn pipe_stderr_retains_diagnostic_tail_and_truncation_across_reattach() {
        let h = spawn("printf '%131072s' d >&2; exec cat");
        wait(|| h.shared.state.lock().unwrap().stderr_dropped == STDERR_BYTES);
        for id in [1, 2] {
            let (sink, rx) = reply_channel(None);
            h.attach(id, h.generation(), 0, sink).unwrap();
            let mut diagnostic = Vec::new();
            while diagnostic.len() < STDERR_BYTES {
                let frame = rx.recv_timeout(Duration::from_secs(3)).unwrap();
                match read_ctl_reply(&mut Cursor::new(&frame.bytes))
                    .unwrap()
                    .unwrap()
                {
                    CtlReply::PipeReady { .. } => (),
                    CtlReply::PipeOutput {
                        seq: 0,
                        stream: 2,
                        data,
                        ..
                    } => {
                        diagnostic.extend(data);
                    }
                    r => panic!("{r:?}"),
                }
            }
            assert!(diagnostic.starts_with(b"[ham-pty-host: stderr truncated 65536 bytes]\n"));
            assert_eq!(
                diagnostic.len(),
                STDERR_BYTES + b"[ham-pty-host: stderr truncated 65536 bytes]\n".len()
            );
            assert_eq!(*diagnostic.last().unwrap(), b'd');
            h.detach(id, h.generation()).unwrap();
            assert_eq!(h.shared.state.lock().unwrap().stderr.len(), STDERR_BYTES);
        }
    }

    #[test]
    fn pipe_owner_fencing_receipt_exhaustion_and_input_budget_are_atomic() {
        let h = spawn("sleep 60");
        let (sink, _rx) = reply_channel(None);
        h.attach(1, h.generation(), 0, sink).unwrap();
        let (sink2, _rx2) = reply_channel(None);
        h.attach(2, h.generation(), 0, sink2).unwrap();
        assert!(h
            .input(1, h.generation(), "stale".into(), vec![1])
            .unwrap_err()
            .to_string()
            .contains("fenced"));
        assert!(h.ack(1, h.generation(), 0).is_err());
        assert!(h.attach(3, "wrong", 0, reply_channel(None).0).is_err());
        assert!(h
            .attach(3, h.generation(), 1, reply_channel(None).0)
            .is_err());
        {
            let mut s = h.shared.state.lock().unwrap();
            s.input_bytes = STDIN_BYTES;
        }
        assert!(h
            .input(2, h.generation(), "full".into(), vec![1])
            .unwrap_err()
            .to_string()
            .contains("retryable"));
        assert!(!h.shared.state.lock().unwrap().receipts.contains_key("full"));
        {
            let mut s = h.shared.state.lock().unwrap();
            s.input_bytes = 0;
            for n in 0..RECEIPTS {
                s.receipts.insert(
                    n.to_string(),
                    Receipt {
                        hash: [0, 0],
                        done: true,
                    },
                );
            }
        }
        assert!(h
            .input(2, h.generation(), "exhausted".into(), vec![1])
            .unwrap_err()
            .to_string()
            .contains("exhausted"));
    }

    #[test]
    fn pipe_blocked_stdin_counts_inflight_bytes_and_rejects_overflow_without_receipt() {
        let h = spawn("sleep 60");
        let (sink, _rx) = reply_channel(None);
        h.attach(1, h.generation(), 0, sink).unwrap();
        // No child reads stdin. The first write blocks in the OS pipe and must
        // continue counting toward the combined queued + in-flight input bound.
        let mut overflow = None;
        // The kernel can consume some complete chunks before it blocks; its
        // capacity varies across systems and is separate from our 4 MiB bound.
        for n in 0..1024 {
            let delivery = n.to_string();
            if let Err(error) = h.input(
                1,
                h.generation(),
                delivery.clone(),
                vec![b'x'; MAX_PIPE_DATA],
            ) {
                assert!(error.to_string().contains("retryable"), "{error}");
                overflow = Some(delivery);
                break;
            }
        }
        let overflow = overflow.expect("unread stdin must eventually apply backpressure");
        let state = h.shared.state.lock().unwrap();
        assert_eq!(state.input_bytes, STDIN_BYTES);
        assert!(!state.receipts.contains_key(&overflow));
    }

    /// Names the re-executed test binary that plays a daemon in
    /// `pipe_child_dies_with_its_daemon`.
    const DAEMON_STAND_IN_ENV: &str = "HAM_PTY_HOST_TEST_PIPE_DAEMON";

    fn process_alive(pid: i32) -> bool {
        unsafe { libc::kill(pid, 0) == 0 }
    }

    fn group_alive(pgid: i32) -> bool {
        unsafe { libc::killpg(pgid, 0) == 0 }
    }

    /// The daemon in `pipe_child_dies_with_its_daemon`: hosts one piped child
    /// that, like Chrome, ignores stdin EOF and SIGHUP, reports its pid and
    /// waits to be killed.
    #[test]
    #[ignore]
    fn pipe_daemon_stand_in() {
        if std::env::var(DAEMON_STAND_IN_ENV).is_err() {
            return;
        }
        let h = spawn("trap '' HUP; exec sleep 600");
        println!("PIPE_CHILD_PID={}", h.pid());
        std::io::stdout().flush().unwrap();
        loop {
            std::thread::sleep(Duration::from_secs(60));
        }
    }

    /// F4: a piped child must not outlive its daemon (Linux: PDEATHSIG; macOS:
    /// the kqueue watchdog), or it runs on outside any roster.
    #[test]
    fn pipe_child_dies_with_its_daemon() {
        use std::io::BufRead;
        let mut daemon = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["pipe_host::tests::pipe_daemon_stand_in", "--exact", "--ignored", "--nocapture", "--test-threads=1"])
            .env(DAEMON_STAND_IN_ENV, "1")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        // libtest prints "test <name> ... " with no newline before the stand-in's
        // own output, so the pid is searched for anywhere in a line.
        let stdout = daemon.stdout.take().unwrap();
        let (send, receive) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for line in std::io::BufReader::new(stdout).lines().map_while(|l| l.ok()) {
                if let Some((_, pid)) = line.split_once("PIPE_CHILD_PID=") {
                    let _ = send.send(pid.trim().parse::<i32>().unwrap());
                }
            }
        });
        let Ok(pid) = receive.recv_timeout(Duration::from_secs(10)) else {
            let _ = daemon.kill();
            let _ = daemon.wait();
            panic!("stand-in daemon never reported its piped child");
        };
        assert!(process_alive(pid), "piped child must run while its daemon does");
        daemon.kill().unwrap(); // SIGKILL: no shutdown path runs
        daemon.wait().unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while process_alive(pid) && Instant::now() < deadline {
            std::thread::sleep(TICK);
        }
        let survived = process_alive(pid);
        if survived {
            unsafe { libc::killpg(pid, libc::SIGKILL) };
        }
        assert!(!survived, "piped child {pid} outlived its SIGKILLed daemon");
        // Nothing of its process group (a watchdog) lingers either.
        wait(|| !group_alive(pid));
    }

    /// The parent-death watch is the child's only: a child that exits on its own
    /// leaves no process behind in its group, and its stdout still ends.
    #[test]
    fn pipe_child_exit_leaves_nothing_in_its_group() {
        let h = spawn("echo done");
        let pid = h.pid();
        wait(|| h.exit_code().is_some());
        assert_eq!(h.exit_code(), Some(0));
        wait(|| !group_alive(pid));
    }

    /// Runs `f` on another thread and fails if it does not finish within
    /// `limit`. On a hang the child's group is SIGKILLed first, so the stuck
    /// thread (and the test's own `PipeHost` drop) can finish.
    fn within<T: Send + 'static>(pid: i32, limit: Duration, what: &str, f: impl FnOnce() -> T + Send + 'static) -> T {
        let (send, receive) = std::sync::mpsc::channel();
        let started = Instant::now();
        std::thread::spawn(move || {
            let _ = send.send(f());
        });
        match receive.recv_timeout(limit) {
            Ok(value) => value,
            Err(_) => {
                unsafe { libc::killpg(pid, libc::SIGKILL) };
                panic!("{what} hung for {:?} (child {pid})", started.elapsed());
            }
        }
    }

    /// N3 (REQ-HP-11): stop and continue are not exits. macOS `waitid` returns
    /// for a stopped child; the wait thread must not then block in a reap that
    /// holds the child lock, or every later signal (Stop, Close) hangs.
    #[test]
    fn pipe_stopped_child_never_blocks_signal_or_close() {
        let h = Arc::new(spawn("exec sleep 600"));
        let pid = h.pid();
        // Stopped, then continued: the child keeps running and is signalable.
        assert_eq!(unsafe { libc::kill(pid, libc::SIGSTOP) }, 0);
        std::thread::sleep(Duration::from_millis(200));
        assert_eq!(unsafe { libc::kill(pid, libc::SIGCONT) }, 0);
        std::thread::sleep(Duration::from_millis(200));
        let host = h.clone();
        within(pid, Duration::from_secs(3), "signal after SIGSTOP/SIGCONT", move || host.signal(0).unwrap());
        assert!(h.exit_code().is_none(), "a stopped then continued child has not exited");
        // Left stopped: signalling still returns, and the daemon's close
        // sequence (TERM, grace, KILL) ends the child.
        assert_eq!(unsafe { libc::kill(pid, libc::SIGSTOP) }, 0);
        std::thread::sleep(Duration::from_millis(200));
        let host = h.clone();
        within(pid, Duration::from_secs(3), "signal of a stopped child", move || host.signal(0).unwrap());
        assert!(h.exit_code().is_none(), "a stopped child has not exited");
        let host = h.clone();
        let code = within(pid, Duration::from_secs(5), "close of a stopped child", move || {
            host.stop_io();
            host.terminate();
            if host.wait_timeout(Duration::from_millis(750)).is_none() {
                host.kill();
            }
            host.wait_timeout(Duration::from_secs(3))
        });
        assert!(code.is_some(), "a stopped child must end on close");
        let host = Arc::try_unwrap(h).unwrap_or_else(|_| panic!("host still shared"));
        within(pid, Duration::from_secs(3), "drop", move || drop(host));
    }

    #[test]
    fn pipe_partial_stdin_failure_kills_generation_and_never_receipts() {
        let h = spawn("sleep 60");
        let (sink, _rx) = reply_channel(None);
        h.attach(1, h.generation(), 0, sink).unwrap();
        struct Partial {
            wrote: bool,
        }
        impl Write for Partial {
            fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
                if !self.wrote {
                    self.wrote = true;
                    Ok(1)
                } else {
                    Err(std::io::ErrorKind::BrokenPipe.into())
                }
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        h.shared.state.lock().unwrap().receipts.insert(
            "partial".into(),
            Receipt {
                hash: [0, 0],
                done: false,
            },
        );
        assert!(!write_pending(
            &h.shared,
            &mut Partial { wrote: false },
            b"abc"
        ));
        wait(|| h.exit_code().is_some());
        assert!(h.shared.state.lock().unwrap().unusable);
        assert!(!h.shared.state.lock().unwrap().receipts["partial"].done);
        assert!(h.input(1, h.generation(), "new".into(), vec![1]).is_err());
    }
}
