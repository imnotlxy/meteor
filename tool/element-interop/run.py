#!/usr/bin/env python3
"""Interoperability with Element Web: run.py [scenario...], all of them without
arguments. Exits 0 when every check passed. See README.md."""
import re
import sys
import traceback

from interop import *

run = uuid.uuid4().hex[:4]


def users(*names):
    made = [f"{name}{run}" for name in names]
    for user in made:
        register(user)
    return made


def messaging():
    a,b=users("ma","mb")
    m=Me(b,b); e=El(a,a)
    for who,room in (("Meteor creates room",None),("Element creates room",None)):
        if who.startswith("Meteor"):
            room=m.create_room([e.uid]); e.join(room)
        else:
            room=e.ev("""async u=>{const r=await el.c.createRoom({preset:'private_chat',invite:[u],initial_state:[{type:'m.room.encryption',state_key:'',content:{algorithm:'m.megolm.v1.aes-sha2'}}]});return r.room_id}""",m.uid); m.join(room)
        wait(lambda: e.ev("r=>el.c.getRoom(r)?.getMyMembership()==='join' && el.c.isRoomEncrypted(r)",room),"encrypted at element")
        wait(lambda: any(x["userId"]==m.uid and x["membership"]=="joined" for x in m.cmd("room_members",{"roomId":room})["members"]),"member")
        for i in range(3):
            t=f"{who} m->e {i}"; m.send(room,t)
            got=wait(lambda: [x for x in e.clear_bodies(room) if x["body"]==t and x["enc"] and not x["failed"]],"at element")
            t2=f"{who} e->m {i}"; e.send(room,t2)
            it=wait(lambda: m.readable(room,t2),"at meteor")
            assert it["content"]["kind"] != "unableToDecrypt"
        record(f"Encrypted both ways, 3 each: {who}",True)
    e.page(f"await p.goto('{ELEMENT}/#/room/{room}'); await p.waitForTimeout(2500);")
    t=e.text(); record("  Element's room view shows the messages",f"{who} m->e 2" in t)
    m.c.shutdown()


def wait_trust(e,m):
    return wait(lambda: element_trusts_user(e,m.uid),"trust at element",30)

def sas_other_user_meteor_asks():
    a,b=users("sa","sb"); m=Me(b,b); e=El(a,a)
    r=m.cmd("create_direct_chat",{"userId":e.uid}); room=r if isinstance(r,str) else r["roomId"]
    m.cmd("timeline_open",{"roomId":room}); e.join(room)
    wait(lambda: any(x["userId"]==e.uid and x["membership"]=="joined" for x in m.cmd("room_members",{"roomId":room})["members"]),"member")
    e_listen_verifier(e)
    fid=m.cmd("start_user_verification",{"userId":e.uid})
    wait(lambda: e.ev("()=>el.reqs.length>0"),"request at element")
    e.ev("async()=>{el.req=el.reqs.at(-1); await el.req.accept();}")
    same,x,y=finish_sas(e,m,{"userId":e.uid,"flowId":fid},"meteor")
    record("SAS other user, Meteor initiates: emoji identical",same,str(x))
    uv=m.cmd("user_verification_status",{"userId":e.uid})
    record("  Meteor trusts Element user",uv["status"]=="verified",str(uv["status"]))
    record("  Element trusts Meteor user",wait_trust(e,m))
    m.c.shutdown()

def sas_other_user_element_asks():
    a,b=users("ta","tb"); m=Me(b,b); e=El(a,a)
    r=m.cmd("create_direct_chat",{"userId":e.uid}); room=r if isinstance(r,str) else r["roomId"]
    m.cmd("timeline_open",{"roomId":room}); e.join(room)
    wait(lambda: e.ev("r=>el.c.getRoom(r)?.getMyMembership()==='join'",room),"joined")
    e.ev("""async([u,r])=>{ await el.cr.getUserDeviceInfo([u],true); el.req=await el.cr.requestVerificationDM(u,r); }""",[m.uid,room])
    f=wait(lambda: flow_of(m),"request at meteor")
    args={"userId":e.uid,"flowId":f["flowId"]}
    m.cmd("accept_sas_verification",args)
    wait(lambda: e.ev("()=>el.req.phase>=3"),"ready at element")
    e.ev("""async()=>{ const v=await el.req.startVerification('m.sas.v1'); el.v=v; v.on('show_sas',s=>el.sas=s); v.verify().then(()=>el.vdone=true,x=>el.verr=String(x)); }""")
    same,x,y=finish_sas(e,m,args,"element")
    record("SAS other user, Element initiates: emoji identical",same,str(x))
    record("  Element trusts Meteor user",wait_trust(e,m))
    uv=m.cmd("user_verification_status",{"userId":e.uid}); record("  Meteor trusts Element user",uv["status"]=="verified",str(uv["status"]))
    m.c.shutdown()

def sas_own_device_meteor_asks():
    (u,)=users("ua"); e=El(u,u); m=Me(u+"m",u)
    st=m.status(); dev=next(d for d in st["devices"] if d["isCurrentDevice"])["deviceId"]
    e_listen_verifier(e)
    fid=m.cmd("start_sas_verification",{"deviceId":e.device})
    wait(lambda: e.ev("()=>el.reqs.length>0"),"request at element")
    e.ev("async()=>{el.req=el.reqs.at(-1); await el.req.accept();}")
    same,x,y=finish_sas(e,m,{"userId":m.uid,"flowId":fid},"meteor")
    record("SAS own device, Meteor initiates: emoji identical",same,str(x))
    wait(lambda: m.status()["ownDeviceStatus"]=="verified","own verified")
    record("  Meteor device verified",True)
    t=wait(lambda: (lambda s: s if s and s["crossSigned"] else None)(element_trusts_device(e,m.uid,dev)),"cross signed at element")
    record("  Element sees the Meteor device cross-signed",bool(t),str(t))
    m.c.shutdown()

def sas_own_device_element_asks():
    (u,)=users("va"); e=El(u,u); m=Me(u+"m",u)
    dev=next(d for d in m.status()["devices"] if d["isCurrentDevice"])["deviceId"]
    e.ev("""async(d)=>{ el.req=await el.cr.requestDeviceVerification(el.c.getUserId(),d); }""",dev)
    f=wait(lambda: flow_of(m),"request at meteor")
    args={"userId":m.uid,"flowId":f["flowId"]}
    m.cmd("accept_sas_verification",args)
    wait(lambda: e.ev("()=>el.req.phase>=3"),"ready at element")
    e.ev("""async()=>{ const v=await el.req.startVerification('m.sas.v1'); el.v=v; v.on('show_sas',s=>el.sas=s); v.verify().then(()=>el.vdone=true,x=>el.verr=String(x)); }""")
    same,x,y=finish_sas(e,m,args,"element")
    record("SAS own device, Element initiates: emoji identical",same,str(x))
    wait(lambda: m.status()["ownDeviceStatus"]=="verified","own verified")
    record("  Meteor device verified",True)
    t=wait(lambda: (lambda s: s if s and s["crossSigned"] else None)(element_trusts_device(e,m.uid,dev)),"cross signed at element")
    record("  Element sees the Meteor device cross-signed",bool(t),str(t))
    m.c.shutdown()


def qr_other_user_meteor_asks():
    a,b=users("qa","qb"); m=Me(b,b); e=El(a,a)
    r=m.cmd("create_direct_chat",{"userId":e.uid}); room=r if isinstance(r,str) else r["roomId"]
    m.cmd("timeline_open",{"roomId":room}); e.join(room)
    wait(lambda: any(x["userId"]==e.uid and x["membership"]=="joined" for x in m.cmd("room_members",{"roomId":room})["members"]),"member")
    e_can_scan(e)
    fid=m.cmd("start_user_verification",{"userId":e.uid})
    wait(lambda: e.ev("()=>el.reqs.length>0"),"request at element")
    e.ev("async()=>{el.req=el.reqs.at(-1); await el.req.accept();}")
    mode=e_scans(e,m)
    record("QR other user, Meteor asks: Element reads the code",mode=="other user",mode)
    finish_qr(e,m,{"userId":e.uid,"flowId":fid})
    uv=m.cmd("user_verification_status",{"userId":e.uid})
    record("  Meteor trusts Element user",uv["status"]=="verified",str(uv["status"]))
    record("  Element trusts Meteor user",wait_trust(e,m))
    m.c.shutdown()

def qr_other_user_element_asks():
    a,b=users("ra","rb"); m=Me(b,b); e=El(a,a)
    r=m.cmd("create_direct_chat",{"userId":e.uid}); room=r if isinstance(r,str) else r["roomId"]
    m.cmd("timeline_open",{"roomId":room}); e.join(room)
    wait(lambda: e.ev("r=>el.c.getRoom(r)?.getMyMembership()==='join'",room),"joined")
    e_can_scan(e)
    e.ev("""async([u,r])=>{ await el.cr.getUserDeviceInfo([u],true); el.req=await el.cr.requestVerificationDM(u,r); }""",[m.uid,room])
    f=wait(lambda: flow_of(m),"request at meteor")
    args={"userId":e.uid,"flowId":f["flowId"]}
    m.cmd("accept_sas_verification",args)
    mode=e_scans(e,m)
    record("QR other user, Element asks: Element reads the code",mode=="other user",mode)
    finish_qr(e,m,args)
    record("  Element trusts Meteor user",wait_trust(e,m))
    uv=m.cmd("user_verification_status",{"userId":e.uid}); record("  Meteor trusts Element user",uv["status"]=="verified",str(uv["status"]))
    m.c.shutdown()

def qr_new_meteor_device_element_scans():
    """Element holds the keys: Meteor's code says it does not trust the master key yet."""
    (u,)=users("wa"); e=El(u,u); m=Me(u+"m",u)
    dev=next(d for d in m.status()["devices"] if d["isCurrentDevice"])["deviceId"]
    e_can_scan(e)
    fid=m.cmd("start_sas_verification",{"deviceId":e.device})
    wait(lambda: e.ev("()=>el.reqs.length>0"),"request at element")
    e.ev("async()=>{el.req=el.reqs.at(-1); await el.req.accept();}")
    mode=e_scans(e,m)
    record("QR own device, new Meteor device asks: Element reads the code",mode=="own device, master key not trusted",mode)
    finish_qr(e,m,{"userId":m.uid,"flowId":fid})
    wait(lambda: m.status()["ownDeviceStatus"]=="verified","own verified")
    record("  Meteor device verified",True)
    t=wait(lambda: (lambda s: s if s and s["crossSigned"] else None)(element_trusts_device(e,m.uid,dev)),"cross signed at element")
    record("  Element sees the Meteor device cross-signed",bool(t),str(t))
    m.c.shutdown()

def qr_new_meteor_device_element_asks():
    (u,)=users("xa"); e=El(u,u); m=Me(u+"m",u)
    dev=next(d for d in m.status()["devices"] if d["isCurrentDevice"])["deviceId"]
    e_can_scan(e)
    e.ev("""async(d)=>{ el.req=await el.cr.requestDeviceVerification(el.c.getUserId(),d); }""",dev)
    f=wait(lambda: flow_of(m),"request at meteor")
    args={"userId":m.uid,"flowId":f["flowId"]}
    m.cmd("accept_sas_verification",args)
    mode=e_scans(e,m)
    record("QR own device, Element asks the new Meteor device: Element reads the code",mode=="own device, master key not trusted",mode)
    finish_qr(e,m,args)
    wait(lambda: m.status()["ownDeviceStatus"]=="verified","own verified")
    record("  Meteor device verified",True)
    t=wait(lambda: (lambda s: s if s and s["crossSigned"] else None)(element_trusts_device(e,m.uid,dev)),"cross signed at element")
    record("  Element sees the Meteor device cross-signed",bool(t),str(t))
    m.c.shutdown()

def qr_meteor_holds_the_keys():
    """Meteor set up the identity, so its code vouches for the master key and
    Meteor signs Element's device."""
    (u,)=users("ya"); m=Me(u+"m",u)
    wait(lambda: m.status()["ownDeviceStatus"]=="verified","identity at meteor")
    e=El(u,u)
    wait(lambda: any(d["deviceId"]==e.device for d in m.status()["devices"]),"element device at meteor")
    e_can_scan(e)
    fid=m.cmd("start_sas_verification",{"deviceId":e.device})
    wait(lambda: e.ev("()=>el.reqs.length>0"),"request at element")
    # Element accepts a request of its own user by itself while it asks to
    # confirm the new session.
    e.ev("async()=>{el.req=el.reqs.at(-1); if (el.req.phase<3) await el.req.accept();}")
    mode=e_scans(e,m)
    record("QR own device, Meteor holds the keys: Element reads the code",mode=="own device, master key trusted",mode)
    finish_qr(e,m,{"userId":m.uid,"flowId":fid})
    t=wait(lambda: (lambda s: s if s and s["crossSigned"] else None)(element_trusts_device(e,m.uid,e.device)),"element cross signed")
    record("  Element's device is cross-signed",bool(t),str(t))
    seen=wait(lambda: next((d for d in m.status()["devices"] if d["deviceId"]==e.device and d["isVerified"]),None),"element verified at meteor",30)
    record("  Meteor sees Element's device verified",bool(seen))
    m.c.shutdown()

def qr_scan_denied():
    a,b=users("za","zb"); m=Me(b,b); e=El(a,a)
    r=m.cmd("create_direct_chat",{"userId":e.uid}); room=r if isinstance(r,str) else r["roomId"]
    m.cmd("timeline_open",{"roomId":room}); e.join(room)
    wait(lambda: any(x["userId"]==e.uid and x["membership"]=="joined" for x in m.cmd("room_members",{"roomId":room})["members"]),"member")
    e_can_scan(e)
    fid=m.cmd("start_user_verification",{"userId":e.uid})
    wait(lambda: e.ev("()=>el.reqs.length>0"),"request at element")
    e.ev("async()=>{el.req=el.reqs.at(-1); await el.req.accept();}")
    e_scans(e,m)
    wait(lambda: flow_of(m,"qrScanned"),"scan at meteor")
    m.cmd("deny_qr_verification",{"userId":e.uid,"flowId":fid})
    f=wait(lambda: next((f for f in m.status()["flows"] if f.get("cancellation")),None),"cancelled at meteor")
    record("QR scan denied: Meteor says why",f["cancellation"]["code"]=="scanNotConfirmed",f["cancellation"]["code"])
    wait(lambda: e.ev("()=>el.req.phase===5"),"cancelled at element")
    record("  Element's request is cancelled",True,e.ev("()=>el.req.cancellationCode"))
    uv=m.cmd("user_verification_status",{"userId":e.uid})
    record("  Meteor does not trust Element user",uv["status"]!="verified",str(uv["status"]))
    m.c.shutdown()

def backup_count(user):
    d=json.dumps({"type":"m.login.password","identifier":{"type":"m.id.user","user":user},"password":user+"-pass","initial_device_display_name":"probe"}).encode()
    t=json.load(urllib.request.urlopen(urllib.request.Request(HS+"/_matrix/client/v3/login",d,{"Content-Type":"application/json"})))["access_token"]
    r=json.load(urllib.request.urlopen(urllib.request.Request(HS+"/_matrix/client/v3/room_keys/version",headers={"Authorization":"Bearer "+t})))
    return r

def backup_by_meteor_restored_by_element():
    h,p=users("ha","hp"); m=Me(h,h); e=El(p,p)
    room=m.create_room([e.uid]); e.join(room)
    wait(lambda: e.ev("r=>el.c.getRoom(r)?.getMyMembership()==='join' && el.c.isRoomEncrypted(r)",room),"joined")
    key=m.cmd("enable_backup")
    st=m.status(); record("Backup created by Meteor: recovery and backup on",st["recoveryState"]=="enabled" and st["keyBackupState"]=="active",f'{st["recoveryState"]} {st["keyBackupState"]}')
    e.send(room,"before restore from peer")
    wait(lambda: m.readable(room,"before restore from peer"),"read at meteor")
    m.send(room,"before restore from me")
    c=wait(lambda: (lambda r: r if r["count"]>=2 else None)(backup_count(h)),"backup upload")
    record("  keys reached the server backup",True,f'count {c["count"]} algorithm {c["algorithm"]}')
    m.c.shutdown()
    n=El(h+"new",h)
    n.page("""await p.getByRole('button',{name:'Use recovery key'}).click({timeout:60000});
await p.waitForTimeout(1000);""")
    n.page(f"""const f = p.locator('textarea, input[type=password], input[type=text]').first(); await f.fill({json.dumps(key)});
await p.waitForTimeout(500); await p.getByRole('button',{{name:/Continue|Verify/}}).first().click(); await p.waitForTimeout(3000);""")
    wait(lambda: n.ev("async()=>!!(await el.cr.getActiveSessionBackupVersion())"),"backup on at element",40)
    record("Element restores with Meteor's recovery key: backup active",True)
    d=n.ev("async()=>{const s=await el.cr.getDeviceVerificationStatus(el.c.getUserId(),el.c.getDeviceId());return {x:s.crossSigningVerified,ready:await el.cr.isCrossSigningReady()}}")
    record("  Element device cross-signed through Meteor's secret storage",d["x"] and d["ready"],str(d))
    n.page(f"""await p.goto('{ELEMENT}/#/room/{room}');""")
    def clear():
        got=n.clear_bodies(room); return got if {"before restore from peer","before restore from me"}<= {g["body"] for g in got} else None
    got=wait(clear,"old messages decrypted at element",60)
    record("  old messages decrypt at the new Element session",True,str(got)[:200])

def backup_by_element_restored_by_meteor():
    x,y=users("ka","kp"); e=El(x,x); m=Me(y,y)
    e.page("""await p.getByRole('button',{name:'Create recovery key'}).first().click({timeout:30000}); await p.waitForTimeout(1500);
await p.locator('.mx_Dialog').getByRole('button',{name:'Create recovery key'}).click(); await p.waitForTimeout(1500);""")
    dialog=e.page("return await p.locator('.mx_Dialog').innerText();")
    key=re.search(r"(?:[A-Za-z0-9]{4} ){11}[A-Za-z0-9]{4}",dialog).group(0)
    e.page("""await p.locator('.mx_Dialog').getByRole('button',{name:'Continue'}).click(); await p.waitForTimeout(1000);""")
    e.page(f"""await p.locator('.mx_Dialog input, .mx_Dialog textarea').first().fill({json.dumps(key)}); await p.waitForTimeout(500);""")
    e.page("""await p.locator('.mx_Dialog button[type=submit], .mx_Dialog button:has-text("Finish"), .mx_Dialog button:has-text("Continue")').first().click(); await p.waitForTimeout(3000);""")
    wait(lambda: e.ev("async()=>!!(await el.cr.getActiveSessionBackupVersion())"),"element backup on",30)
    record("Backup created by Element: backup active",True)
    room=m.create_room([e.uid]); e.join(room)
    wait(lambda: e.ev("r=>el.c.getRoom(r)?.getMyMembership()==='join' && el.c.isRoomEncrypted(r)",room),"joined")
    e.send(room,"before meteor restore from me")
    m.send(room,"before meteor restore from peer")
    wait(lambda: [b for b in e.clear_bodies(room) if b["body"]=="before meteor restore from peer" and not b["failed"]],"read at element")
    c=wait(lambda: (lambda r: r if r["count"]>=2 else None)(backup_count(x)),"backup upload",60)
    record("  keys reached the server backup",True,f'count {c["count"]} algorithm {c["algorithm"]}')
    n=Me(x+"new",x)
    n.cmd("recover_with_key",{"recoveryKey":key})
    st=wait(lambda: (lambda s: s if s["ownDeviceStatus"]=="verified" else None)(n.status()),"own verified after recovery")
    record("Meteor recovers with Element's recovery key: device verified",True,f'{st["recoveryState"]} {st["keyBackupState"]}')
    dev=next(d for d in st["devices"] if d["isCurrentDevice"])["deviceId"]
    t=wait(lambda: (lambda v: v if v and v["crossSigned"] else None)(element_trusts_device(e,e.uid,dev)),"cross signed at element")
    record("  Element sees the new Meteor device cross-signed",True,str(t))
    n.cmd("timeline_open",{"roomId":room})
    def clear():
        return all((i:=n.readable(room,b)) and i["content"]["kind"] != "unableToDecrypt" for b in ("before meteor restore from me","before meteor restore from peer"))
    def paged():
        n.cmd("timeline_load_previous",{"roomId":room,"limit":20}); return clear()
    wait(paged,"old messages at meteor",60)
    record("  old messages decrypt at the new Meteor device",True)
    m.c.shutdown(); n.c.shutdown()


SCENARIOS = [
    messaging,
    sas_other_user_meteor_asks,
    sas_other_user_element_asks,
    sas_own_device_meteor_asks,
    sas_own_device_element_asks,
    qr_other_user_meteor_asks,
    qr_other_user_element_asks,
    qr_new_meteor_device_element_scans,
    qr_new_meteor_device_element_asks,
    qr_meteor_holds_the_keys,
    qr_scan_denied,
    backup_by_meteor_restored_by_element,
    backup_by_element_restored_by_meteor,
]


def main():
    wanted = sys.argv[1:]
    for scenario in SCENARIOS:
        if wanted and scenario.__name__ not in wanted:
            continue
        print("---", scenario.__name__, flush=True)
        try:
            scenario()
        except Exception as error:
            record(scenario.__name__, False, repr(error)[:300])
            traceback.print_exc(limit=2)
    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"{passed} of {len(RESULTS)}")
    return 0 if RESULTS and passed == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
