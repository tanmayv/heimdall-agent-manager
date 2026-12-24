#!/bin/bash
# Re-runs every MR0 check and prints commands with raw output.
set -u
D=$(cd "$(dirname "$0")" && pwd)
IMAGE_TAG=localhost/ham-sandbox:m15r1
DIGEST=$(podman image inspect $IMAGE_TAG --format '{{.Digest}}'); IMAGE=localhost/ham-sandbox@$DIGEST
H='--network none --read-only --cap-drop=all --security-opt no-new-privileges --userns=keep-id --pids-limit 256 --memory 512m'
x() { echo "\$ $*"; eval "$@" 2>&1 | tr -d '\r'; echo; }
echo "### 0. environment"; x "podman --version"; x "podman machine inspect --format '{{.State}} {{.Resources.CPUs}}cpu {{.Resources.Memory}}MiB'"
x "podman machine ssh -- 'grep PRETTY /etc/os-release; uname -m; getenforce'"; echo "image: $IMAGE_TAG = $IMAGE"; echo
echo "### 1. PTY + stop"
x "python3 $D/ptytest.py --signal TERM -- podman machine ssh -- 'tty; stty size; exec sleep 301'"
podman machine ssh -- 'pkill -f "sleep 301"; true'
for sig in TERM KILL INT; do
  x "python3 $D/ptytest.py --signal $sig --container mr0-$sig --remote-grep 'sleep 302' -- $D/sshvm.sh 'podman run -it --name mr0-$sig $H $IMAGE sh -c \"tty; stty size; exec sleep 302\"'"
done
echo "### 2. VM -> Mac loopback"
python3 $D/listen.py 127.0.0.1 47140 > /tmp/mr0-l.log 2>&1 & sleep 1
x "$D/sshvm.sh 'getent hosts host.containers.internal gateway.containers.internal; for h in 192.168.127.254 192.168.127.1; do timeout 3 bash -c \"exec 3<>/dev/tcp/\$h/47140; echo ping-from-vm >&3; cat <&3\" && echo \" <- via \$h\" || echo \"refused/failed via \$h\"; done'"
sleep 1; echo "listener log (python3 listen.py 127.0.0.1 47140):"; cat /tmp/mr0-l.log; echo
echo "### 3. TCP fd into a hardened box"
python3 $D/listen.py 127.0.0.1 47141 > /tmp/mr0-l3.log 2>&1 & sleep 1
x "$D/sshvm.sh 'exec 3<>/dev/tcp/192.168.127.254/47141 && podman run --rm --preserve-fds 1 $H $IMAGE sh -c \"ls /sys/class/net; echo ping-via-tcp-fd >&3; head -c 40 <&3; echo; cat /proc/self/attr/current; echo\"; echo exit=\$?'"
sleep 1; echo "listener log:"; cat /tmp/mr0-l3.log; echo
echo "### 4. Mounts"
M=$HOME/.cache/macos-spike/mnt; mkdir -p $M/ro $M/out; echo hello > $M/ro/f.txt; rm -f $M/out/*
x "podman machine ssh -- 'findmnt -no SOURCE,FSTYPE,OPTIONS /Users; getsebool virt_use_nfs'"
for opt in ro ro,Z ro,z; do x "podman run --rm $H -v $M/ro:/agent/run:$opt $IMAGE cat /agent/run/f.txt"; done
for opt in rw Z; do x "podman run --rm $H -v $M/out:/out:$opt $IMAGE sh -c 'echo $opt > /out/w-$opt.txt && echo wrote'"; done
x "ls -l $M/out"
echo "### 5. ham-ctl from the image, by digest"
x "$D/sshvm.sh 'set -e; mkdir -p ~/.local/share/heimdall-sandbox/bin; c=\$(podman create $IMAGE); podman cp \$c:/usr/local/bin/ham-ctl ~/.local/share/heimdall-sandbox/bin/ham-ctl; podman rm \$c >/dev/null; sha256sum ~/.local/share/heimdall-sandbox/bin/ham-ctl; file ~/.local/share/heimdall-sandbox/bin/ham-ctl; ~/.local/share/heimdall-sandbox/bin/ham-ctl sandbox --help 2>&1 | head -1'"
echo "### 6a. warm latency"
x "SPIKE_IMAGE=$IMAGE python3 $D/lat.py 20"
echo "### 6b. cold latency (3 runs)"
for i in 1 2 3; do x "SPIKE_IMAGE=$IMAGE $D/cold.sh"; done
