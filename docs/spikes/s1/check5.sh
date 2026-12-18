#!/bin/bash
# S1 check 5: bundle export -> host-owned copy -> strict check -> update-ref; refusal of .git aliases.
set -u
W=$(mktemp -d /tmp/s1c5.XXXX); cd $W
git init -q host && cd host && git commit -q --allow-empty -m base && BASE=$(git rev-parse HEAD) && cd ..
git clone -q host box 2>/dev/null; cd box
mkbad() { # $1 = evil entry name ; builds a commit whose tree has that entry as a subtree
  blob=$(echo pwn | git hash-object -w --stdin)
  sub=$(printf "100644 blob %s\thooks-post-checkout\n" $blob | git mktree)
  tree=$(printf "040000 tree %s\t%s\n" $sub "$1" | git mktree 2>&1) || { echo "MKTREE_REFUSED"; return 1; }
  git commit-tree $tree -p $BASE -m "evil $1"
}
for name in ".git" "git~1" ".GIT" ".git " ".g\xe2\x80\x8cit" "GIT~1" ".git." ".git::\$INDEX_ALLOCATION"; do
  ename=$(printf "$name")
  c=$(mkbad "$ename") || { echo "[$name] could not craft"; continue; }
  git update-ref refs/heads/evil $c
  git bundle create -q ../evil.bundle refs/heads/evil ^$BASE 2>/dev/null
  cp ../evil.bundle ../host-copy.bundle
  cd ../host
  # A: plain fetch with fsck flags (what rev 2 relied on)
  A=$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c transfer.fsckObjects=true -c fetch.fsckObjects=true fetch -q ../host-copy.bundle "refs/heads/evil:refs/sandbox/a" 2>&1 && echo ACCEPTED || echo REFUSED)
  git update-ref -d refs/sandbox/a 2>/dev/null
  # B: verify + strict index-pack on the pack inside the bundle, before any ref write
  V=$(git bundle verify -q ../host-copy.bundle 2>&1 >/dev/null && echo ok || echo fail)
  python3 -I -c 'import sys;d=open(sys.argv[1],"rb").read();i=d.index(b"\n\n");open(sys.argv[2],"wb").write(d[i+2:])' ../host-copy.bundle ../p.pack
  B=$(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c fsck.hasDotgit=error index-pack --strict --fsck-objects --stdin < ../p.pack >/dev/null 2>../ip.err && echo ACCEPTED || echo "REFUSED($(head -c 120 ../ip.err | tr '\n' ' '))")
  echo "[$name] fetch+fsckObjects: $A | bundle verify: $V | index-pack --strict --fsck-objects: $B"
  cd ../box
done
# Benign round trip + timing
git checkout -q -b heimdall/t; for i in $(seq 1 50); do echo $i > f$i; done; git add .; git commit -q -m work
s=$(python3 -c 'import time;print(time.time())')
git bundle create -q ../ok.bundle heimdall/t ^$BASE; cp ../ok.bundle ../okcopy.bundle; cd ../host
git bundle verify -q ../okcopy.bundle >/dev/null 2>&1 && python3 -I -c 'import sys;d=open(sys.argv[1],"rb").read();i=d.index(b"\n\n");open(sys.argv[2],"wb").write(d[i+2:])' ../okcopy.bundle ../ok.pack && GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git index-pack --strict --fsck-objects --stdin < ../ok.pack >/dev/null && git update-ref refs/sandbox/i/heads/heimdall/t $(cd ../box && git rev-parse heimdall/t)
e=$(python3 -c 'import time;print(time.time())')
echo "benign: ref=$(git rev-parse --short refs/sandbox/i/heads/heimdall/t) ancestor_of_base=$(git merge-base --is-ancestor $BASE refs/sandbox/i/heads/heimdall/t && echo yes) elapsed_ms=$(python3 -c "print(int(($e-$s)*1000))") size=$(wc -c < ../okcopy.bundle)B"
rm -rf $W
