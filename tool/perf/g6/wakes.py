#!/usr/bin/env python3
"""Wakes per 10 s from launch, per thread name, to tell a burst from steady idle."""
import os, sys, json, time
sys.argv, args = sys.argv[:1], sys.argv[1:]
import importlib.util
spec = importlib.util.spec_from_file_location("g6", os.path.join(os.path.dirname(os.path.abspath(__file__)), "g6.py")); g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
from pathlib import Path
side, xdg, total = args[0], Path(args[1]), int(args[2])
p = g.launch(side, xdg); out = []; prev = {}
t0 = time.monotonic()
while time.monotonic() - t0 < total:
    time.sleep(10); cur = g.threads(p.pid); s = {}
    for k, v in cur.items():
        o = prev.get(k, (0, 0, 0)); d = v[0] + v[1] - o[0] - o[1]
        if d: s[k[1]] = s.get(k[1], 0) + d
    prev = cur; out.append(round(sum(s.values()) / 10, 1))
    if len(out) in (3, 12, int(total/10)): print(side, 't', len(out) * 10, s, flush=True)
m = g.memory(p.pid); g.stop(p); print(side, out, m)
