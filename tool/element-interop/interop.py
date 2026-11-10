"""Drives Element Web through browser.js and a headless Meteor client against
the throwaway Synapse of up.sh."""
import json, os, socket, subprocess, sys, time, shutil, uuid, urllib.request
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "stack-diff"))
from harness.headless import Client, Launch
WORK = Path(os.environ["WORK"])
BIN = Path(os.environ["METEOR_HEADLESS"])
HS = f"http://127.0.0.1:{os.environ['SYNAPSE_PORT']}"
ELEMENT = f"http://127.0.0.1:{os.environ['ELEMENT_PORT']}"
SERVER = os.environ["SERVER_NAME"]
READ_QR = os.environ["READ_QR"]
RESULTS = []

def record(name, ok, detail=""):
    RESULTS.append((name, ok, detail)); print(f"{'PASS' if ok else 'FAIL'} {name} {detail}", flush=True)

def js(body):
    s = socket.socket(socket.AF_UNIX); s.connect(os.environ["BROWSER_SOCKET"]); s.sendall(body.encode()); s.shutdown(socket.SHUT_WR)
    b = b""
    while (d := s.recv(1 << 16)):
        b += d
    r = json.loads(b)
    if "error" in r: raise RuntimeError(r["error"])
    return r["ok"]

def wait(f, what, limit=60):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        v = f()
        if v: return v
        time.sleep(0.2)
    raise TimeoutError(what)

def register(user):
    d = json.dumps({"username": user, "password": user + "-pass", "auth": {"type": "m.login.dummy"}, "inhibit_login": True}).encode()
    urllib.request.urlopen(urllib.request.Request(HS + "/_matrix/client/v3/register", d, {"Content-Type": "application/json"})).read()
    return f"@{user}:{SERVER}"

class El:
    """One Element session: its own browser context."""
    def __init__(self, tag, user):
        self.tag, self.user, self.uid = tag, user, f"@{user}:{SERVER}"
        js(f"""const p = await s.open({json.dumps(tag)});
await p.goto('{ELEMENT}/#/login');
await p.waitForSelector('#mx_LoginForm_username', {{timeout: 60000}});
await p.fill('#mx_LoginForm_username', {json.dumps(user)});
await p.fill('#mx_LoginForm_password', {json.dumps(user + '-pass')});
await p.click('input[type=submit], button[type=submit]');
await p.waitForFunction(() => window.mxMatrixClientPeg?.get?.()?.getCrypto?.() && window.mxMatrixClientPeg.get().isInitialSyncComplete?.(), null, {{timeout: 60000}});""")
        self.ev("""() => { const c = mxMatrixClientPeg.get(); window.el = {c, cr: c.getCrypto(), reqs: []};
c.on('crypto.verificationRequestReceived', r => window.el.reqs.push(r)); }""")
        self.device = self.ev("() => el.c.getDeviceId()")
    def ev(self, fn, arg=None):
        return js(f"return await s.pages[{json.dumps(self.tag)}].evaluate({fn}, {json.dumps(arg)});")
    def page(self, body):
        return js(f"const p = s.pages[{json.dumps(self.tag)}];\n{body}")
    def shot(self, name):
        self.page(f"await p.screenshot({{path: {json.dumps(str(WORK / name))}}});")
    def text(self):
        return self.page("return await p.evaluate(() => document.body.innerText);")
    def join(self, room):
        wait(lambda: self.ev("r => !!el.c.getRoom(r)", room), "invite at element")
        self.ev("r => el.c.joinRoom(r).then(() => null)", room)
    def send(self, room, body):
        return self.ev("([r, b]) => el.c.sendTextMessage(r, b).then(x => x.event_id)", [room, body])
    def clear_bodies(self, room):
        return self.ev("""async r => { const room = el.c.getRoom(r); if (!room) return [];
const evs = room.getLiveTimeline().getEvents(); await Promise.all(evs.map(e => el.c.decryptEventIfNeeded(e)));
return evs.filter(e => e.getType() === 'm.room.message').map(e => ({body: e.getContent().body, enc: e.isEncrypted(), failed: e.isDecryptionFailure()})); }""", room)

class Me:
    """One Meteor device of the branch."""
    def __init__(self, tag, user):
        self.dir = WORK / "data" / tag; shutil.rmtree(self.dir, ignore_errors=True); self.dir.mkdir(parents=True)
        self.c = Client(Launch(BIN, stall_limit=90), self.dir, WORK / "data" / f"{tag}.log")
        self.c.configure(); self.c.login(HS, user, user + "-pass", None)
        self.uid = f"@{user}:{SERVER}"
    def cmd(self, name, args=None): return self.c.command(name, args)
    def status(self): return self.cmd("verification_status")
    def device(self): return next(d for d in self.status()["devices"] if d.get("isCurrent") or d.get("isOwn") or d.get("current"))
    def create_room(self, invite, name="Interop"):
        r = self.cmd("create_room", {"name": name, "inviteUserIds": invite, "joinRule": "invite", "publishInDirectory": False, "isEncrypted": True})
        room = r if isinstance(r, str) else r["roomId"]; self.cmd("timeline_open", {"roomId": room}); return room
    def join(self, room):
        def rows():
            listed = self.cmd("room_list"); listed = listed["rooms"] if isinstance(listed, dict) else listed
            return next((e for e in listed if e["id"] == room), None)
        wait(rows, "invite at meteor"); self.cmd("accept_room_invite", {"roomId": room})
        wait(lambda: not rows()["isInvited"], "joined at meteor"); self.cmd("timeline_open", {"roomId": room})
    def send(self, room, body): return self.cmd("send_message", {"roomId": room, "body": body, "mentions": []})["eventId"]
    def items(self, room): return (self.c.snapshot(room) or {"items": []})["items"]
    def readable(self, room, body):
        return next((i for i in self.items(room) if body in json.dumps(i, ensure_ascii=False)), None)

def flow_of(m, state=None):
    return next((f for f in m.status()["flows"] if state in (None, f["state"])), None)

def e_listen_verifier(e):
    """Picks up the verifier of the current request when the other side starts."""
    e.ev("""() => { const pick = () => { const r = el.req; const v = r?.verifier;
if (v && !el.v) { el.v = v; v.on('show_sas', s => el.sas = s); v.verify().then(() => el.vdone = true, x => el.verr = String(x)); } };
window.el.t = setInterval(pick, 50); }""")

def finish_sas(e, m, flow_args, initiator):
    """Both emoji lists, then both sides confirm."""
    wait(lambda: e.ev("() => !!el.sas"), "emoji at element")
    wait(lambda: flow_of(m, "readyToCompare"), "emoji at meteor")
    element_emoji = e.ev("() => el.sas.sas.emoji.map(x => x[0])")
    meteor_emoji = [x.get("symbol") or x.get("emoji") for x in flow_of(m, "readyToCompare")["emojis"]]
    same = element_emoji == meteor_emoji
    e.ev("() => el.sas.confirm().then(() => null)")
    m.cmd("confirm_sas_verification", flow_args)
    wait(lambda: flow_of(m, "done"), "done at meteor")
    wait(lambda: e.ev("() => el.vdone === true || el.req.phase === 6"), "done at element")
    return same, element_emoji, meteor_emoji

def element_trusts_user(e, uid):
    return e.ev("async u => { const s = await el.cr.getUserVerificationStatus(u); return s.isCrossSigningVerified(); }", uid)

def element_trusts_device(e, uid, dev):
    return e.ev("async ([u, d]) => { const s = await el.cr.getDeviceVerificationStatus(u, d); return s && {crossSigned: s.crossSigningVerified, signedByOwner: s.signedByOwner, verified: s.isVerified()}; }", [uid, dev])

# The mode byte of a verification QR code.
QR_MODES = {0: "other user", 1: "own device, master key trusted", 2: "own device, master key not trusted"}
QUIET_ZONE, MODULE_PIXELS = 4, 4

def read_code(code):
    """What a camera reads off the code as Meteor paints it: dark modules on a
    light ground, in a quiet zone of four modules."""
    size, modules = code["size"], code["modules"]
    side = (size + 2 * QUIET_ZONE) * MODULE_PIXELS
    pixels = bytearray(b"\xff" * side * side)
    for index, module in enumerate(modules):
        if module != "1":
            continue
        row, column = divmod(index, size)
        for y in range(MODULE_PIXELS):
            start = ((row + QUIET_ZONE) * MODULE_PIXELS + y) * side + (column + QUIET_ZONE) * MODULE_PIXELS
            pixels[start:start + MODULE_PIXELS] = b"\x00" * MODULE_PIXELS
    path = WORK / f"qr-{uuid.uuid4().hex[:8]}.pgm"
    path.write_bytes(b"P5\n%d %d\n255\n" % (side, side) + bytes(pixels))
    return bytes.fromhex(subprocess.check_output([READ_QR, str(path)], text=True).strip())

def e_can_scan(e):
    """Has Element say it scans QR codes, as Element X does."""
    e.ev("() => el.cr.setSupportedVerificationMethods(['m.sas.v1', 'm.qr_code.scan.v1', 'm.reciprocate.v1'])")

def e_scans(e, m):
    """Element scans the code Meteor shows; returns the code's mode."""
    flow = wait(lambda: flow_of(m, "showingQrCode"), "QR code at meteor")
    wait(lambda: e.ev("() => el.req.phase >= 3"), "ready at element")
    data = read_code(flow["qrCode"])
    e.ev("""async b => { const v = await el.req.scanQRCode(new Uint8ClampedArray(b)); el.v = v;
v.verify().then(() => el.vdone = true, x => el.verr = String(x)); }""", list(data))
    return QR_MODES.get(data[7], f"unknown {data[7]}") if data[:6] == b"MATRIX" else "not a verification code"

def finish_qr(e, m, flow_args):
    """Meteor confirms that Element shows success, and both end done."""
    wait(lambda: flow_of(m, "qrScanned"), "scan at meteor")
    m.cmd("confirm_qr_verification", flow_args)
    wait(lambda: flow_of(m, "done"), "done at meteor")
    wait(lambda: e.ev("() => el.vdone === true || el.req.phase === 6"), "done at element")
