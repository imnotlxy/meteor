import os
import json,glob,re,collections
O=os.environ['G6_RESULTS']+'/out-ev/'
for f in sorted(glob.glob(O+'*-jump-*/metrics.json')):
    n=f.split('/')[-2]; m=json.load(open(f)); mk=json.load(open(O+n+'.mark'))['at']
    c=collections.Counter(); ms=0
    for l in open(O+n+'.req'):
        x=json.loads(l)
        if x['at']>=mk:
            k=x['p'].split('/')[-1][:14]; c[k]+=1
            if k=='messages': ms+=x['ms']
    st=m['steps']; last=st[-1] if st else None
    print(n,'to',m['scrollTo'],'lastStep',last,'nsteps',len(st),'msgsReq',c['messages'],'netMs',round(ms),'t@400',next((a for a,b in st if b>=400),None),'t@600',next((a for a,b in st if b>=600),None))
