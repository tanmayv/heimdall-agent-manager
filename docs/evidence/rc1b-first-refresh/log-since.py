# Print `podman logs -t` lines as seconds after a start epoch (argv[1]).
import datetime, re, sys
t0 = float(sys.argv[1])
for line in sys.stdin:
    ts, _, rest = line.strip().partition(" ")
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?(Z|[+-]\d\d:\d\d)", ts)
    if not m: continue
    base = datetime.datetime.fromisoformat(m.group(1) + ("+00:00" if m.group(3) == "Z" else m.group(3)))
    frac = float("0" + (m.group(2) or ".0"))
    print(f"{base.timestamp() + frac - t0:6.2f}s {rest}")
