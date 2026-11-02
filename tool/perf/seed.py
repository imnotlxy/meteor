#!/usr/bin/env python3
"""Seeds the rooms that tool/perf/timeline_perf_test.dart measures.

Usage: seed.py HOMESERVER_URL WORK_DIR [--registration-token TOKEN] [--mem-rooms]

Writes WORK_DIR/perf.json (homeserver, accounts and room ids for
`flutter drive --dart-define-from-file`) and generates the media it uploads
into WORK_DIR/assets with ffmpeg. Every account's password is its name plus
"-pass"; accounts that already exist (like mt-hs's tpl1..tpl3) are logged in,
the others are registered with the registration token.

Each room is generated from random.Random(42), so a fresh server always gets
the same rooms (event ids and timestamps differ):
  "Perf room"   mixed 1200, text 1000, media 400, mixed 1200 (oldest first)
  "Perf text"   text 600
  "Perf media"  media 300
"mixed" = short text 34%, long text 8%, markdown/code 8%, replies 12%, emoji
only 3%, images 10%, videos 3%, files 3%, voice 3%, plus follow-up events:
edits (~6% of messages), redactions (~3%) and reactions (~18% of messages get
1-3, ~1.5% get a "storm" of 12-30 keys from up to 9 users). Nine senders with
distinct names and avatars send in runs, so grouping varies.

--mem-rooms also creates "Mem room 01".."Mem room 24" for tool/perf/mem_test.dart, from random.Random(7): 80
messages each between tpl1 and tpl2 (8% images), each room with its own avatar. They are newer than the perf
rooms, so they push those down the room list; the timeline numbers are only comparable between runs on the
same kind of data.
"""
import argparse
import json
import os
import random
import subprocess
import sys
import time
import urllib.error
import urllib.request

ROOMS = [
    ("Perf room", "PERF_ROOM_MIXED", [("mixed", 1200), ("text", 1000), ("media", 400), ("mixed", 1200)]),
    ("Perf text", "PERF_ROOM_TEXT", [("text", 600)]),
    ("Perf media", "PERF_ROOM_MEDIA", [("media", 300)]),
]
USERS = ["tpl1", "tpl2", "tpl3"] + [f"perf{i}" for i in range(1, 7)]
NAMES = ["Template One", "Template Two", "Template Three", "Ada Lovelace", "Linus 林", "Grace Hopper",
         "A very long display name that will be truncated", "张三", "Bob 🚀"]
MEASURING_USER = USERS[0]
REMOTE_SENDER = USERS[1]

IMAGE_SIZES = ["320x240", "240x320", "640x480", "480x640", "1024x768", "768x1024", "1920x1080", "1080x1920",
               "2400x1600", "1200x1200", "800x200", "200x800", "4000x3000"]
VIDEO_SIZES = ["640x360", "1280x720", "360x640"]
VOICE_SECONDS = [3, 12, 45]

LOREM = ("Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore "
         "magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo "
         "consequat. Duis aute irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla pariatur. "
         "Excepteur sint occaecat cupidatat non proident, sunt in culpa qui officia deserunt mollit anim id est laborum. "
         "中文混排的句子也要有，用来测试不同字体的排版和换行。")
SHORT = ["ok", "sounds good 👍", "lol", "on my way", "Did you see the latest build?", "yes!", "hmm, not sure about that",
         "Let me check and get back to you", "🎉🎉🎉", "好的", "明天再说", "Thanks!", "brb", "Can you send the file again?",
         "It works on my machine", "ship it", "Meeting moved to 3pm", "nice"]
EMOJI_ONLY = ["😂", "👍👍", "🔥", "🥳🎉", "❤️", "🙈🙉🙊"]
REACTIONS = ["👍", "❤️", "😂", "🎉", "🔥", "👀", "🙏", "😮", "😢", "💯", "✅", "🚀", "🤔", "👏", "😍", "🥲", "🤯", "🙌",
             "💀", "⭐", "🍕", "☕", "🐛", "🦀", "🎯", "📌", "🌈", "⚡", "🧪", "🫡"]
CODE = '''fn main() {
    let items: Vec<u32> = (0..100).filter(|n| n % 3 == 0).collect();
    for (i, item) in items.iter().enumerate() {
        println!("{i}: {item}");
    }
}'''


def generate_assets(directory):
    """Images of every size and three sources each, so decode costs vary like real photos."""
    os.makedirs(directory, exist_ok=True)

    def ffmpeg(*args):
        subprocess.run(["ffmpeg", "-loglevel", "error", "-y", *args], check=True, cwd=directory)

    index = 0
    for size in IMAGE_SIZES:
        for source in (f"mandelbrot=size={size}", f"testsrc2=size={size}", f"cellauto=rule=110:size={size}"):
            index += 1
            ffmpeg("-f", "lavfi", "-i", source, "-frames:v", "1", "-q:v", "4", f"img_{index}_{size}.jpg")
    for size in VIDEO_SIZES:
        ffmpeg("-f", "lavfi", "-i", f"testsrc2=size={size}:rate=30", "-t", "3", "-pix_fmt", "yuv420p",
               "-c:v", "libx264", f"vid_{size}.mp4")
        ffmpeg("-i", f"vid_{size}.mp4", "-frames:v", "1", "-q:v", "4", f"vthumb_{size}.jpg")
    for seconds in VOICE_SECONDS:
        ffmpeg("-f", "lavfi", "-i", f"sine=frequency={200 + seconds * 10}:duration={seconds}", "-c:a", "libopus",
               f"voice_{seconds}.ogg")
    for i in range(1, len(USERS) + 1):
        color = f"{i * 27 % 256:02x}{i * 71 % 256:02x}{i * 113 % 256:02x}"
        ffmpeg("-f", "lavfi", "-i", f"color=c=0x{color}:size=256x256", "-frames:v", "1", f"avatar_{i}.png")
    with open(os.path.join(directory, "file.bin"), "wb") as f:
        f.write(random.Random(0).randbytes(300000))


class Homeserver:
    def __init__(self, url):
        self.url = url.rstrip("/")
        self.txn = int(time.time() * 1000)

    def request(self, method, path, token=None, body=None, raw=None, ctype="application/json"):
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        while True:
            r = urllib.request.Request(self.url + path, data=data, method=method)
            r.add_header("Content-Type", ctype)
            if token:
                r.add_header("Authorization", f"Bearer {token}")
            try:
                with urllib.request.urlopen(r) as resp:
                    return json.load(resp)
            except urllib.error.HTTPError as e:
                if e.code != 429:
                    raise RuntimeError(f"{method} {path}: {e.code} {e.read()[:300]}") from e
                time.sleep(json.load(e).get("retry_after_ms", 500) / 1000)

    def login(self, user):
        return self.request("POST", "/_matrix/client/v3/login", body={
            "type": "m.login.password", "identifier": {"type": "m.id.user", "user": user},
            "password": f"{user}-pass"})["access_token"]

    def login_or_register(self, user, registration_token):
        try:
            return self.login(user)
        except RuntimeError:
            pass
        r = urllib.request.Request(self.url + "/_matrix/client/v3/register", data=b"{}", method="POST")
        r.add_header("Content-Type", "application/json")
        try:
            urllib.request.urlopen(r)
            raise RuntimeError("expected a user-interactive auth challenge")
        except urllib.error.HTTPError as e:
            session = json.load(e)["session"]
        return self.request("POST", "/_matrix/client/v3/register", body={
            "username": user, "password": f"{user}-pass",
            "auth": {"type": "m.login.registration_token", "token": registration_token, "session": session}})["access_token"]

    def upload(self, token, path, ctype):
        with open(path, "rb") as f:
            data = f.read()
        uri = self.request("POST", f"/_matrix/media/v3/upload?filename={os.path.basename(path)}", token,
                           raw=data, ctype=ctype)["content_uri"]
        return uri, len(data)

    def next_txn(self):
        self.txn += 1
        return f"p{self.txn}"

    def send(self, token, room, content, etype="m.room.message"):
        return self.request("PUT", f"/_matrix/client/v3/rooms/{room}/send/{etype}/{self.next_txn()}", token,
                            content)["event_id"]

    def redact(self, token, room, event_id):
        self.request("PUT", f"/_matrix/client/v3/rooms/{room}/redact/{event_id}/{self.next_txn()}", token, {})


def long_text(rng):
    n = rng.randint(2, 6)
    return "\n\n".join(LOREM[: rng.randint(200, len(LOREM))] for _ in range(n))


def markdown(i):
    kind = i % 4
    if kind == 0:
        body = f"Here is the snippet:\n```rust\n{CODE}\n```\nand it prints the multiples of three."
        html = (f"<p>Here is the snippet:</p><pre><code class=\"language-rust\">{CODE.replace('<', '&lt;')}</code></pre>"
                "<p>and it prints the multiples of three.</p>")
    elif kind == 1:
        body = "**Release notes**\n- faster timeline\n- `inline code` fixes\n- [link](https://example.org)\n> quoted text here"
        html = ("<p><strong>Release notes</strong></p><ul><li>faster timeline</li><li><code>inline code</code> fixes</li>"
                "<li><a href=\"https://example.org\">link</a></li></ul><blockquote><p>quoted text here</p></blockquote>")
    elif kind == 2:
        body = "1. first\n2. *second* item\n3. third with ~~strike~~"
        html = "<ol><li>first</li><li><em>second</em> item</li><li>third with <del>strike</del></li></ol>"
    else:
        body = "# Heading\nSome **bold** and _italic_ text with `code` and a table-free paragraph."
        html = ("<h1>Heading</h1><p>Some <strong>bold</strong> and <em>italic</em> text with <code>code</code> and a "
                "table-free paragraph.</p>")
    return {"msgtype": "m.text", "body": body, "format": "org.matrix.custom.html", "formatted_body": html}


def seed_room(hs, tokens, assets, name, segments):
    rng = random.Random(42)
    room = hs.request("POST", "/_matrix/client/v3/createRoom", tokens[0], {
        "name": name, "preset": "private_chat", "topic": "Timeline profiling data",
        "invite": [f"@{u}:localhost" for u in USERS[1:]]})["room_id"]
    for token in tokens[1:]:
        hs.request("POST", f"/_matrix/client/v3/join/{room}", token, {})

    images = sorted(f for f in os.listdir(assets) if f.startswith("img_"))
    videos = sorted(f for f in os.listdir(assets) if f.startswith("vid_"))
    voices = sorted(f for f in os.listdir(assets) if f.startswith("voice_"))
    sent = []  # (event id, sender index, editable)
    counts = {}
    sender = 0

    def count(kind):
        counts[kind] = counts.get(kind, 0) + 1

    def image(token):
        file = rng.choice(images)
        w, h = map(int, file.rsplit("_", 1)[1][:-4].split("x"))
        uri, size = hs.upload(token, os.path.join(assets, file), "image/jpeg")
        return {"msgtype": "m.image", "body": file, "url": uri,
                "info": {"mimetype": "image/jpeg", "w": w, "h": h, "size": size}}

    def video(token):
        file = rng.choice(videos)
        w, h = map(int, file[4:-4].split("x"))
        uri, size = hs.upload(token, os.path.join(assets, file), "video/mp4")
        thumb_uri, thumb_size = hs.upload(token, os.path.join(assets, f"vthumb_{w}x{h}.jpg"), "image/jpeg")
        return {"msgtype": "m.video", "body": file, "url": uri, "info": {
            "mimetype": "video/mp4", "w": w, "h": h, "size": size, "duration": 3000, "thumbnail_url": thumb_uri,
            "thumbnail_info": {"mimetype": "image/jpeg", "w": w, "h": h, "size": thumb_size}}}

    def voice(token):
        file = rng.choice(voices)
        millis = int(file[6:-4]) * 1000
        uri, size = hs.upload(token, os.path.join(assets, file), "audio/ogg")
        return {"msgtype": "m.audio", "body": "Voice message", "url": uri,
                "info": {"mimetype": "audio/ogg", "size": size, "duration": millis},
                "org.matrix.msc1767.audio": {"duration": millis, "waveform": [rng.randint(0, 1024) for _ in range(40)]},
                "org.matrix.msc3245.voice": {}}

    def attachment(token, i):
        uri, size = hs.upload(token, os.path.join(assets, "file.bin"), "application/pdf")
        return {"msgtype": "m.file", "body": f"report-{i}.pdf", "url": uri,
                "info": {"mimetype": "application/pdf", "size": size}}

    def react(event_id, keys, max_users):
        for key in keys:
            for who in rng.sample(range(len(tokens)), rng.randint(1, max_users)):
                hs.send(tokens[who], room, {"m.relates_to": {"rel_type": "m.annotation", "event_id": event_id,
                                                             "key": key}}, "m.reaction")
                count("reaction")

    def follow_ups():
        if not sent:
            return
        r = rng.random()
        if r < 0.06:
            candidates = [s for s in sent[-80:] if s[2]]
            if candidates:
                event_id, who, _ = rng.choice(candidates)
                new = rng.choice(SHORT) + " (edited)"
                hs.send(tokens[who], room, {"msgtype": "m.text", "body": "* " + new,
                                            "m.new_content": {"msgtype": "m.text", "body": new},
                                            "m.relates_to": {"rel_type": "m.replace", "event_id": event_id}})
                count("edit")
        elif r < 0.09:
            event_id, who, _ = sent.pop(rng.randrange(max(0, len(sent) - 60), len(sent)))
            hs.redact(tokens[who], room, event_id)
            count("redaction")
        if rng.random() < 0.18:
            react(rng.choice(sent[-30:])[0], rng.sample(REACTIONS, rng.randint(1, 3)), 3)
        if rng.random() < 0.015:
            react(rng.choice(sent[-30:])[0], rng.sample(REACTIONS, rng.randint(12, 30)), 9)
            count("reaction storm")

    def message(segment, i):
        nonlocal sender
        if rng.random() < 0.4:
            sender = rng.randrange(len(tokens))
        token = tokens[sender]
        r = rng.random()
        editable = False
        if segment == "text":
            if r < 0.55:
                content, kind, editable = {"msgtype": "m.text", "body": rng.choice(SHORT)}, "short", True
            elif r < 0.75:
                content, kind = {"msgtype": "m.text", "body": long_text(rng)}, "long"
            elif r < 0.92:
                content, kind = markdown(i), "markdown"
            else:
                content, kind = {"msgtype": "m.text", "body": rng.choice(EMOJI_ONLY)}, "emoji"
        elif segment == "media":
            if r < 0.80:
                content, kind = image(token), "image"
            elif r < 0.92:
                content, kind = video(token), "video"
            elif r < 0.96:
                content, kind = attachment(token, i), "file"
            else:
                content, kind = voice(token), "voice"
        else:
            if r < 0.34:
                content, kind, editable = {"msgtype": "m.text", "body": rng.choice(SHORT)}, "short", True
            elif r < 0.42:
                content, kind = {"msgtype": "m.text", "body": long_text(rng)}, "long"
            elif r < 0.50:
                content, kind = markdown(i), "markdown"
            elif r < 0.62 and sent:
                target = rng.choice(sent[-50:])[0]
                content = {"msgtype": "m.text", "body": rng.choice(SHORT),
                           "m.relates_to": {"m.in_reply_to": {"event_id": target}}}
                kind, editable = "reply", True
            elif r < 0.65:
                content, kind = {"msgtype": "m.text", "body": rng.choice(EMOJI_ONLY)}, "emoji"
            elif r < 0.75:
                content, kind = image(token), "image"
            elif r < 0.78:
                content, kind = video(token), "video"
            elif r < 0.81:
                content, kind = attachment(token, i), "file"
            elif r < 0.84:
                content, kind = voice(token), "voice"
            else:
                content, kind, editable = {"msgtype": "m.text", "body": f"{rng.choice(SHORT)} #{i}"}, "short", True
        sent.append((hs.send(token, room, content), sender, editable))
        count(kind)
        if segment != "media":
            follow_ups()

    started = time.time()
    for segment, n in segments:
        for i in range(n):
            message(segment, i)
        print(f"{name}: {segment} {n} done after {time.time() - started:.0f}s", flush=True)
    print(f"{name}: {json.dumps(counts, ensure_ascii=False)}", flush=True)
    return room


def seed_mem_rooms(hs, tokens, assets):
    rng = random.Random(7)
    avatars = [hs.upload(tokens[0], os.path.join(assets, f"avatar_{i}.png"), "image/png")[0]
               for i in range(1, len(USERS) + 1)]
    images = []
    for file in sorted(f for f in os.listdir(assets) if f.startswith("img_"))[:6]:
        w, h = map(int, file.rsplit("_", 1)[1][:-4].split("x"))
        uri, size = hs.upload(tokens[1], os.path.join(assets, file), "image/jpeg")
        images.append({"msgtype": "m.image", "body": file, "url": uri,
                       "info": {"mimetype": "image/jpeg", "w": w, "h": h, "size": size}})
    for i in range(1, 25):
        room = hs.request("POST", "/_matrix/client/v3/createRoom", tokens[0], {
            "name": f"Mem room {i:02d}", "preset": "private_chat", "invite": [f"@{REMOTE_SENDER}:localhost"],
            "initial_state": [{"type": "m.room.avatar", "state_key": "",
                               "content": {"url": avatars[i % len(avatars)]}}]})["room_id"]
        hs.request("POST", f"/_matrix/client/v3/join/{room}", tokens[1], {})
        for m in range(80):
            token = tokens[0] if rng.random() < 0.4 else tokens[1]
            if rng.random() < 0.08:
                content = rng.choice(images)
            else:
                content = {"msgtype": "m.text", "body": f"room {i} message {m} " + "lorem ipsum " * rng.randint(1, 12)}
            hs.send(token, room, content)
    print("Mem room 01..24 done", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("homeserver", help="e.g. http://localhost:8100")
    parser.add_argument("work_dir", help="receives perf.json and assets/")
    parser.add_argument("--registration-token", default="meteor-dev",
                        help="for accounts that do not exist yet (default: mt-hs's token)")
    parser.add_argument("--mem-rooms", action="store_true",
                        help="also create the 24 small rooms the memory scenarios cycle through")
    args = parser.parse_args()

    assets = os.path.join(args.work_dir, "assets")
    if not os.path.exists(os.path.join(assets, "file.bin")):
        generate_assets(assets)
    hs = Homeserver(args.homeserver)
    tokens = [hs.login_or_register(u, args.registration_token) for u in USERS]
    for i, (user, token) in enumerate(zip(USERS, tokens)):
        user_id = f"@{user}:localhost"
        hs.request("PUT", f"/_matrix/client/v3/profile/{user_id}/displayname", token, {"displayname": NAMES[i]})
        uri, _ = hs.upload(token, os.path.join(assets, f"avatar_{i + 1}.png"), "image/png")
        hs.request("PUT", f"/_matrix/client/v3/profile/{user_id}/avatar_url", token, {"avatar_url": uri})

    config = {
        "PERF_HOMESERVER": hs.url,
        "PERF_USER": MEASURING_USER,
        "PERF_PASSWORD": f"{MEASURING_USER}-pass",
        "PERF_SENDER": REMOTE_SENDER,
        "PERF_SENDER_PASSWORD": f"{REMOTE_SENDER}-pass",
    }
    for name, key, segments in ROOMS:
        config[key] = seed_room(hs, tokens, assets, name, segments)
    if args.mem_rooms:
        seed_mem_rooms(hs, tokens, assets)
    with open(os.path.join(args.work_dir, "perf.json"), "w") as f:
        json.dump(config, f, indent=2)
        f.write("\n")
    print(f"wrote {os.path.join(args.work_dir, 'perf.json')}")


if __name__ == "__main__":
    sys.exit(main())
