import os
import json,glob,collections,statistics as st
O=os.environ['G6_RESULTS']+'/out-ev/'
for s in ('main','next'):
    print('==',s)
    agg=collections.defaultdict(list); cnt=collections.defaultdict(list)
    for f in sorted(glob.glob(O+f'{s}-bfs-[0-9].st')):
        i=f[-4]; tot=collections.Counter(); n=collections.Counter(); ats=[]
        for l in open(f):
            at,name,us=l.split(); tot[name]+=int(us)/1000; n[name]+=1; ats.append(int(at)/1e6)
        r=[json.loads(l) for l in open(f[:-3]+'.req')]
        msg=[x for x in r if x['p'].endswith('/messages')]; keys=[x for x in r if '/room_keys/' in x['p']]
        tot['net_messages']=sum(x['ms'] for x in msg); n['net_messages']=len(msg); tot['net_room_keys']=sum(x['ms'] for x in keys); n['net_room_keys']=len(keys)
        print(i,'span',round((ats[-1]-ats[0])*1000) if ats else None,{k:(round(v),n[k]) for k,v in sorted(tot.items(),key=lambda kv:-kv[1])},'msgBytes',sum(x['bytes'] for x in msg))
print('--- by phase, split at the first room_keys/keys request')
for s in ('main','next'):
    for f in sorted(glob.glob(O+f'{s}-bfs-[0-9].st')):
        r=[json.loads(l) for l in open(f[:-3]+'.req')]
        k=[x['at'] for x in r if '/room_keys/keys' in x['p']]
        cut=min(k) if k else None
        ph={'pre':collections.Counter(),'post':collections.Counter()}; last=0; first=None
        for l in open(f):
            at,name,us=l.split(); at=int(at)/1e6; first=first or at; last=max(last,at)
            ph['pre' if at<cut else 'post'][name]+=int(us)/1000
        m=json.load(open(f[:-3]+'/metrics.json'))
        print(s,f[-4],'first stage->keys',round((cut-first)*1000),'keys->last stage',round((last-cut)*1000),'searchable after recover',round(m['seconds']*1000),'post',{a:round(b) for a,b in ph['post'].most_common(5)},'pre',{a:round(b) for a,b in ph['pre'].most_common(4)})
