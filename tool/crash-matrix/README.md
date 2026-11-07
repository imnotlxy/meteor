# crash-matrix

Kills the headless client with `SIGKILL` at every passing of every crash point,
restarts it, and checks that nothing was lost. Nothing is chosen at random: a
dry run counts how often the workload passes each point, and then each
(point, passing) pair is one case on one fresh pair of accounts.

It needs Python 3.11 or newer and no packages, and shares its harness with
[stack-diff](../stack-diff/README.md). Homeserver options are the same.

```sh
cargo build -p headless --features crash-points
python3 tool/crash-matrix/crash_matrix.py --build target/debug/meteor-headless --jobs 8
```

`--points 'store.*'` limits the matrix to some points, and
`--only store.commit.after:3@restored` runs one case. `--keep-failed <dir>` keeps
the data of failed cases, and `--out <file>` writes everything as JSON.

| Exit status | Meaning |
| --- | --- |
| 0 | Every declared point was reached, every case fired and finished, and every invariant held at least once and was never violated. |
| 1 | An invariant was violated. |
| 2 | Something was left open: a declared point the workload never reaches, a case that never fired, a single case that was not covered or did not finish, or an invariant no case could check. This is not a pass. |

The verdict goes case by case, so one open case among hundreds is still status 2.
A build that can't sign in yet ends with status 2, every invariant reported as
not covered.

A passing near the end of the count can fail to happen again, because the number
of events a client handles depends on timing. Such a case is listed and the
status is 2: nothing excuses it, and the run has to be repeated.

Use Synapse for a verdict. On Continuwuity some cases fail for reasons that have
nothing to do with the crash, see [Limits](#limits).

## The workload

`scenario.py` runs `A`, the client under test, with `METEOR_CRASH_AT` set, and
`B`, which is never armed and stands for the rest of the world. They share two
encrypted rooms, the second of which starts a new Megolm session later on, and a
plain one. When `A` dies, the case restarts it without the crash point and goes
on with the stage it died in, so the rest of the workload runs on the restarted
process.

B invites `A` only after `A`'s device keys are on the server, and sends only
after it has seen a message from `A`. B starts tracking `A`'s devices with the
invite, and Synapse's sliding sync does not mention keys uploaded before two
users shared a room, which without this order leaves `A` without a key in a run
that never crashed.

A send the crash interrupted has an unknown outcome and isn't repeated: the
client's own queue has to finish it, which is what the check looks at.

State like the sync position is only kept by a process started with rooms in
its store, so a crash in the process that signed in tests something else than a
crash after a restart. Each case therefore names its phase, `fresh` or `restored`:
the workload includes a clean restart, and passings are counted and armed apart
for the process before it and the one after.

Three scenarios go beyond the points and always run, under the point `scenario`:

| Scenario | What happens |
| --- | --- |
| `queuedMessage` | The proxy holds the sends, so that they are in the persistent queue and nowhere else when `A` is killed. |
| `sendAnswerLost` | The server takes a message and the answer never reaches `A`, which is killed. The transaction ID has to keep it from arriving twice. |
| `historyGap` | `A` is killed, and more is sent than a sync brings at once. Paginating has to bring back all of it, in order. This is the only place that paginates. |

`A` reaches its server through the proxy in
[`harness/proxy.py`](../stack-diff/harness/proxy.py), which is how these are set
up and how the tool sees transaction IDs and to-device progress.

## A server in trouble

`server_trouble.py` needs no crash: on a real homeserver, the proxy answers the
sends and then the sync of a running client with `429`, `500`, `502`, `503` and
cut connections, three in a row for each, and last it loses the answer to a send
the server took. What was sent has to reach the server exactly once and what the
server got has to reach the client, with nobody doing anything for it. Once is
counted on the server for the plain room, and in the timeline of a second client
for the encrypted one.

## The invariants

| Name | What holds |
| --- | --- |
| `restart` | `A` restarts and still has its account. |
| `noNewUtd` | A message `A` could read before the crash, it can still read. |
| `toDevice` | A message whose key was in flight at the crash becomes readable. |
| `messages` | Each message `A` confirmed to have queued arrives at `B` exactly once, nothing interrupted arrives twice, and every message from `B` shows up in `A`'s timeline by itself. |
| `queue` | Each message confirmed as queued is sent or still on its way: its item leaves the sending state, or the server took its transaction ID. Gone from the timeline with neither is a queue that forgot it. |
| `reads` | What was marked as read reaches the server. A crash past a commit that stored it leaves it to the client to send it, as the command never answered: the store of the client that died tells what it owes, and a row gone with no receipt on the server is a dropped read. |

A case judges the invariants that apply to where it crashed, so a crash before
any message was read has `noNewUtd` as not applicable. Not applicable and not
covered are different things, and only the second fails the matrix.

"Confirmed as queued" is a local echo with a transaction ID, or the answer to
`send_message`. An empty timeline proves nothing: only what was confirmed counts,
and each of those is followed by its transaction ID.

A check doesn't paginate, because that could repair what it looks for. It sends a
marker event and a to-device marker, waits until `A` went past both, and then
looks. Events and to-device messages are delivered in order, so whatever came
before has been handled.

Every wait ends on a state change. `--stall-limit` is a watchdog on top of that: a
case it stops is unfinished, exit status 2, and not violated. It never makes
anything pass, and no result depends on how fast something was.

## The self-test

The self-test needs a commit that can sign in, which is the last one before the
migration replaced login, and that commit has none of the crash points the
migration added. [`selftest/crash-points.patch`](selftest/crash-points.patch)
gives it test-only ones around a send and on each pushed event.
[`selftest/planted-crash-bug.patch`](selftest/planted-crash-bug.patch) adds a
journal that resends a message if the process died after the server took it,
without the original transaction ID, which only a crash at `selftest.send.after`
turns into a duplicate. [`selftest/planted-lost-queue.patch`](selftest/planted-lost-queue.patch)
drops the persisted send queue on restore, and
[`selftest/planted-sync-position.patch`](selftest/planted-sync-position.patch)
patches a copy of the SDK to store the sync position before the events of that
response, with a test-only crash point between the two. `selftest/check.sh`
requires the clean build to pass on the send points, and each plant to fail in the
way that bug shows: a repeated message at `selftest.send.after`, a queue that
forgot in `queuedMessage`, and events that never reached the timeline.

Two plants start from the current checkout instead, as their bugs are in what
replaced the SDK. [`selftest/planted-lost-reads.patch`](selftest/planted-lost-reads.patch)
drops the stored reads on restart, which has to show as a dropped read among the
cases of `store.commit.after`: a commit tells nobody what it held, so the matrix
looks into the store of the client that died to see what it owes the server.
[`selftest/planted-new-transaction.patch`](selftest/planted-new-transaction.patch)
retries an encrypted message under a new transaction ID, which leaves each
transaction with one event: only what the second client of `server_trouble.py`
reads in the room shows the message twice.

```sh
git worktree add /tmp/baseline <commit>
tool/crash-matrix/selftest/build.sh /tmp/baseline /tmp/built
tool/crash-matrix/selftest/check.sh /tmp/built --jobs 8 \
    --server synapse --synapse-image <image>
```

`python3 -m unittest discover tool/crash-matrix/tests` covers the parts that need
no homeserver.

## Limits

- Only one crash per case: a crash during the recovery from a crash is not
  covered.
- Where in a sync a passing of an event-counting point falls depends on timing,
  so the same case does not always hit the same moment. A violated case can pass
  when run again; a violation is still a violation. For the same reason the last
  passing of such a point can stay unfired, which is status 2 until a repeat.
- With the sync position plant, paginating to the start of the room does not
  bring the events back either: the events are skipped without a gap. A plant
  that only pagination could repair does not exist yet.
- Continuwuity is noisy here: of 200 runs without any crash, one had a message
  unreadable at `B` and one a message twice in `B`'s timeline, and an invite once
  did not reach `A` within the stall limit. Synapse had no violation on the full
  matrix of the self-test build.
