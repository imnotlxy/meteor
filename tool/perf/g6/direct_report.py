import os
import json,glob,statistics as st,collections
O=os.environ['G6_RESULTS']+'/out-ev/'
for f in sorted(glob.glob(O+'*-direct-*/metrics.json')):
    n=f.split('/')[-2]; m=json.load(open(f)); c=m.get('calls',[])
    d=[a for a,b in c]
    mk=json.load(open(O+n+'.mark'))['at']
    r=[json.loads(l) for l in open(O+n+'.req')]; r=[x for x in r if x['at']>=mk and x['p'].endswith('messages')]
    print(n,'calls',len(d),'total',sum(d),'median',st.median(d) if d else None,'max',max(d or [0]),'msgs',m.get('scrollFrom'),'->',c[-1][1] if c else None,'req',len(r),'netMs',round(sum(x['ms'] for x in r)))
