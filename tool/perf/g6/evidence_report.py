import json,glob,collections,statistics as st,os,re
O=os.environ['G6_RESULTS']+'/out-ev/'
def m(side,label):
    r=[]
    for f in sorted(glob.glob(O+f'{side}-{label}-[0-9]/metrics.json')):
        d=json.load(open(f)); d['_i']=f.split('/')[-2].rsplit('-',1)[1]; r.append(d)
    return r
def reqs(side,label,i,after=None):
    f=O+f'{side}-{label}-{i}.req'; c=collections.Counter(); ms=0;b=0
    for l in open(f):
        x=json.loads(l)
        if after and x['at']<after: continue
        k=re.sub(r'.*/rooms/[^/]+/','rooms/*/',x['p']).split('/')[-1][:24]
        c[k]+=1
        if k=='messages': ms+=x['ms']; b+=x['bytes']
    return c,round(ms),b
for side in ('main','next'):
    print('==',side)
    for label in ('open','fresh'):
        for d in m(side,label):
            c,ms,b=reqs(side,label,d['_i'])
            print(label,d['_i'],'firstMsg',d['firstMessageMs'],'firstBubble',d['firstBubbleMs'],'full20',d['screenFullMs'],'series',d['series'][:5],'msgsReq',c['messages'])
    for label in ('scroll-a','scroll-b'):
        for d in m(side,label):
            mk=json.load(open(O+f"{side}-{label}-{d['_i']}.mark"))['at']
            c,ms,b=reqs(side,label,d['_i'],mk)
            print(label,d['_i'],'open full',d['screenFullMs'],'scrollMs',d['scrollMs'],d['scrollFrom'],'->',d['scrollTo'],'msgsReq',c['messages'],'netMs',ms,'bytes',b,'other',sum(c.values())-c['messages'])
for l in open(O+'ev.jsonl'):
    x=json.loads(l)
    if 'db' in x and 'scroll' in x['db']: print({k:v for k,v in x.items() if k!='bytes'})
