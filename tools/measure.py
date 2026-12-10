#!/usr/bin/env python3
"""CPU % and memory of Hush and the WebKit helpers it started. usage: tools/measure.py [seconds]"""
import subprocess, sys, time, re

def sh(*a): return subprocess.run(a, capture_output=True, text=True).stdout

def procs():
    rows = {}
    for line in sh("ps", "-axo", "pid=,etime=,time=,comm=").splitlines():
        pid, et, t, comm = line.split(None, 3)
        rows[int(pid)] = (secs(et), secs(t), comm.rsplit("/", 1)[-1])
    return rows

def secs(s):
    days = 0
    if "-" in s: d, s = s.split("-"); days = int(d)
    parts = [float(x) for x in s.split(":")]
    while len(parts) < 3: parts.insert(0, 0)
    return days * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]

def mine(rows):
    hush = [p for p, r in rows.items() if r[2] == "Hush"]
    if not hush: sys.exit("Hush is not running")
    age = rows[hush[0]][0]
    kids = [p for p, r in rows.items() if re.match(r"com\.apple\.WebKit\.(WebContent|Networking|GPU)", r[2]) and r[0] <= age + 1]
    return hush + kids

secs_window = float(sys.argv[1]) if len(sys.argv) > 1 else 30
a = procs(); pids = mine(a)
time.sleep(secs_window)
b = procs()
total_cpu = total_mem = 0
for p in pids:
    if p not in b: continue
    cpu = (b[p][1] - a[p][1]) * 100 / secs_window
    fp = sh("footprint", "-p", str(p))
    m = re.search(r"Footprint:\s+([\d.]+)\s+(KB|MB|GB)", fp)
    mb = float(m.group(1)) * {"KB": 1/1024, "MB": 1, "GB": 1024}[m.group(2)] if m else 0
    total_cpu += cpu; total_mem += mb
    print(f"{b[p][2]:<34} cpu {cpu:5.2f}%  mem {mb:7.1f} MB")
print(f"{'total':<34} cpu {total_cpu:5.2f}%  mem {total_mem:7.1f} MB")
