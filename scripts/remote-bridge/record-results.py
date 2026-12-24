# record-results.py: local-tests.sh's results, written to .run/results.json and to the
# "Latest automated run" section of RESULTS.md (between the begin/end markers; the
# rest of the file is left as it is). Arguments, in order: results.json, RESULTS.md,
# the image's BUNDLE line, enrol ms, boot ms list, stop ms list, drain s list, PUT
# bytes list, passed, failed, the PASS/FAIL lines.
import datetime
import json
import sys

res, md, bundle, enrol, boots, stops, drains, sizes, npass, nfail, lines = sys.argv[1:]
r = {
    "bundle": bundle,
    "when": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "passed": int(npass),
    "failed": int(nfail),
    "enrol_start_to_hello_ms": int(enrol),
    "cold_boot_to_hello_ms": [int(x) for x in boots.split()],
    "podman_stop_ms": [int(x) for x in stops.split()],
    "bridge_drain_s": [x.strip() for x in drains.split("s") if x.strip()],
    "blob_put_bytes": [int(x) for x in sizes.split()],
}
with open(res, "w") as f:
    json.dump(r, f, indent=1)

begin, end = "<!-- local-tests.sh: begin -->", "<!-- local-tests.sh: end -->"
block = "\n".join([
    begin,
    "## Latest automated run (written by local-tests.sh)",
    "",
    f"- When: {r['when']}",
    f"- Image bundle: `{bundle}`",
    f"- Passed {npass}, failed {nfail}",
    "",
    "```",
    lines.strip(),
    "```",
    end,
])
with open(md) as f:
    text = f.read()
if begin in text and end in text:
    text = text[: text.index(begin)] + block + text[text.index(end) + len(end):]
else:
    text = text.rstrip("\n") + "\n\n" + block + "\n"
with open(md, "w") as f:
    f.write(text)
