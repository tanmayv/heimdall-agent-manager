# A3: Apple `container` signal, stop and reap probes

These ran on the Mac mini: `container` 1.8.0, macOS 27.2.1, the S2 image `localhost/ham-sandbox@sha256:0dac3747…`. The raw transcript is in `output.txt`.

| Script | What it does | How state is read |
|---|---|---|
| `sigprobe.py` | Starts `container run -t -i --init … sh -c "trap … INT; sleep 300 & wait; …"` under a PTY (`pty.fork`). After 3 s it does one of two things: sends SIGTERM, SIGINT, SIGHUP or SIGKILL **to the client pid** (`os.kill(pid, sig)`), or writes `\x03` (Ctrl-C) **to the PTY master**. | `container inspect` (`status.state`) before and 3 s after; `waitpid(WNOHANG)` on the client; PTY output read from the master. |
| `orphan.py` | Kills the client with SIGKILL or SIGHUP 4 s after the start. | `container inspect` at +0/1/3/6/10 s. |
| `wrapprobe.py` | Runs the real wrapper: a darwin `ham-ctl` built from this branch, `sandbox launch --runtime apple`. Case 1: SIGTERM to the wrapper. Case 2: `--wall-clock 2`. Case 3: a box orphaned by a SIGKILLed client, then `ham-ctl sandbox reap --runtime apple` twice. | `container inspect`, the JSONL record and the saved log in the log dir. |
| `ptyrun.py` | The PTY runner the opt-in real Odin tests use (`HEIMDALL_TEST_PTY_RUNNER`). | — |

## Results

- **Signals to the bare client** (SIGTERM, SIGINT, SIGHUP, SIGKILL) never stop the box. SIGHUP and SIGKILL end the client and **orphan the running box**.
- **Ctrl-C bytes on the PTY** reach the box as SIGINT (`got-int`). This is MR0 rule 3.
- **A stop always goes through `container stop`:**
  - the wrapper runs it on a signal or at the wall clock (SIGTERM: stopped in 0.4 s; wall clock 2 s: stopped at 2.4 s, logs saved);
  - the bridge's reap runs it before the PTY closes, and its start-up orphan pass finds a left-over box by label (reaped once; a second reap is a no-op).
