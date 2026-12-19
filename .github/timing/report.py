"""Summarise one measured build: cargo's own timing report plus the link log.

Prints a markdown row to the job summary and a notice, which can be read through
the public API (job logs and artifacts need a sign-in).
"""
import json, os, re, sys

phase, seconds = sys.argv[1], int(sys.argv[2])
here = os.path.dirname(os.path.abspath(__file__))

html = open("target/cargo-timings/cargo-timing.html").read()
units = json.loads(re.search(r"UNIT_DATA = (\[.*?\n?\]);", html, re.S).group(1))

links = []
log = os.path.join(here, "link.log")
if os.path.exists(log):
    links = [tuple(map(float, line.split())) for line in open(log)]
    os.remove(log)


def busy(spans):
    """Wall time during which at least one span was running."""
    total, end = 0.0, 0.0
    for a, b in sorted(spans):
        total += max(0.0, b - max(a, end))
        end = max(end, b)
    return total


def is_run(unit):
    return unit.get("mode") == "run-custom-build"


def total(select):
    return round(sum(u["duration"] for u in units if select(u)))


top = sorted(units, key=lambda u: -u["duration"])[:12]
data = {
    "variant": os.environ["VARIANT"],
    "repeat": os.environ["REPEAT"],
    "cpu": os.environ["CPU"],
    "phase": phase,
    "wall": seconds,
    "units": len(units),
    "rustc_sum": total(lambda u: not is_run(u)),
    "build_scripts_sum": total(is_run),
    "aws_lc_c": total(lambda u: is_run(u) and u["name"] == "aws-lc-sys"),
    "openssl_c": total(lambda u: is_run(u) and u["name"] == "openssl-sys"),
    "links": len(links),
    "link_sum": round(sum(b - a for a, b in links), 1),
    "link_wall": round(busy(links), 1),
    "top": [f'{u["name"]}{u.get("target") or ""}={u["duration"]:.0f}@{u["start"]:.0f}' for u in top],
}
print(f"::notice title=timing {phase}::{json.dumps(data)}")
with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
    f.write("```json\n" + json.dumps(data, indent=1) + "\n```\n")
