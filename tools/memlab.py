#!/usr/bin/env python3
"""Memory lab: runs build/Hush.app through HUSH_MEMTEST's tour and measures every process at each phase.

usage: tools/memlab.py label "HUSH_LAB flags" "steps" [--vmmap]
  tools/memlab.py base "" "tour,hide,relief,park,wait60,show,unpark"
  tools/memlab.py nojit nojit "tour,hide,park"
Steps are listed in Sources/main.swift (HUSH_MEMTEST).

Quit the installed Hush first (Discord keeps the login token out of storage while a copy runs).
Footprint is what Activity Monitor's Memory column shows. Results are appended to tools/memlab.tsv.
"""
import os, re, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "build/Hush.app/Contents/MacOS/Hush")
args = [a for a in sys.argv[1:] if not a.startswith("--")]
label = args[0] if args else "base"
lab = args[1] if len(args) > 1 else ""
steps = args[2] if len(args) > 2 else "tour,hide,relief,park,show,unpark"
want_vmmap = "--vmmap" in sys.argv

def footprint(pid):
    out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    m = re.search(r"Footprint:\s+([\d.]+)\s+(KB|MB|GB)", out)
    return float(m.group(1)) * {"KB": 1 / 1024, "MB": 1, "GB": 1024}[m.group(2)] if m else 0.0

def secs(s):
    days = 0
    if "-" in s:
        d, s = s.split("-"); days = int(d)
    p = [float(x) for x in s.split(":")]
    while len(p) < 3: p.insert(0, 0)
    return days * 86400 + p[0] * 3600 + p[1] * 60 + p[2]

RESPONSIBLE = os.path.join(ROOT, "build/responsible")
if not os.path.exists(RESPONSIBLE):
    subprocess.run(["clang", "-O2", os.path.join(ROOT, "tools/responsible.c"), "-o", RESPONSIBLE], check=True)

def family(app_pid):
    """Hush plus the WebKit helper processes macOS holds Hush responsible for (not other apps' WebKit processes)."""
    rows = subprocess.run(["ps", "-axo", "pid=,comm="], capture_output=True, text=True).stdout.splitlines()
    webkit = {}
    for r in rows:
        pid, comm = r.split(None, 1)
        comm = comm.rsplit("/", 1)[-1]
        if re.match(r"com\.apple\.WebKit\.", comm): webkit[int(pid)] = comm
    out = [(app_pid, "Hush")]
    if webkit:
        resp = subprocess.run([RESPONSIBLE, *map(str, webkit)], capture_output=True, text=True).stdout.split()
        for pid, owner in zip(resp[::2], resp[1::2]):
            if int(owner) == app_pid: out.append((int(pid), webkit[int(pid)]))
    return out

env = dict(os.environ, HUSH_MEMTEST=steps, HUSH_LAB=lab)
proc = subprocess.Popen([APP, "-devPageDir", os.environ.get("HUSH_DEVPAGE", "")], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
results = []
print(f"== {label} (HUSH_LAB={lab or '-'})")
for line in proc.stdout:
    if line.startswith(("tour:", "WEB PROCESS", "shown:", "load:", "unknown", "switch ms:", "where:", "trim:", "hibernated:", "watcher:", "notify:", "rule", "first DM:", "watcher log:", "procs t=", "dbl:", "scroll:", "shot:", "voice:", "hibernating:", "history:", "park:", "scrollup:", "hover:", "login:", "wake:", "cover:")): print("  ", line.strip())
    m = re.match(r"MEM-PHASE (\S+) (\d+)", line)
    if not m: continue
    name, page_pid = m.group(1), int(m.group(2))
    fam = family(proc.pid)
    if page_pid and page_pid not in [p for p, _ in fam]:
        info = subprocess.run(["ps", "-o", "pid=,etime=,comm=", "-p", str(page_pid)], capture_output=True, text=True).stdout.strip()
        print(f"   page pid {page_pid} not in family; ps says: {info or 'gone'}")
        if info: fam.append((page_pid, "page"))
    parts = {}
    for pid, comm in fam:
        short = "app" if pid == proc.pid else comm.replace("com.apple.WebKit.", "")
        if pid == page_pid: short = "page"
        parts[short] = parts.get(short, 0) + footprint(pid)
    total = sum(parts.values())
    cpu = 0.0
    for pid, comm in fam:
        t = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        if t: cpu += secs(t)
    parts_cpu = cpu
    results.append((name, parts.get("page", 0), total))
    detail = "  ".join(f"{k} {v:.0f}" for k, v in sorted(parts.items()))
    print(f"  {name:<17} page {parts.get('page', 0):6.0f} MB   total {total:6.0f} MB   cpu {parts_cpu:6.1f} s   ({detail})")
    if want_vmmap and name == "tour":
        out = subprocess.run(["vmmap", "-summary", str(page_pid)], capture_output=True, text=True).stdout
        path = os.path.join("/tmp" if not os.environ.get("TMPDIR") else os.environ["TMPDIR"], f"hush-vmmap-{label}.txt")
        open(path, "w").write(out)
        print("   vmmap:", path)
proc.wait()
with open(os.path.join(ROOT, "tools/memlab.tsv"), "a") as f:
    for name, page, total in results:
        f.write(f"{time.strftime('%Y-%m-%d %H:%M')}\t{label}\t{lab}\t{name}\t{page:.0f}\t{total:.0f}\n")
