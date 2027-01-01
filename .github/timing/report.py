"""Summarises measured builds for the arm64 timing spike.

  report.py build <cold|warm> <seconds>   cargo's timing report and the link log
  report.py profile <dir>                 what rustc-profile wrote
  report.py duplicates                    crates that are built in several versions
  report.py sizes                         size of each binary

Prints notices, which can be read through the public API (job logs and artifacts
need a sign-in), and the same JSON to the job summary.
"""
import collections, glob, json, os, re, subprocess, sys

here = os.path.dirname(os.path.abspath(__file__))
LIMIT = 3800  # GitHub cuts a notice off at 4096 characters


def emit(title, data, rows=None):
    """Prints data as a notice. Drops the last rows if it is too long."""
    data = {"variant": os.environ.get("VARIANT", ""), "repeat": os.environ.get("REPEAT", ""), **data}
    full = dict(data, **(rows or {}))
    short = {**data, **{k: list(v) for k, v in (rows or {}).items()}}
    while len(json.dumps(short)) > LIMIT:
        longest = max(rows, key=lambda k: len(json.dumps(short[k])))
        short[longest].pop()
    print(f"::notice title={title}::{json.dumps(short).replace('%', '%25')}")
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a") as f:
            f.write(f"### {title}\n```json\n{json.dumps(full, indent=1)}\n```\n")


def cargo(*args):
    return subprocess.run(["cargo", *args], check=True, capture_output=True, text=True).stdout


def read_report():
    html = open("target/cargo-timings/cargo-timing.html").read()

    def const(name):
        return json.loads(re.search(rf"const {name} = (\[.*?\n?\]);", html, re.S).group(1))

    return const("UNIT_DATA"), const("CONCURRENCY_DATA"), const("CPU_USAGE")


def label(unit):
    return (unit["name"] + unit["target"]).replace('"', "")


def is_run(unit):
    return unit["mode"] == "run-custom-build"


def frontend(unit):
    """Seconds until dependent crates can start, or None if they need all of it."""
    for name, span in unit.get("sections") or []:
        if name == "frontend":
            return span["end"]
    return None


def blocking_chain(units):
    """From the unit that finished last, back through what each one waited for.

    cargo lists for each unit which others could start once it was done. Returns
    rows of [unit, seconds the next one needed from it, seconds it waited for a
    free CPU before it started].
    """
    by_id = {u["i"]: u for u in units}
    blocker = {}
    for u in units:
        for i in u["unblocked_units"]:
            blocker[i] = (u, u["duration"])
        for i in u["unblocked_rmeta_units"]:
            blocker[i] = (u, frontend(u) or u["duration"])
    current = max(units, key=lambda u: u["start"] + u["duration"])
    needed = current["duration"]
    rows = []
    while current:
        before = blocker.get(current["i"])
        ready = before[0]["start"] + before[1] if before else 0
        rows.append([label(current), round(needed, 1), round(max(0, current["start"] - ready), 1)])
        current, needed = before if before else (None, 0)
    return rows[::-1]


def busy(spans):
    """Wall time during which at least one span was running."""
    total = end = 0.0
    for a, b in sorted(spans):
        total += max(0.0, b - max(a, end))
        end = max(end, b)
    return total


def report_build(phase, seconds):
    units, concurrency, cpu = read_report()
    ours = {p["name"] for p in json.loads(cargo("metadata", "--no-deps", "--format-version", "1"))["packages"]}

    def total(select):
        return round(sum(u["duration"] for u in units if select(u)))

    span = collections.Counter()
    for a, b in zip(concurrency, concurrency[1:]):
        length = b["t"] - a["t"]
        span["all"] += length
        span["active"] += length * a["active"]
        span["one"] += length * (a["active"] == 1)
        span["queued"] += length * (a["waiting"] > 0)
    used = sum((b[0] - a[0]) * b[1] for a, b in zip(cpu, cpu[1:]))
    used_time = cpu[-1][0] - cpu[0][0] if len(cpu) > 1 else 0

    chain = blocking_chain(units)
    emit(f"{phase} build", {
        "cpu": os.environ.get("CPU", ""),
        "vcpus": os.cpu_count(),
        "wall": seconds,
        "units": len(units),
        "ours_sum": total(lambda u: u["name"] in ours),
        "external_sum": total(lambda u: u["name"] not in ours and not is_run(u)),
        "build_scripts_sum": total(is_run),
        "openssl_c": total(lambda u: is_run(u) and u["name"] == "openssl-sys"),
        "aws_lc_c": total(lambda u: is_run(u) and u["name"] == "aws-lc-sys"),
        "cpu_used_percent": round(used / used_time) if used_time else None,
        "average_units_running": round(span["active"] / span["all"], 1) if span["all"] else None,
        "one_unit_running": round(span["one"]),
        "units_queued_for_a_cpu": round(span["queued"]),
        "chain_compiling": round(sum(r[1] for r in chain)),
        "chain_waiting_for_cpu": round(sum(r[2] for r in chain)),
    })

    emit(f"{phase} blocking chain", {"columns": "unit, seconds needed, seconds queued"}, {"chain": chain})

    slowest = sorted((u for u in units if u["name"] in ours), key=lambda u: -u["duration"])
    emit(f"{phase} our crates", {"columns": "unit, start, seconds, of which frontend"}, {
        "crates": [[label(u), round(u["start"]), round(u["duration"]), frontend(u) and round(frontend(u))] for u in slowest]
    })

    external = collections.Counter()
    for u in units:
        if u["name"] not in ours:
            external[f'{u["name"]} {u["version"]}'] += u["duration"]
    if external:
        emit(f"{phase} external crates", {"columns": "crate, seconds with its build script", "crates": len(external)}, {
            "slowest": [[name, round(t, 1)] for name, t in external.most_common(60)]
        })

    log = os.path.join(here, "link.log")
    if os.path.exists(log):
        links = [line.split() for line in open(log)]
        os.remove(log)
        spans = [(float(l[0]), float(l[1])) for l in links]
        emit(f"{phase} links", {
            "columns": "output, seconds, MB",
            "links": len(links),
            "link_sum": round(sum(b - a for a, b in spans), 1),
            "link_wall": round(busy(spans), 1),
        }, {"slowest": sorted(
            ([re.sub(r"-[0-9a-f]{16}$", "", l[3]), round(float(l[1]) - float(l[0]), 1), round(int(l[2]) / 1e6, 1)] for l in links),
            key=lambda r: -r[1])[:30]})


def report_profile(directory):
    crates, generics, origins = [], {}, collections.Counter()
    for path in sorted(glob.glob(f"{directory}/*/")):
        crate = os.path.basename(path.rstrip("/"))
        passes = collections.Counter()
        for line in open(f"{path}passes.jsonl"):
            row = json.loads(line)
            passes[row["pass"]] += row["time"]
        codegen = passes["codegen_crate"] + passes["finish_ongoing_codegen"]
        link = passes["link_crate"] or passes["link"]
        code = 0
        for file in glob.glob(f"{path}*.mono_items.json"):
            # rustc leaves the file empty for a crate that generates no code.
            for item in json.loads(open(file).read() or "[]"):
                code += item["total_estimate"]
                # The first path segment: the crate that the function is from.
                if found := re.search(r"[A-Za-z_]\w*(?=::)", item["name"]):
                    origins[found.group()] += item["total_estimate"]
                entry = generics.setdefault(item["name"], [0, 0, 0])
                entry[0] += item["total_estimate"]
                entry[1] += item["instantiation_count"]
                entry[2] += 1
        crates.append([crate] + [round(t, 1) for t in (
            passes["total"], passes["total"] - codegen - link, codegen, link,
            passes["type_check_crate"], passes["MIR_borrow_checking"], passes["macro_expand_crate"],
        )] + [round(code / 1000)])

    crates.sort(key=lambda r: -r[1])
    emit("profile crates", {
        "columns": "crate-type, total, frontend, codegen, link, type check, borrow check, macros, code size estimate in thousands",
        "total": round(sum(r[1] for r in crates)),
        "frontend": round(sum(r[2] for r in crates)),
        "codegen": round(sum(r[3] for r in crates)),
        "code": sum(r[8] for r in crates),
    }, {"crates": crates})
    emit("profile code by origin", {"columns": "crate the function is from, code size estimate in thousands"}, {
        "origins": [[name, round(n / 1000)] for name, n in origins.most_common(60)]
    })
    top = sorted(generics.items(), key=lambda g: -g[1][0])[:60]
    emit("profile functions", {"columns": "function, code size estimate in thousands, copies, crates with a copy"}, {
        "functions": [[name[:160], round(size / 1000), count, where] for name, (size, count, where) in top]
    })


def report_duplicates():
    target = os.environ["TARGET"]
    packages = re.findall(r"--bin (\S+)", os.environ["BINS"])
    meta = json.loads(cargo("metadata", "--no-deps", "--format-version", "1"))["packages"]
    owners = sorted({p["name"] for p in meta for t in p["targets"] if "bin" in t["kind"] and t["name"] in packages})
    select = [a for name in owners for a in ("-p", name)]
    tree = cargo("tree", "--locked", "--target", target, "-e", "normal,build", "--prefix", "none", *select)
    versions = collections.defaultdict(set)
    for name, version in re.findall(r"^(\S+) v(\S+)", tree, re.M):
        versions[name].add(version)
    many = {n: sorted(v) for n, v in versions.items() if len(v) > 1}
    emit("duplicate crates", {"crates": sum(map(len, versions.values())), "with_several_versions": len(many)}, {
        "versions": [[n, *v] for n, v in sorted(many.items(), key=lambda kv: (-len(kv[1]), kv[0]))]
    })


def report_sizes():
    names = re.findall(r"--bin (\S+)", os.environ["BINS"])
    sizes = {n: os.path.getsize(f'target/{os.environ["TARGET"]}/release/{n}') / 1e6 for n in names}
    emit("binary sizes", {"total_mb": round(sum(sizes.values()), 1), **{n: round(v, 1) for n, v in sizes.items()}})


match sys.argv[1:]:
    case ["build", phase, seconds]:
        report_build(phase, int(seconds))
    case ["profile", directory]:
        report_profile(directory)
    case ["duplicates"]:
        report_duplicates()
    case ["sizes"]:
        report_sizes()
    case _:
        sys.exit(__doc__)
