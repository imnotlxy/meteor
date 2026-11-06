#!/usr/bin/env python3
"""Counting TCP proxy for HTTP/1.1: hsproxy.py LISTEN UPSTREAM LOG. One JSON line per request: when, what, how long, how many bytes."""
import asyncio,json,re,sys,time
listen,up,logp=int(sys.argv[1]),int(sys.argv[2]),sys.argv[3]
log=open(logp,'a',buffering=1)
def done(cur):
    if cur: log.write(json.dumps({'at':cur['at'],'m':cur['m'],'p':cur['p'],'ms':round((cur['end']-cur['t'])*1000,2),'first':round(((cur['first'] or cur['t'])-cur['t'])*1000,2),'bytes':cur['n'],'status':cur['s']})+'\n')
async def conn(cr,cw):
    ur,uw=await asyncio.open_connection('127.0.0.1',up)
    st={'cur':None}
    async def c2u():
        buf=b''; skip=0
        while True:
            d=await cr.read(65536)
            if not d: break
            uw.write(d); await uw.drain()
            buf+=d
            while True:
                if skip:
                    k=min(skip,len(buf)); buf=buf[k:]; skip-=k
                    if skip: break
                i=buf.find(b'\r\n\r\n')
                if i<0: break
                head=buf[:i].decode('latin1'); buf=buf[i+4:]
                m=re.match(r'(\S+) (\S+)',head)
                cl=re.search(r'(?i)content-length: *(\d+)',head)
                skip=int(cl.group(1)) if cl else 0
                done(st['cur']); now=time.time()
                st['cur']={'at':now,'t':now,'m':m[1],'p':m[2].split('?')[0],'first':None,'end':now,'n':0,'s':0}
        uw.close()
    async def u2c():
        while True:
            d=await ur.read(65536)
            if not d: break
            c=st['cur']
            if c:
                now=time.time(); c['end']=now; c['n']+=len(d)
                if c['first'] is None:
                    c['first']=now; c['s']=int(d[9:12]) if d[:5]==b'HTTP/' and d[9:12].isdigit() else 0
            cw.write(d); await cw.drain()
        cw.close()
    try: await asyncio.gather(c2u(),u2c())
    except (ConnectionError,asyncio.CancelledError): pass
    done(st['cur'])
async def main():
    s=await asyncio.start_server(conn,'127.0.0.1',listen)
    async with s: await s.serve_forever()
asyncio.run(main())
