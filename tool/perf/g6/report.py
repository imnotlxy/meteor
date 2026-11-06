import json,statistics as st,collections,glob,os
O=os.environ['G6_RESULTS']+'/out-g6'
rows=[json.loads(l) for l in open(O+'/results.jsonl') if l.startswith('{')]
med=lambda v: round(st.median(v),1) if v else None
for k in ('cold','warm'):
    for s in ('main','next'):
        v=[r['ms'] for r in rows if r['kind']==k and r['side']==s and r['ms']]
        l=[float(r['load']) for r in rows if r['kind']==k and r['side']==s]
        print(k,s,'n',len(v),'median',med(v),'min',round(min(v)),'max',round(max(v)),'load',med(l))
for s in ('main','next'):
    v=[r for r in rows if r['kind']=='idle' and r['side']==s]
    print('idle',s,'n',len(v),'wakes/s',[round(r['wakesPerSec'],1) for r in v],'cpu ticks/120s',[r['cpuTicks'] for r in v],'rss MB',[round(r['memEnd']['rssKb']/1024) for r in v],'pss',[round(r['memEnd']['pssKb']/1024) for r in v],'anon',[round(r['memEnd']['anonKb']/1024) for r in v],'threads',v[0]['memEnd']['threads'],'load',[r['load'] for r in v])
    c=collections.Counter()
    for r in v:
        for k,x in r['perComm'].items(): c[k]+= (x[0]+x[1])/r['seconds']/len(v)
    print('   ',[(k,round(x,1)) for k,x in c.most_common(6)])
for s in ('main','next'):
    a=[];b=[]
    for f in sorted(glob.glob(f'{O}/{s}-send-[0-9]*/metrics.json')):
        m=json.load(open(f)); a.append(st.median(m['shownMicros'])/1000); b.append(st.median(m['acknowledgedMicros'])/1000)
    print('send',s,'shown ms',[round(x,1) for x in a],'ack ms',[round(x,1) for x in b])
