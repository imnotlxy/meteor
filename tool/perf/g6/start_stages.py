#!/usr/bin/env python3
"""Where start time goes: strace markers per launch, then CPU per library with perf. env.sh sourced."""
import json,os,re,signal,subprocess,sys,time
sys.argv,args=['g6.py'],sys.argv[1:]
sys.path.insert(0,os.path.dirname(os.path.abspath(__file__)))
import g6
from pathlib import Path
T=g6.T; O=T/'out-ev'
def restore(s):
    subprocess.run([os.environ['repo_next']+'/tool/perf/hs-data.sh','restore',os.environ['PERF_PORT'],os.environ['PERF_HS_DATA'],str(T/f'{s}/linux/hs-snapshot')],stdout=subprocess.DEVNULL,check=True); time.sleep(3)
    X=T/f'{s}/linux/xdg-data/cc.lxy.meteor'; subprocess.run(f'rm -rf {X}/meteor; cp -a {X}/meteor-perf-snapshot {X}/meteor',shell=True,check=True)
def traced(s,xdg,cold,wrap,tag):
    if cold: g6.evict([T/f'bundle/{s}',xdg])
    env=dict(os.environ,XDG_DATA_HOME=str(xdg),GDK_BACKEND='wayland')
    t0=time.time(); p=subprocess.Popen(wrap+[str(T/f'bundle/{s}/meteor')],env=env,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
    label=None
    while time.time()-t0<60:
        try:
            if g6.has_label('Perf room'): label=time.time(); break
        except Exception: pass
        time.sleep(0.01)
    time.sleep(1.5)
    kids=subprocess.run(['pgrep','-P',str(p.pid)],capture_output=True,text=True).stdout.split()
    for k in kids: os.kill(int(k),signal.SIGTERM)
    p.wait(20)
    return t0,label
marks=[('flutter_lib',r'libflutter_linux_gtk\.so'),('libapp',r'libapp\.so'),('libhub',r'libhub\.so'),('first_store',r'accounts/.*\.sqlite3"'),('last_store',None),('first_connect',None)]
def parse(f,t0,label):
    r={}; last=None
    for l in open(f):
        m=re.match(r'\d+ (\d+\.\d+) (\w+)\((.*)',l)
        if not m: continue
        t=(float(m[1])-t0)*1000
        if m[2]=='openat' and '= -1' not in l:
            for k,rx in marks:
                if rx and k not in r and re.search(rx,m[3]): r[k]=round(t,1)
            if re.search(r'accounts/.*\.sqlite3"',m[3]): last=t
        if m[2]=='connect' and 'first_connect' not in r and (f"htons({os.environ['PERF_PORT']})" in l): r['first_connect']=round(t,1)
    r['last_store']=round(last,1) if last else None
    r['label']=round((label-t0)*1000,1) if label else None
    return r
out=open(O/'seg.jsonl','a',buffering=1)
for i in (1,2,3):
    for s in (('main','next') if i%2 else ('next','main')):
        restore(s); xdg=T/f'{s}/linux/xdg-data'
        g6.start(s,xdg,False)
        for cold in (True,False):
            f=O/f'seg-{s}.txt'
            t0,label=traced(s,xdg,cold,['strace','-f','--seccomp-bpf','-ttt','-e','trace=execve,openat,connect','-o',str(f)],'s')
            out.write(json.dumps({'side':s,'kind':'cold' if cold else 'warm','round':i,'load':open('/proc/loadavg').read().split()[0],**parse(f,t0,label)})+'\n')
        d=O/f'perf-{s}-{i}.data'
        traced(s,xdg,True,['perf','record','-q','-F','1999','-o',str(d),'--'],'p')
print('seg done')
