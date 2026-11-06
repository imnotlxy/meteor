#!/usr/bin/env python3
"""G6 start time and idle sampling for profile bundles. env.sh must be sourced."""
import json, os, signal, subprocess, sys, time, glob, statistics
from pathlib import Path
import gi
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi
T = Path(os.environ["G6_WORK"])

def evict(paths):
    subprocess.run(["sync"])
    n = 0
    for root in paths:
        for d, _, fs in os.walk(root):
            for f in fs:
                p = os.path.join(d, f)
                try:
                    fd = os.open(p, os.O_RDONLY)
                except OSError:
                    continue
                os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED); os.close(fd); n += 1
    return n

def launch(side, xdg):
    env = dict(os.environ, XDG_DATA_HOME=str(xdg), GDK_BACKEND="wayland")
    return subprocess.Popen([T / f"bundle/{side}/meteor"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)

def stop(p):
    p.terminate()
    try: p.wait(15)
    except subprocess.TimeoutExpired:
        p.kill(); p.wait()

def walk(o):
    yield o
    for i in range(o.get_child_count()):
        c = o.get_child_at_index(i)
        if c is not None: yield from walk(c)

def has_label(text):
    d = Atspi.get_desktop(0)
    for i in range(d.get_child_count()):
        a = d.get_child_at_index(i)
        if a and "meteor" in (a.get_name() or "").lower():
            for o in walk(a):
                if text in (o.get_name() or ""): return True
    return False

def start(side, xdg, cold):
    if cold: evict([T / f"bundle/{side}", xdg])
    t0 = time.monotonic(); p = launch(side, xdg)
    while time.monotonic() - t0 < 60:
        try:
            if has_label("Perf room"):
                ms = (time.monotonic() - t0) * 1000; break
        except Exception: pass
        time.sleep(0.01)
    else: ms = None
    time.sleep(2); stop(p); return ms

def threads(pid):
    out = {}
    for t in glob.glob(f"/proc/{pid}/task/*"):
        try:
            st = open(t + "/status").read(); sch = open(t + "/stat").read()
        except OSError: continue
        comm = open(t + "/comm").read().strip()
        f = {l.split(":")[0]: l.split(":")[1].strip() for l in st.splitlines() if ":" in l}
        rest = sch.rsplit(")", 1)[1].split()
        out[(os.path.basename(t), comm)] = (int(f["voluntary_ctxt_switches"]), int(f["nonvoluntary_ctxt_switches"]), int(rest[11]) + int(rest[12]))
    return out

def memory(pid):
    st = open(f"/proc/{pid}/status").read()
    m = {l.split(":")[0]: l.split(":")[1].strip() for l in st.splitlines() if ":" in l}
    r = open(f"/proc/{pid}/smaps_rollup").read()
    roll = {l.split(":")[0]: int(l.split()[1]) for l in r.splitlines()[1:] if l.split()[1].isdigit()}
    return {"rssKb": int(m["VmRSS"].split()[0]), "hwmKb": int(m["VmHWM"].split()[0]), "pssKb": roll["Pss"], "anonKb": roll["Anonymous"], "threads": int(m["Threads"])}

def idle(side, xdg, settle, window):
    p = launch(side, xdg); time.sleep(settle)
    m0 = memory(p.pid); a = threads(p.pid); t0 = time.monotonic(); time.sleep(window); b = threads(p.pid); dt = time.monotonic() - t0; m1 = memory(p.pid); stop(p)
    per = {}
    for k, v in b.items():
        o = a.get(k, (0, 0, 0)); c = per.setdefault(k[1], [0, 0, 0])
        for i in range(3): c[i] += v[i] - o[i]
    return {"seconds": dt, "wakesPerSec": sum(c[0] + c[1] for c in per.values()) / dt, "cpuTicks": sum(c[2] for c in per.values()),
            "perComm": {k: v for k, v in sorted(per.items(), key=lambda kv: -kv[1][0]-kv[1][1]) if v[0] + v[1]}, "memStart": m0, "memEnd": m1}

if __name__ == "__main__":
    cmd, side, xdg = sys.argv[1:4]
    load = open("/proc/loadavg").read().split()[0]
    if cmd in ("cold", "warm"):
        print(json.dumps({"kind": cmd, "side": side, "ms": start(side, Path(xdg), cmd == "cold"), "load": load}))
    else:
        print(json.dumps({"kind": cmd, "side": side, "load": load, **idle(side, Path(xdg), int(sys.argv[4]), int(sys.argv[5]))}))
