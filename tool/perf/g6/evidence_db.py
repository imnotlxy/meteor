import sqlite3,glob,sys,json,os
T=os.environ['G6_WORK']
s,label=sys.argv[1:3]
b=f'{T}/{s}/linux/xdg-proxy/cc.lxy.meteor/meteor/accounts/*/'
room=json.load(open(f'{T}/{s}/perf.json'))['PERF_ROOM_TEXT']
out={'db':label,'side':s}
try:
    if s=='main':
        f=glob.glob(b+'data/matrix-sdk-event-cache.sqlite3')[0]
        c=sqlite3.connect(f'file:{f}?mode=ro',uri=True)
        out['stored']=c.execute('select count(*) from events').fetchone()[0]
        out['inChunks']=c.execute('select count(*) from event_chunks').fetchone()[0]
        out['gaps']=c.execute('select count(*) from gap_chunks').fetchone()[0]
    else:
        f=glob.glob(b+'native/meteor.sqlite3')[0]
        c=sqlite3.connect(f'file:{f}?mode=ro',uri=True)
        t=[r[0] for r in c.execute("select name from sqlite_master where type='table'")]
        out['tables']={n:c.execute(f'select count(*) from "{n}"').fetchone()[0] for n in t if any(k in n for k in('event','gap','chunk'))}
    out['bytes']=os.path.getsize(f)
except Exception as e: out['error']=str(e)
print(json.dumps(out))
