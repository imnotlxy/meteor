import json,os,re,subprocess,sys,time,collections,glob
T=os.environ['G6_WORK']; O=T+'/out-ev'
HSD=os.environ['repo_next']+'/tool/perf/hs-data.sh'
def smaps(pid):
    g=collections.Counter(); name=None
    for l in open(f'/proc/{pid}/smaps'):
        m=re.match(r'[0-9a-f]+-[0-9a-f]+ \S+ \S+ \S+ \S+\s*(.*)',l)
        if m: n=m[1]; name=('anon' if not n or n.startswith('[anon') else 'heap' if n=='[heap]' else 'stack' if 'stack' in n else n.rsplit('/',1)[-1])
        elif l.startswith('Rss:'): g[name]+=int(l.split()[1])
    return g
out=open(O+'/acct-ev.jsonl','a',buffering=1)
for s,kind in (('main','acct'),('next','acct'),('main','one'),('next','one')):
    if kind=='acct':
        subprocess.run([HSD,'restore',os.environ['PERF_PORT'],os.environ['PERF_HS_DATA'],f'{T}/{s}/acct-hs'],stdout=subprocess.DEVNULL,check=True)
        x=f'{T}/{s}/acct-xdg'; subprocess.run(f'rm -rf {x}/cc.lxy.meteor; cp -a {x}.snap {x}/cc.lxy.meteor',shell=True,check=True)
    else:
        subprocess.run([HSD,'restore',os.environ['PERF_PORT'],os.environ['PERF_HS_DATA'],f'{T}/{s}/linux/hs-snapshot'],stdout=subprocess.DEVNULL,check=True)
        x=f'{T}/{s}/linux/xdg-data'; subprocess.run(f'rm -rf {x}/cc.lxy.meteor/meteor; cp -a {x}/cc.lxy.meteor/meteor-perf-snapshot {x}/cc.lxy.meteor/meteor',shell=True,check=True)
    time.sleep(3)
    f=f'{O}/ae-{s}-{kind}.sy'
    env=dict(os.environ,XDG_DATA_HOME=x,GDK_BACKEND='wayland')
    p=subprocess.Popen(['strace','-f','--seccomp-bpf','-ttt','-y','-e','trace=fsync,fdatasync','-o',f,f'{T}/bundle/{s}/meteor'],env=env,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
    time.sleep(40); pid=int(subprocess.run(['pgrep','-P',str(p.pid)],capture_output=True,text=True).stdout.split()[0])
    t0=time.time(); time.sleep(15); t1=time.time()
    g=smaps(pid); comm=collections.Counter(open(t+'/comm').read().strip() for t in glob.glob(f'/proc/{pid}/task/*'))
    os.kill(pid,15); p.wait(20)
    c=collections.Counter()
    for l in open(f):
        m=re.match(r'\d+ (\d+\.\d+) f\w+\(\d+<([^>]*)>',l)
        if m and t0<=float(m[1])<t1:
            c[re.sub(r'.*accounts/([0-9a-f]{4})[0-9a-f]*/(?:data|native)/',r'\1:',m[2]).replace('matrix-sdk-','').replace('.sqlite3-wal','')]+=1
    tot=sum(g.values())
    out.write(json.dumps({'side':s,'kind':kind,'rssKb':tot,'groups':dict(g.most_common(6)),'threads':dict(comm.most_common(6)),'fsyncPerSec':{k:round(v/(t1-t0),1) for k,v in c.most_common(8)}})+'\n')
