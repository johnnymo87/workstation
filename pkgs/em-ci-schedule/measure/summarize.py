#!/usr/bin/env python3
"""Summarize sample.sh output (bead stue2). usage: summarize.py OUT.tsv [NCPU]"""
import collections, os, sys

rows = collections.defaultdict(dict)  # ts -> cg -> fields
for line in open(sys.argv[1]):
    f = line.rstrip("\n").split("\t")
    rows[int(f[0])][f[1]] = f[2:]
ncpu = int(sys.argv[2]) if len(sys.argv) > 2 else os.cpu_count()
ts = sorted(rows)


def pct(xs, p):
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return None
    return xs[min(len(xs) - 1, int(round(p / 100 * (len(xs) - 1))))]


def fnum(s):
    try:
        return float(s)
    except (TypeError, ValueError):
        return None


series = collections.defaultdict(list)
for a, b in zip(ts, ts[1:]):
    dt = (b - a) * 1e6
    cores = {}
    for cg in rows[b]:
        if cg in ("meminfo", "load"):
            continue
        u0, u1 = fnum(rows[a].get(cg, [None])[0]), fnum(rows[b][cg][0])
        if u0 is not None and u1 is not None:
            cores[cg] = (u1 - u0) / dt
            series[f"cores {cg}"].append(cores[cg])
    if "host" in cores:
        others = cores["host"] - cores.get("machine.slice/machine-emci.slice", 0.0)
        series["cores OTHERS (host - emci)"].append(others)
        series["cores OTHERS excl pci"].append(others - cores.get("machine.slice/machine-pci.slice", 0.0))
for t in ts:
    r = rows[t]
    for cg, v in r.items():
        if cg == "meminfo":
            tot, avail, swap = (fnum(x) for x in v[:3])
            emci = fnum(r.get("machine.slice/machine-emci.slice", [None, None])[1]) or 0.0
            series["GiB MemAvailable"].append(avail / 2**20)
            series["GiB swap used"].append(swap / 2**20)
            series["GiB OTHERS used (total-avail-emci)"].append((tot - avail) / 2**20 - emci / 2**30)
        elif cg == "load":
            series["load1"].append(fnum(v[0].split()[0]))
        else:
            mem = fnum(v[1])
            if mem is not None:
                series[f"GiB mem {cg}"].append(mem / 2**30)
            for name, idx in (("cpu some60", 2), ("mem some60", 3), ("io some60", 4), ("cpu full60", 5), ("mem full60", 6)):
                x = fnum(v[idx])
                if x is not None:
                    series[f"psi {name} {cg}"].append(x)

print(f"samples {len(ts)} over {(ts[-1]-ts[0])/60:.0f} min, ncpu {ncpu}")
print(f"{'series':55} {'p50':>7} {'p90':>7} {'p99':>7} {'max':>7}")
for k in sorted(series):
    xs = series[k]
    vals = [pct(xs, p) for p in (50, 90, 99, 100)]
    print(f"{k:55} " + " ".join(f"{v:7.2f}" if v is not None else "     NA" for v in vals))
