# stack-diff

Runs the same seeded workload against two builds of the headless client, each
on its own new homeserver, and compares what the client showed, field by field
and barrier by barrier. It answers one question: does a user see anything
different with this build? Every difference has to be explained by an entry in
[`allowlist.toml`](allowlist.toml), or the comparison fails.

It needs Python 3.11 or newer and no packages. Clients speak versions 2 and 3 of
the protocol in [`native/headless/PROTOCOL.md`](../../native/headless/PROTOCOL.md).

```sh
cargo build -p headless
python3 tool/stack-diff/stack_diff.py both --seed 1 --length 80 \
    --left target/debug/meteor-headless --right /path/to/other/meteor-headless
```

`run --build … --out a.json` runs one build and `compare a.json b.json` compares
two saved runs, so a slow baseline only has to run once per seed.

| Exit status | Meaning |
| --- | --- |
| 0 | Nothing unexplained. |
| 1 | At least one difference no allowlist entry explains. |
| 2 | A run did not finish, or a [required surface](#required-surfaces) was not covered, for example because the build can't sign in yet. This is never a pass, whatever the finished part looked like. |

A wait that goes on for `--stall-limit` seconds ends the run as unfinished. It is
a watchdog: no result depends on how fast something was.

`--strict` ignores the allowlist, for two runs of one build.

`--shared-tail` is for two builds that load different amounts of history, where a
timeline holds the same events but reaches back further on one side. Items are
aligned by their labels, and what only one side holds before everything both
hold is left out; one `windows:` line says how many timelines that touched and by
how much. The rest of a timeline is compared as ever, so an event missing from the
middle, one more at the new end, a different order or a repeat still differ, and
so do windows with nothing in common or one that is empty. It says nothing about
the part it leaves out, which a pagination has to reach on both sides.

`--peer-build` picks the build of the encrypted peer, by default the one under
test. While a build can't do all a peer has to, compare with a peer of the
baseline on both sides, so that only the tested client differs.

## Homeservers

`--server continuwuity` (the default) starts the release pinned for the end-to-end
tests, or the binary given with `--continuwuity`. `--server synapse` starts the
Complement image of Synapse with
Podman; there is no public image of it, so build one from Synapse's
`docker/complement` and pass it with `--synapse-image`. The Synapse in that
image runs on SQLite, with a certificate authority made up for the run.

Both start from an empty database on a private port, and are gone afterwards. A
template of an already set up server would start faster, but the point is that
both sides of a comparison begin from the same nothing.

Use Synapse for a verdict, see [Limits](#limits).

The tested client reaches its server through a small proxy in
[`harness/proxy.py`](harness/proxy.py), which can take the connection away and
sees how far the client got with its to-device messages.

## The workload

`workload.py` turns a seed and a length into a list of steps, so that a seed
alone decides what happens. Other users act through the Matrix API directly,
and the tested account only through protocol commands: messages, replies,
threads, edits, reactions, redactions, polls, joins, leaves, and messages it has
no key for on one side; sends, read markers, opening and closing timelines,
pagination and accepting invites on the other.

Messages from others to encrypted rooms are always ones the tested client can't
decrypt here, because they come from plain API calls. Decryption that works
comes after the workload, in the [surfaces](#required-surfaces).

What the client does with a read marker, a pagination or opening and closing a
timeline depends on how far sync got, so these steps wait for a barrier after
anything a peer did in that room.

Before a barrier, the tested user may read on another device, which only sends
receipts through the API: a thread receipt for the newest reply of a thread, or
one of `main` for the newest message outside threads. These come from a random
generator of their own, so a seed keeps all its other steps as they were.

## Required surfaces

After the workload, `surfaces.py` runs a fixed series of steps, the same for each
seed, with `peer`: a second client with a crypto stack of its own. Each surface
exports what the tested client shows, normalized like the barriers, under
`surfaces/<name>/export`.

Every surface in this list has to be exercised by both runs. One that a build
can't do, because a command answers `notPorted`, because a surface it builds on
was not covered or because the run stopped before it, ends the comparison with
exit status 2 and a `NOT COVERED` line, even if both runs agree. A workload step
that answers `notPorted` counts the same. A migration task is done with a surface
when that line is gone and the comparison against the baseline passes.

| Surface | What it does and exports | Task |
| --- | --- | --- |
| `encryptedConversation` | Peer creates an encrypted room and invites; both write and read each other. The timeline, and what became of the tested client's message at the peer. | T13, T14 |
| `drafts` | A message draft with a reply target and HTML, and an edit draft, read back after a clean restart. | T13 |
| `membersAndPowerLevels` | The tested client creates a room, invites the peer and makes it a moderator. `RoomMembersData`, profiles, `RoomDetailsData`, `RoomPowerLevelSettingsData`. | T17 |
| `verificationShields` | Before verification: own device and devices without their IDs, the peer's status, identity warnings, the shields of an encrypted message and of one sent in the clear. | T15 |
| `sasVerification` | A real emoji verification of the peer in a direct room, and the same export after it. | T15 |
| `media` | An encrypted image each way, compared by SHA-256 with what was sent, and the timeline with both. | T13, T16 |
| `attachments` | A video, an audio message and a file each way, compared by SHA-256 with what was sent; which error a file gets that no server allows; the timeline with all of them. | T16 |
| `offlineRecovery` | The connection goes; the client writes a message and the peer two. Afterwards the written one arrives once, the missed ones show up without pagination and are readable. | T13, T14 |
| `threadsEditsAndPins` | In the room of the tested client: a thread as its own timeline with a reply from each side, the main timeline with its summary, the versions of an edited message and the pins. | T14 |
| `notificationMode` | The tested client changes the mode of its room. What `RoomDetailsData` then says. | T18 |
| `favouritesAndFolders` | The tested client pins its room, orders it, puts it in a folder, renames and deletes folders and marks it unread. Its `RoomSummaryData` after each. | T17 |
| `spaces` | The tested client creates a space and adds its room. `space_list`, `SpaceRoomListData` and what leaving would take along. | T17 |
| `knocking` | The peer asks to join a room of the tested client, which marks the request seen and lets the peer in. `KnockRequestsData` at each point, `RoomSecuritySettingsData`, the members. | T17 |
| `pushRulesAndKeywords` | Another device sets a keyword; the peer writes a message without it and one with it in that room, once a change that shows proved the rules arrived. What each message added to the counts, which must be nothing and one each. Both are in the room list. | T18 |
| `keyBackup` | The tested client makes a backup. A new device of the same user: its status, what a wrong recovery key is answered, and its status after the right one. | T15 |
| `backupRestore` | That device reads a message from before it existed. | T14, T15 |
| `identityChange` | The verified peer resets its identity. The trust export while that stands out, and after the verification is withdrawn. | T15 |
| `identityReset` | The tested client resets its identity, and what its status says afterwards. | T15 |

Not asked for yet, so a build that lacks them still passes: server search (T20,
which ports `message_search`). The task that ports one of these adds its surface here.

## Barriers

A barrier is the point where both runs have to be in the same state, reached
without any sleep:

1. The tested user tags each joined room with the barrier's number, which the
   room list shows. It is not a timeline event, because a timeline event would
   push the one under test out of the short timeline a closed room syncs with.
2. A message goes to a dedicated clock room, and the barrier waits for it to
   become that room's last message. Room updates arrive in order, so what was
   sent earlier has arrived too.
3. Each open timeline gets a reaction on its newest item, and the barrier waits
   for it in the snapshot. The reaction is left out of the comparison.

The generator allows one event per closed room between barriers, because that
is all that a client is certain to have by then.

The surfaces have their own waits, all on state: an event in a snapshot, a
to-device marker the client went past, a flow state, `sync_state`. A readable
message means that the sync with the event and the to-device messages before the
marker were both handled, and that a last decryption attempt ended.

## Normalization

At every barrier the run exports `RoomSummaryData`, `ChatMessageData` and unread
counts. IDs become the workload's labels, so that `$abc` reads `quiet.2` in both
runs. Timestamps become their rank among those of the same field, from the
newest. A transaction ID and the source of an image only count as being there
or not, since the source holds a random key; the image itself is compared by its
bytes. Device IDs and verification flow IDs are dropped. The order of `room_list`
is dropped, because it is the order of a hash map and the app sorts it itself;
the order of a timeline is compared. Readers of a message are compared by who they
are and whether a time came along, because the app sorts them by name and shows a
time only in a room of two.

Nothing is merged. A timeline is a dictionary by item with its order next to it,
and an event shown twice stays twice, the second time as `label#2`, so `[A]`
against `[A, A]` differs in `order` and in the fields of `A#2`. That goes for an
event nobody labelled too, such as a member joining: it is told from another of
its kind by the ID it had in that run, before IDs are rewritten. The same goes for
a room listed twice.

## The allowlist

An entry in [`allowlist.toml`](allowlist.toml) explains one field going from one
value to another:

```toml
[[allow]]
path = "barriers/*/rooms/*/unreadCount"
left = 1
right = 0
why = "What changed and why it is fine."
```

An `[[allow_fact]]` entry explains a count that is off by what the workload says
it should be. `facts.py` works that out from the steps, per barrier and room, so
the entry holds nowhere else: not where nothing was taken back, not in another
room, and not for one more than the steps add up to. Both counts have to be
numbers, and `unreadMessages` is the only fact there is:

```toml
[[allow_fact]]
path = "barriers/*/rooms/*/unreadCount"
fact = "unreadMessages"
why = "What changed and why it is fine."
```

An `[[allow_item]]` entry explains an item of a timeline that only one side shows.
The item has to have `field` set, and the workload has to say the same of that
event in that room by that barrier: `redactedThreadReply` is the only fact there
is. It comes out before the comparison, along with what it did to the rank of the
timestamps and to the read marker. An item shown twice is never explained:

```toml
[[allow_item]]
path = "barriers/*/timelines/*"
side = "left"
field = "redaction"
fact = "redactedThreadReply"
why = "Which items only that side shows, and why that is fine."
```

All the keys are required in each. `*` stands for exactly one whole path segment, such as
a barrier or a room, and the path starts at a part of the run (`barriers`,
`surfaces`, `steps`, `blocked`) and ends in a field, spelled out. `barriers/*`,
`**`, `barriers/1*/unreadCount` and the like are refused when the file is loaded,
which is exit status 2. Several values take several entries. `"<missing>"` is a
field only one side has, `"<null>"` one that is null.

## The self-test

The self-test needs a commit that can sign in, which is the last one before the
migration replaced login. `selftest/build.sh` builds it clean and once for each
plant:

| Build | Patch | Has to show up at |
| --- | --- | --- |
| `planted` | [one unread message too many](selftest/planted-difference.patch) | `barriers/…/unreadCount` |
| `duplicate` | [the newest event of a timeline twice](selftest/planted-duplicate.patch) | the `order` of a timeline |
| `surface` | [a draft loses its HTML](selftest/planted-surface.patch) | `surfaces/drafts/…/htmlText` |

`selftest/check.sh` then requires that the same build and seed show nothing but
what [`baseline-races.toml`](selftest/baseline-races.toml) lists, that
each plant fails where it should, and that entries with exact values explain the
first one and nothing else.

```sh
git worktree add /tmp/baseline <commit>
tool/stack-diff/selftest/build.sh /tmp/baseline /tmp/built
tool/stack-diff/selftest/check.sh /tmp/built --seed 1 --length 80
```

`python3 -m unittest discover tool/stack-diff/tests` covers the parts that need
no homeserver.

## Limits

- A debug build of the Matrix SDK 0.18 stops at a `debug_assert!` in
  `linked_chunk/order_tracker.rs` for some workloads. That run reports exit
  status 2. Release builds don't have the assertion.
- An entry for a count explains the values, not the cause, so it would also explain
  the same numbers from a bug. `--strict` shows all of them, and the self-test uses it.
- Differences in what the client sends to the server are only seen as far as
  they come back to it.
- Continuwuity is noisy with the baseline build. A timeline opened right after
  the first barrier, as seed 6 does, sometimes shows a different window or unread
  count, although the same answers reached the client; and an in-room verification
  sometimes stays at `requested` on the side that asked, which ends as unfinished.
  Seeds 1 to 4 and 7 to 12 agreed. Synapse agreed in all 12 runs of seeds 1 to 4
  and 6 to 9, so a verdict is Synapse's.
- The baseline on Synapse sometimes never shows a barrier's reaction in a timeline
  opened just before it, which ends as unfinished: seed 5 at length 80 did so in
  three of five runs, the cause unknown. It also differs from itself in the preview
  of a new space, and a debug build of it in the summary of a thread root.
- Continuwuity takes the `$ME` of sliding sync literally, which leaves the baseline
  without its own membership, and so without unread counts and mentions. The proxy
  names the user instead on that server, so that both sides get the same answers.
- Continuwuity bundles only the content of a thread's latest reply, without an event
  ID, so the baseline shows no latest reply there. Entries of `allowlist.toml` with
  `server = "continuwuity"` cover that, and hold on that server only.
- A plant only shows where the workload gives it something to change: seed 2 at
  length 60 on Continuwuity has no unread message at any barrier, and `planted`
  goes unnoticed there. Seeds 1, 3, 4, 7 and 8 at length 80 show it.
