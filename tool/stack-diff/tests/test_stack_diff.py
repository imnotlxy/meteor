"""Run with `python3 -m unittest discover tool/stack-diff/tests`."""

import contextlib
import io
import json
import sys
import tempfile
import unittest
import re
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from compare import (  # noqa: E402
    MISSING,
    NULL,
    Allowance,
    BadAllowlist,
    Difference,
    FactAllowance,
    ItemAllowance,
    WindowLength,
    differences,
    gaps,
    judge,
    load_allowlist,
)
from harness.headless import CommandFailed  # noqa: E402
from harness.homeservers import Continuwuity, Synapse  # noqa: E402
from harness.proxy import with_user_named  # noqa: E402
from facts import LOADED_AT_FIRST_LOOK, UnreadGap, WorkloadFacts, facts_of  # noqa: E402
from normalize import (  # noqa: E402
    Labels,
    normalize_rooms,
    normalize_timeline,
    rank_timestamps,
    rewrite_ids,
    with_content,
)
from stack_diff import AGREEMENT, UNEXPLAINED, UNFINISHED, compare_results  # noqa: E402
from surfaces import (  # noqa: E402
    EXERCISED,
    NOT_PORTED,
    OLDER_BUILDS_PIN,
    REQUIRED_SURFACES,
    STEPS,
    TESTED,
    UNCOVERED,
    Surfaces,
    WrongCounts,
    keyword_counts,
    pin_room,
    tiny_png,
)
from workload import ACTS_ON_WHAT_IS_SHOWN, generate  # noqa: E402


def run_of(unread: int) -> dict:
    barrier = {"rooms": {"room:a": {"unreadCount": unread}}}
    return {"blocked": None, "steps": 1, "barriers": {"0": barrier}, "surfaces": {}}


NO_FACTS = WorkloadFacts()
ALLOWLIST = Path(__file__).resolve().parent.parent / "allowlist.toml"


def item(event_id: str, sender: str = "@a:s") -> dict:
    return {"eventId": event_id, "senderId": sender, "reactions": []}


def timeline_run(*event_ids: str) -> dict:
    labels = Labels()
    labels.name("$a", "a")
    labels.name("$b", "b")
    snapshot = {"items": [item(event_id) for event_id in event_ids]}
    timeline = normalize_timeline(snapshot, labels)
    barrier = {"timelines": {"room:a": timeline}}
    return {"blocked": None, "steps": 1, "barriers": {"0": barrier}, "surfaces": {}}


def labelled(event_id: str) -> Labels:
    labels = Labels()
    labels.name(event_id, event_id.removeprefix("$"))
    return labels


def entries_of(toml: str) -> list[Allowance]:
    with tempfile.NamedTemporaryFile("w", suffix=".toml") as file:
        file.write(toml)
        file.flush()
        return load_allowlist(Path(file.name))


class Workload(unittest.TestCase):
    def test_a_seed_decides_the_workload(self):
        self.assertEqual(generate(7, 80), generate(7, 80))

    def test_seeds_differ(self):
        self.assertNotEqual(generate(7, 80), generate(8, 80))

    def test_it_ends_on_a_barrier(self):
        self.assertEqual(generate(7, 80)[-1]["op"], "barrier")

    def test_the_client_only_acts_on_rooms_it_has_caught_up_with(self):
        for seed in range(30):
            unseen = set()
            for step in generate(seed, 80):
                if step["op"] == "barrier":
                    unseen.clear()
                elif step["op"].startswith("peer_"):
                    unseen.add(step["room"])
                elif step["op"] in ACTS_ON_WHAT_IS_SHOWN:
                    self.assertNotIn(step["room"], unseen)


    def test_receipts_from_elsewhere_leave_the_other_steps_alone(self):
        for seed in range(30):
            steps = generate(seed, 80)
            others = [step for step in steps if step["op"] != "elsewhere_read"]
            self.assertEqual(others, generate(seed, 80, receipts=False))
            self.assertTrue(any(step["op"] == "elsewhere_read" for step in steps))

    def test_a_thread_receipt_is_for_the_newest_reply_of_its_thread(self):
        for seed in range(30):
            newest: dict[tuple[str, str], str] = {}
            taken_back = set()
            for step in generate(seed, 80):
                if step["op"] == "peer_thread":
                    newest[(step["room"], step["target"])] = step["label"]
                elif step["op"] == "peer_redact":
                    taken_back.add(step["target"])
                elif step["op"] == "elsewhere_read" and step["thread"] != "main":
                    self.assertEqual(newest[(step["room"], step["thread"])], step["target"])
                    self.assertNotIn(step["target"], taken_back)


class Normalizing(unittest.TestCase):
    def test_ids_become_the_same_label_wherever_they_appear(self):
        labels = Labels()
        labels.name("$abc", "event:one")
        rewritten = rewrite_ids({"eventId": "$abc", "replyTo": {"id": "$abc"}}, labels)
        self.assertEqual(rewritten["eventId"], "event:one")
        self.assertEqual(rewritten["replyTo"]["id"], "event:one")

    def test_an_unknown_event_does_not_keep_its_id(self):
        self.assertEqual(rewrite_ids("$abc", Labels()), "$unlabelled")

    def test_timestamps_only_keep_their_order(self):
        early = [{"timestamp": 1000}, {"timestamp": 2000}]
        late = [{"timestamp": 500000}, {"timestamp": 900000}]
        self.assertNotEqual(early, late)
        rank_timestamps(early, Labels())
        rank_timestamps(late, Labels())
        self.assertEqual(early, late)


    def test_flat_items_of_older_builds_compare_as_tagged_content(self):
        flat_video = {
            "id": "a",
            "body": "",
            "isSystem": False,
            "isSticker": False,
            "isSpoiler": True,
            "spoilerReason": None,
            "fileSource": "src",
            "fileName": "clip.mp4",
            "fileMimeType": "video/mp4",
            "fileSize": 10,
            "video": {"loops": False},
            "audioWaveform": [],
            "isVoiceMessage": False,
            "isUnableToDecrypt": False,
        }
        tagged_video = {
            "id": "a",
            "body": "",
            "content": {
                "kind": "video",
                "file": {"source": "src", "name": "clip.mp4", "mimeType": "video/mp4", "size": 10},
                "video": {"loops": False},
                "spoiler": {"reason": None},
            },
        }
        self.assertEqual(with_content(flat_video), tagged_video)
        self.assertIs(with_content(tagged_video), tagged_video)

    def test_flat_voice_notices_and_deletions_get_their_kind(self):
        def kind(item):
            return with_content(item)["content"]["kind"]

        self.assertEqual(kind({"audioSource": "a", "isVoiceMessage": True}), "voice")
        self.assertEqual(kind({"audioSource": "a", "isVoiceMessage": False}), "audio")
        self.assertEqual(kind({"textKind": "notice"}), "notice")
        self.assertEqual(kind({"isSystem": True, "redaction": {"reason": None}}), "redacted")
        self.assertEqual(kind({"imageSource": "i", "isSticker": True}), "sticker")
        self.assertEqual(kind({"isUnableToDecrypt": True}), "unableToDecrypt")

class Repeats(unittest.TestCase):
    def test_an_event_shown_twice_is_a_difference(self):
        found = differences(timeline_run("$a"), timeline_run("$a", "$a"))
        self.assertTrue(found)
        self.assertIn("barriers/0/timelines/room:a/order", [d.path for d in found])

    def test_the_second_showing_is_kept_as_an_item(self):
        timeline = normalize_timeline({"items": [item("$a"), item("$a")]}, labelled("$a"))
        self.assertEqual(timeline["order"], ["a", "a#2"])
        self.assertEqual(sorted(timeline["items"]), ["a", "a#2"])

    def test_order_is_kept(self):
        self.assertTrue(differences(timeline_run("$a", "$b"), timeline_run("$b", "$a")))

    def test_a_third_showing_differs_from_two(self):
        self.assertTrue(differences(timeline_run("$a", "$a"), timeline_run("$a", "$a", "$a")))

    def test_two_items_nobody_labelled_stay_two(self):
        timeline = normalize_timeline({"items": [item("$x"), item("$y")]}, Labels())
        self.assertEqual(len(timeline["order"]), 2)

    def test_a_room_listed_twice_is_a_difference(self):
        once = normalize_rooms([{"id": "!a"}], Labels())
        twice = normalize_rooms([{"id": "!a"}, {"id": "!a"}], Labels())
        self.assertEqual(differences({"rooms": once}, {"rooms": twice})[0].left, MISSING)


class Comparing(unittest.TestCase):
    def test_equal_runs_have_no_differences(self):
        self.assertEqual(differences(run_of(1), run_of(1)), [])

    def test_a_changed_field_is_named_with_its_path(self):
        (found,) = differences(run_of(1), run_of(0))
        self.assertIn("room:a/unreadCount", found.path)

    def test_an_unexplained_difference_stays_unexplained(self):
        self.assertEqual(len(judge(run_of(1), run_of(0), []).unexplained), 1)

    def test_an_entry_explains_what_it_says(self):
        entry = Allowance("barriers/*/rooms/*/unreadCount", "why", 1, 0)
        verdict = judge(run_of(1), run_of(0), [entry])
        self.assertEqual(verdict.unexplained, [])
        self.assertEqual(len(verdict.explained), 1)


def finished_run(**changes) -> dict:
    surfaces = {name: {"state": EXERCISED, "export": {"x": 1}} for name in REQUIRED_SURFACES}
    run = {"build": "b", "log": [], "blocked": None, "steps": {}, "barriers": {}}
    return run | {"surfaces": surfaces} | changes


def quietly(left: dict, right: dict) -> int:
    with contextlib.redirect_stdout(io.StringIO()):
        return compare_results(left, right, None)


def windowed(*event_ids: str, marker: int | None = None) -> dict:
    items = {event_id: {"body": event_id} for event_id in event_ids}
    return {"order": list(event_ids), "readMarkerIndex": marker, "items": items}


def windowed_run(timeline: dict) -> dict:
    barrier = {"timelines": {"room": timeline}}
    return {"blocked": None, "steps": {}, "barriers": {"0": barrier}, "surfaces": {}}


class SharedTail(unittest.TestCase):
    def verdict(self, left: dict, right: dict):
        return judge(windowed_run(left), windowed_run(right), [], shared_tail=True)

    def paths(self, left: dict, right: dict) -> list[str]:
        return [difference.path for difference in self.verdict(left, right).unexplained]

    def test_a_longer_window_is_no_difference_but_is_summed_up(self):
        verdict = self.verdict(windowed("a", "b", "c"), windowed("b", "c"))
        self.assertEqual(verdict.unexplained, [])
        self.assertEqual(
            verdict.windows, [WindowLength("barriers/0/timelines/room", 3, 2)]
        )

    def test_it_is_a_difference_unless_asked_for(self):
        left, right = windowed_run(windowed("a", "b")), windowed_run(windowed("b"))
        self.assertTrue(judge(left, right, []).unexplained)

    def test_a_field_of_a_shared_item_still_differs(self):
        right = windowed("b", "c")
        right["items"]["c"]["body"] = "changed"
        self.assertEqual(
            self.paths(windowed("a", "b", "c"), right),
            ["barriers/0/timelines/room/items/c/body"],
        )

    def test_an_event_missing_from_the_middle_still_differs(self):
        paths = self.paths(windowed("a", "b", "c", "d"), windowed("b", "d"))
        self.assertIn("barriers/0/timelines/room/items/c/body", paths)
        self.assertIn("barriers/0/timelines/room/order", paths)

    def test_one_more_at_the_new_end_still_differs(self):
        self.assertIn(
            "barriers/0/timelines/room/items/d/body",
            self.paths(windowed("a", "b", "c", "d"), windowed("b", "c")),
        )

    def test_a_changed_order_still_differs(self):
        self.assertEqual(
            self.paths(windowed("a", "b", "c"), windowed("c", "b")),
            ["barriers/0/timelines/room/order"],
        )

    def test_a_repeat_older_than_the_shared_part_still_differs(self):
        self.assertTrue(self.paths(windowed("a", "a#2", "b"), windowed("b")))

    def test_windows_without_anything_shared_still_differ(self):
        self.assertTrue(self.paths(windowed("a", "b"), windowed("c")))

    def test_an_empty_window_still_differs(self):
        self.assertTrue(self.paths(windowed("a", "b"), windowed()))

    def test_a_read_marker_counts_from_the_shared_part(self):
        left = windowed("a", "b", "c", marker=2)
        self.assertEqual(self.paths(left, windowed("b", "c", marker=1)), [])
        self.assertEqual(
            self.paths(left, windowed("b", "c", marker=0)),
            ["barriers/0/timelines/room/readMarkerIndex"],
        )

    def test_a_read_marker_older_than_the_shared_part_is_not_compared(self):
        self.assertEqual(self.paths(windowed("a", "b", "c", marker=0), windowed("b", "c")), [])

    def test_the_runs_themselves_stay_as_they_were(self):
        left = windowed_run(windowed("a", "b"))
        judge(left, windowed_run(windowed("b")), [], shared_tail=True)
        self.assertEqual(left["barriers"]["0"]["timelines"]["room"]["order"], ["a", "b"])

    def test_items_nobody_labelled_keep_their_number_in_a_longer_window(self):
        def order(*senders: str) -> list[str]:
            items = [item(f"$unknown{n}", sender) for n, sender in enumerate(senders)]
            return normalize_timeline({"items": items}, Labels())["order"]

        self.assertEqual(order("@a:s", "@a:s")[-1:], order("@a:s"))


class ItemEntries(unittest.TestCase):
    entry = dict(
        path="barriers/*/timelines/*",
        side="left",
        field="redaction",
        fact="redactedThreadReply",
        why="w",
    )
    facts = WorkloadFacts(redacted_thread_replies={"0": {"room": frozenset({"b"})}})

    def run_pair(self, left, right, entry=None, facts=None, shared_tail=False):
        allowance = ItemAllowance(**(entry or self.entry))
        return judge(
            windowed_run(left),
            windowed_run(right),
            [allowance],
            shared_tail,
            facts or self.facts,
        )

    def tombstone(self) -> dict:
        timeline = windowed("a", "b", "c")
        timeline["items"]["b"]["redaction"] = {"redactedById": "peer"}
        return timeline

    def test_an_item_only_one_side_shows_is_explained_by_what_it_has(self):
        verdict = self.run_pair(self.tombstone(), windowed("a", "c"))
        self.assertEqual(verdict.unexplained, [])
        self.assertEqual([path for path, _ in verdict.dropped], [
            "barriers/0/timelines/room/items/b"
        ])

    def test_an_item_without_that_field_stays_a_difference(self):
        self.assertTrue(self.run_pair(windowed("a", "b", "c"), windowed("a", "c")).unexplained)

    def test_the_other_side_is_not_explained(self):
        self.assertTrue(self.run_pair(windowed("a", "c"), self.tombstone()).unexplained)

    def test_an_item_both_sides_show_stays_compared(self):
        verdict = self.run_pair(self.tombstone(), windowed("a", "b", "c"))
        self.assertIn(
            "barriers/0/timelines/room/items/b/redaction/redactedById",
            [difference.path for difference in verdict.unexplained],
        )

    def test_another_timeline_is_not_explained(self):
        entry = self.entry | {"path": "barriers/*/timelines/other"}
        self.assertTrue(self.run_pair(self.tombstone(), windowed("a", "c"), entry).unexplained)

    def test_the_others_keep_their_places(self):
        left, right = self.tombstone(), windowed("a", "c")
        for rank, key in enumerate(("c", "b", "a")):
            left["items"][key]["timestampMillis"] = rank
        right["items"]["c"]["timestampMillis"] = 0
        right["items"]["a"]["timestampMillis"] = 1
        self.assertEqual(self.run_pair(left, right).unexplained, [])

    def test_a_read_marker_after_it_moves_with_the_others(self):
        left = self.tombstone()
        left["readMarkerIndex"] = 2
        self.assertEqual(self.run_pair(left, windowed("a", "c", marker=1)).unexplained, [])

    def test_a_plain_redacted_message_that_went_missing_stays_a_difference(self):
        nothing_taken_back_in_a_thread = WorkloadFacts(
            redacted_thread_replies={"0": {"room": frozenset()}}
        )
        verdict = self.run_pair(
            self.tombstone(), windowed("a", "c"), facts=nothing_taken_back_in_a_thread
        )
        self.assertTrue(verdict.unexplained)
        self.assertEqual(verdict.dropped, [])

    def test_a_thread_reply_of_another_room_explains_nothing(self):
        elsewhere = WorkloadFacts(redacted_thread_replies={"0": {"other": frozenset({"b"})}})
        self.assertTrue(
            self.run_pair(self.tombstone(), windowed("a", "c"), facts=elsewhere).unexplained
        )

    def test_a_thread_reply_of_a_later_barrier_explains_nothing(self):
        later = WorkloadFacts(redacted_thread_replies={"1": {"room": frozenset({"b"})}})
        self.assertTrue(
            self.run_pair(self.tombstone(), windowed("a", "c"), facts=later).unexplained
        )

    def test_a_redacted_thread_reply_shown_twice_stays_a_difference(self):
        twice = windowed("a", "b", "b#2", "c")
        for key in ("b", "b#2"):
            twice["items"][key]["redaction"] = {"redactedById": "peer"}
        verdict = self.run_pair(twice, self.tombstone())
        self.assertIn(
            "barriers/0/timelines/room/order",
            [difference.path for difference in verdict.unexplained],
        )
        self.assertEqual(verdict.dropped, [])

    def test_a_redacted_thread_reply_shown_twice_against_none_stays_a_difference(self):
        twice = windowed("a", "b", "b#2", "c")
        for key in ("b", "b#2"):
            twice["items"][key]["redaction"] = {"redactedById": "peer"}
        verdict = self.run_pair(twice, windowed("a", "c"))
        self.assertIn(
            "barriers/0/timelines/room/items/b#2",
            [
                "/".join(difference.path.split("/")[:6])
                for difference in verdict.unexplained
            ],
        )

    def test_a_side_is_left_or_right(self):
        with self.assertRaises(BadAllowlist):
            ItemAllowance(**self.entry | {"side": "both"})

    def test_a_path_starts_at_a_part_of_a_run(self):
        with self.assertRaises(BadAllowlist):
            ItemAllowance(**self.entry | {"path": "timelines/*"})

    def test_a_fact_is_one_that_is_known(self):
        with self.assertRaises(BadAllowlist):
            ItemAllowance(**self.entry | {"fact": "somethingElse"})


class RepeatedSystemEvents(unittest.TestCase):
    """Membership changes carry no label, so what tells them apart is the ID
    they had before it was rewritten."""

    def timeline(self, *event_ids: str) -> dict:
        snapshot = {"items": [item(event_id) for event_id in event_ids]}
        normalized = normalize_timeline(snapshot, Labels())
        return normalized | {"readMarkerIndex": None}

    def verdict(self, left: dict, right: dict):
        return judge(windowed_run(left), windowed_run(right), [], shared_tail=True)

    def test_one_event_shown_twice_is_marked(self):
        self.assertEqual(
            self.timeline("$join", "$join")["order"], ["@a:s:item:1", "@a:s:item:1#2"]
        )

    def test_two_events_of_a_kind_are_not(self):
        self.assertEqual(
            self.timeline("$join", "$other")["order"], ["@a:s:item:2", "@a:s:item:1"]
        )

    def test_a_repeat_does_not_rename_what_came_before(self):
        self.assertEqual(
            self.timeline("$old", "$join", "$join")["order"][0],
            self.timeline("$old", "$join")["order"][0],
        )

    def test_items_without_an_id_are_not_one_event(self):
        snapshot = {"items": [item(None), item(None)]}
        self.assertEqual(
            normalize_timeline(snapshot, Labels())["order"], ["@a:s:item:2", "@a:s:item:1"]
        )

    def test_a_repeat_among_what_both_hold_is_a_difference(self):
        verdict = self.verdict(self.timeline("$join", "$join"), self.timeline("$join"))
        self.assertTrue(verdict.unexplained)

    def test_a_repeat_older_than_what_both_hold_is_not_trimmed_away(self):
        left = self.timeline("$join", "$join", "$shared")
        right = self.timeline("$shared")
        self.assertEqual(left["order"][-1], right["order"][-1])
        self.assertTrue(self.verdict(left, right).unexplained)

    def test_an_event_only_a_longer_window_holds_is_trimmed(self):
        left = self.timeline("$join", "$shared")
        self.assertEqual(self.verdict(left, self.timeline("$shared")).unexplained, [])


def steps_of(*steps: tuple) -> list[dict]:
    """Steps of one room, closed by a barrier: `(op, label, more...)`."""
    keys = ("op", "label")
    made = [{"room": "room"} | dict(zip(keys, step[:2])) | dict(step[2:]) for step in steps]
    return made + [{"op": "barrier", "index": 7}]


class Facts(unittest.TestCase):
    def gap(self, *steps: tuple) -> UnreadGap:
        return facts_of(steps_of(*steps)).gap("7", "room")

    def test_nothing_taken_back_leaves_no_gap(self):
        self.assertEqual(self.gap(("peer_message", "a")), UnreadGap())

    def test_a_message_taken_back_leaves_no_gap(self):
        self.assertEqual(
            self.gap(("peer_message", "a"), ("peer_redact", "r", ("target", "a"))),
            UnreadGap(),
        )

    def test_a_mention_taken_back_leaves_no_gap(self):
        self.assertEqual(
            self.gap(
                ("peer_message", "a", ("mention", True)),
                ("peer_redact", "r", ("target", "a")),
            ),
            UnreadGap(),
        )

    def test_a_thread_reply_taken_back_is_one_message(self):
        self.assertEqual(
            self.gap(("peer_thread", "t"), ("peer_redact", "r", ("target", "t"))),
            UnreadGap(1),
        )

    def test_what_was_read_before_it_was_taken_back_is_not_a_gap(self):
        self.assertEqual(
            self.gap(
                ("peer_thread", "a"),
                ("tested_read", "x"),
                ("peer_redact", "r", ("target", "a")),
            ),
            UnreadGap(),
        )

    def test_reading_afterwards_closes_the_gap(self):
        self.assertEqual(
            self.gap(
                ("peer_thread", "a"),
                ("peer_redact", "r", ("target", "a")),
                ("tested_send", "x"),
            ),
            UnreadGap(),
        )

    def test_reading_the_main_timeline_elsewhere_closes_the_gap(self):
        self.assertEqual(
            self.gap(
                ("peer_thread", "a"),
                ("peer_redact", "r", ("target", "a")),
                ("peer_message", "m"),
                ("elsewhere_read", None, ("target", "m"), ("thread", "main")),
            ),
            UnreadGap(),
        )

    def test_a_receipt_leaves_a_reply_after_its_event_counted(self):
        self.assertEqual(
            self.gap(
                ("peer_message", "m"),
                ("peer_thread", "t"),
                ("peer_redact", "r", ("target", "t")),
                ("elsewhere_read", None, ("target", "m"), ("thread", "main")),
            ),
            UnreadGap(1),
        )

    def test_a_reply_after_the_receipt_taken_back_later_is_a_gap(self):
        self.assertEqual(
            self.gap(
                ("peer_message", "m"),
                ("peer_thread", "t"),
                ("elsewhere_read", None, ("target", "m"), ("thread", "main")),
                ("peer_redact", "r", ("target", "t")),
            ),
            UnreadGap(1),
        )

    def test_a_reply_before_the_receipt_taken_back_later_is_no_gap(self):
        self.assertEqual(
            self.gap(
                ("peer_thread", "t"),
                ("peer_message", "m"),
                ("elsewhere_read", None, ("target", "m"), ("thread", "main")),
                ("peer_redact", "r", ("target", "t")),
            ),
            UnreadGap(),
        )

    def test_a_receipt_for_history_reads_none_of_the_steps(self):
        self.assertEqual(
            self.gap(
                ("peer_thread", "t"),
                ("peer_redact", "r", ("target", "t")),
                ("elsewhere_read", None, ("target", "history.121"), ("thread", "main")),
            ),
            UnreadGap(1),
        )

    def test_reading_a_thread_elsewhere_leaves_the_gap(self):
        self.assertEqual(
            self.gap(
                ("peer_thread", "a"),
                ("peer_thread", "b"),
                ("peer_redact", "r", ("target", "a")),
                ("elsewhere_read", None, ("target", "b"), ("thread", "root")),
            ),
            UnreadGap(1),
        )

    def test_a_barrier_holds_what_was_true_at_it(self):
        steps = [
            {"op": "peer_thread", "room": "room", "label": "a"},
            {"op": "barrier", "index": 1},
            {"op": "peer_redact", "room": "room", "label": "r", "target": "a"},
            {"op": "barrier", "index": 3},
        ]
        facts = facts_of(steps)
        self.assertEqual(facts.gap("1", "room"), UnreadGap())
        self.assertEqual(facts.gap("3", "room"), UnreadGap(1))

    def test_the_run_ends_with_a_barrier_of_its_own(self):
        steps = steps_of(("peer_thread", "a"), ("peer_redact", "r", ("target", "a")))
        self.assertEqual(facts_of(steps).gap(str(len(steps)), "room"), UnreadGap(1))

    def test_opening_the_room_with_history_nobody_read(self):
        steps = [{"op": "tested_open", "room": "history"}, {"op": "barrier", "index": 1}]
        self.assertEqual(
            facts_of(steps).gap("1", "history"), UnreadGap(LOADED_AT_FIRST_LOOK)
        )

    def test_opening_the_room_with_history_after_reading_it(self):
        steps = [
            {"op": "tested_read", "room": "history"},
            {"op": "tested_open", "room": "history"},
            {"op": "barrier", "index": 2},
        ]
        self.assertEqual(facts_of(steps).gap("2", "history"), UnreadGap())

    def test_opening_any_other_room_loads_nothing_it_counts(self):
        self.assertEqual(self.gap(("tested_open", "x")), UnreadGap())

    def test_only_a_thread_reply_is_noted_as_one(self):
        facts = facts_of(
            steps_of(
                ("peer_message", "a"),
                ("peer_thread", "t"),
                ("peer_redact", "r", ("target", "a")),
                ("peer_redact", "s", ("target", "t")),
            )
        )
        self.assertTrue(facts.is_redacted_thread_reply("7", "room", "t"))
        self.assertFalse(facts.is_redacted_thread_reply("7", "room", "a"))


class UnreadGaps(unittest.TestCase):
    """Against the allowlist in use, so that a broad entry can't creep back."""

    def counts(self, room: str, count: int, mentions: int = 0) -> dict:
        return {
            "blocked": None,
            "steps": {},
            "surfaces": {},
            "barriers": {
                "0": {
                    "rooms": {
                        f"room:{room}": {"unreadCount": count, "unreadMentionsCount": mentions}
                    }
                }
            },
        }

    def unexplained(self, left: dict, right: dict, facts: WorkloadFacts) -> list[str]:
        verdict = judge(left, right, load_allowlist(ALLOWLIST), facts=facts)
        return [difference.path for difference in verdict.unexplained]

    def gaps(self, **rooms: UnreadGap) -> WorkloadFacts:
        return WorkloadFacts(unread_gaps={"0": rooms})

    def test_the_gap_the_workload_says(self):
        facts = self.gaps(quiet=UnreadGap(2))
        self.assertEqual(
            self.unexplained(self.counts("quiet", 5), self.counts("quiet", 3), facts), []
        )

    def test_a_missed_message_where_nothing_was_taken_back(self):
        self.assertEqual(
            self.unexplained(self.counts("quiet", 1), self.counts("quiet", 0), self.gaps()),
            ["barriers/0/rooms/room:quiet/unreadCount"],
        )

    def test_a_missed_message_on_top_of_one_taken_back(self):
        facts = self.gaps(quiet=UnreadGap(1))
        self.assertTrue(
            self.unexplained(self.counts("quiet", 2), self.counts("quiet", 0), facts)
        )

    def test_a_message_taken_back_in_another_room(self):
        facts = self.gaps(other=UnreadGap(1))
        self.assertTrue(
            self.unexplained(self.counts("quiet", 1), self.counts("quiet", 0), facts)
        )

    def test_a_message_taken_back_after_that_barrier(self):
        facts = WorkloadFacts(unread_gaps={"1": {"quiet": UnreadGap(1)}})
        self.assertTrue(
            self.unexplained(self.counts("quiet", 1), self.counts("quiet", 0), facts)
        )

    def test_the_new_stack_counting_more_is_not_the_gap(self):
        facts = self.gaps(quiet=UnreadGap(1))
        self.assertTrue(
            self.unexplained(self.counts("quiet", 0), self.counts("quiet", 1), facts)
        )

    def facts_of_a_receipt_before_the_newest(self) -> WorkloadFacts:
        """A reply after the receipt's event, taken back, and a message after
        it: the baseline counts both, a right stack only the message."""
        steps = [
            {"op": "peer_message", "room": "quiet", "label": "m"},
            {"op": "peer_thread", "room": "quiet", "label": "t", "target": "m"},
            {"op": "peer_redact", "room": "quiet", "label": "r", "target": "t"},
            {"op": "elsewhere_read", "room": "quiet", "target": "m", "thread": "main"},
            {"op": "peer_message", "room": "quiet", "label": "l"},
            {"op": "barrier", "index": 0},
        ]
        return facts_of(steps)

    def test_what_a_receipt_left_unread_is_the_gap(self):
        facts = self.facts_of_a_receipt_before_the_newest()
        self.assertEqual(
            self.unexplained(self.counts("quiet", 2), self.counts("quiet", 1), facts), []
        )

    def test_a_receipt_taken_for_reading_everything_is_a_difference(self):
        facts = self.facts_of_a_receipt_before_the_newest()
        self.assertEqual(
            self.unexplained(self.counts("quiet", 2), self.counts("quiet", 0), facts),
            ["barriers/0/rooms/room:quiet/unreadCount"],
        )

    def test_a_mention_is_never_a_gap(self):
        facts = self.gaps(quiet=UnreadGap(1))
        self.assertEqual(
            self.unexplained(self.counts("quiet", 1, 1), self.counts("quiet", 0, 0), facts),
            ["barriers/0/rooms/room:quiet/unreadMentionsCount"],
        )

    def test_a_fact_is_one_that_is_known(self):
        with self.assertRaises(BadAllowlist):
            FactAllowance("barriers/*/rooms/*/unreadCount", "somethingElse", "w")

    def test_a_count_outside_a_barrier_explains_nothing(self):
        entry = FactAllowance("surfaces/*/unreadCount", "unreadMessages", "w")
        found = Difference("surfaces/x/unreadCount", 1, 0)
        self.assertFalse(entry.explains(found, self.gaps(x=UnreadGap(1))))


class Receipts(unittest.TestCase):
    def receipts(self, *receipts: dict) -> list[dict]:
        snapshot = {"items": [item("$a") | {"readReceipts": list(receipts)}]}
        (shown,) = normalize_timeline(snapshot, Labels())["items"].values()
        return shown["readReceipts"]

    def test_their_order_is_not_compared(self):
        one = {"userId": "a", "timestamp": 5}
        other = {"userId": "b", "timestamp": 9}
        self.assertEqual(self.receipts(one, other), self.receipts(other, one))

    def test_a_reader_without_a_time_differs(self):
        self.assertNotEqual(
            self.receipts({"userId": "a", "timestamp": 5}),
            self.receipts({"userId": "a", "timestamp": None}),
        )


class RequiredSurfaces(unittest.TestCase):
    def uncovered(self) -> dict:
        run = finished_run()
        run["surfaces"]["media"] = {"state": UNCOVERED, "why": "send_image is not ported"}
        return run

    def test_a_finished_run_has_no_gaps(self):
        self.assertEqual(gaps(finished_run()), [])

    def test_two_finished_runs_agree(self):
        self.assertEqual(quietly(finished_run(), finished_run()), AGREEMENT)

    def test_an_uncovered_surface_is_a_gap_and_says_why(self):
        (gap,) = gaps(self.uncovered())
        self.assertIn("send_image", gap)

    def test_a_surface_not_reached_is_a_gap(self):
        self.assertEqual(len(gaps(finished_run(surfaces={}))), len(REQUIRED_SURFACES))

    def test_an_uncovered_surface_on_either_side_is_no_pass(self):
        self.assertEqual(quietly(finished_run(), self.uncovered()), UNFINISHED)
        self.assertEqual(quietly(self.uncovered(), finished_run()), UNFINISHED)

    def test_agreeing_on_having_done_nothing_is_no_pass(self):
        self.assertEqual(quietly(self.uncovered(), self.uncovered()), UNFINISHED)

    def test_a_step_that_is_not_ported_is_a_gap(self):
        steps = {"3": {"op": "tested_send", "error": "notPorted"}}
        self.assertEqual(quietly(finished_run(steps=steps), finished_run(steps=steps)), UNFINISHED)

    def test_a_blocked_run_is_unfinished(self):
        self.assertEqual(quietly(finished_run(blocked="x"), finished_run()), UNFINISHED)

    def test_a_different_export_is_a_difference(self):
        other = finished_run()
        other["surfaces"]["media"]["export"]["x"] = 2
        self.assertEqual(quietly(finished_run(), other), UNEXPLAINED)

    def test_the_image_is_the_same_in_every_run(self):
        self.assertEqual(tiny_png(1), tiny_png(1))
        self.assertNotEqual(tiny_png(1), tiny_png(2))


class SurfaceSteps(unittest.TestCase):
    def test_every_required_surface_is_a_method_of_the_surfaces(self):
        self.assertEqual(set(STEPS), set(REQUIRED_SURFACES))
        for name, step in STEPS.items():
            self.assertIs(vars(Surfaces).get(step.__name__), step, name)


def counts(unread: int, mentions: int) -> dict:
    return {
        "unreadCount": unread,
        "unreadMentionsCount": mentions,
        "notificationMode": "mentionsOnly",
    }


class KeywordCounts(unittest.TestCase):
    def test_only_the_message_with_the_keyword_adds(self):
        added = keyword_counts(counts(2, 1), counts(2, 1), counts(3, 2))
        self.assertEqual(added["plain"], {"unreadCount": 0, "unreadMentionsCount": 0})
        self.assertEqual(added["keyword"], {"unreadCount": 1, "unreadMentionsCount": 1})

    def test_a_plain_message_that_counts_is_wrong(self):
        with self.assertRaises(WrongCounts):
            keyword_counts(counts(0, 0), counts(1, 0), counts(2, 1))

    def test_a_keyword_that_does_not_count_is_wrong(self):
        with self.assertRaises(WrongCounts):
            keyword_counts(counts(0, 0), counts(0, 0), counts(0, 0))


class RulesAccount:
    """The account and the client showing it: a room is muted while its override
    exists, and every change and every wait lands in `log`, in order."""

    def __init__(self, mode: str):
        self.usual_mode = mode
        self.mode = mode
        self.log: list = []

    def call(self, method: str, path: str, body: dict | None = None) -> None:
        self.log.append((method, path))
        if "/override/" in path:
            self.mode = "mute" if method == "PUT" else self.usual_mode

    def command(self, name: str, args: dict | None = None) -> list[dict]:
        return [{"id": "room", "notificationMode": self.mode}]

    def until(self, check, what: str) -> dict:
        found = check()
        self.log.append(found["notificationMode"])
        return found


class KeywordBarrier(unittest.TestCase):
    def test_the_rules_are_shown_committed_before_the_room_is_used(self):
        account = RulesAccount("mentionsOnly")
        run = SimpleNamespace(users={TESTED: account}, client=account)

        row = Surfaces(run, account).await_keyword_rule("room", "mentionsOnly")

        mute = "/pushrules/global/override/room"
        self.assertEqual(
            account.log,
            [
                ("PUT", "/pushrules/global/content/comet"),
                ("PUT", mute),
                "mute",
                ("DELETE", mute),
                "mentionsOnly",
            ],
        )
        self.assertEqual(row["notificationMode"], "mentionsOnly")


class ServerEntries(unittest.TestCase):
    PATH = "barriers/1/timelines/a/items/a.1/threadSummary/latestReply/eventId"

    def entry(self, **fields: object) -> Allowance:
        return Allowance(
            path="barriers/*/timelines/*/items/*/threadSummary/latestReply/eventId",
            why="Bundled without an ID.",
            **{"left": MISSING, "right": "*", "server": "continuwuity", **fields},
        )

    def runs(self, server: str, reply: object = "a.2") -> tuple[dict, dict]:
        def run(summary: dict) -> dict:
            items = {"a.1": {"threadSummary": summary}}
            timeline = {"order": ["a.1"], "readMarkerIndex": None, "items": items}
            return {
                "server": server,
                "blocked": None,
                "steps": {},
                "barriers": {"1": {"timelines": {"a": timeline}}},
                "surfaces": {},
            }

        return run({"numReplies": 1}), run({"numReplies": 1, "latestReply": {"eventId": reply}})

    def test_it_explains_any_value_on_its_server(self) -> None:
        left, right = self.runs("continuwuity")
        entry = self.entry()
        verdict = judge(left, right, [entry])
        self.assertEqual(verdict.unexplained, [])
        self.assertEqual(entry.used, 1)

    def test_it_explains_nothing_on_another_server_and_is_not_stale_there(self) -> None:
        left, right = self.runs("synapse")
        verdict = judge(left, right, [self.entry()])
        self.assertEqual([found.path for found in verdict.unexplained], [self.PATH])
        self.assertEqual(verdict.stale, [])

    def test_it_explains_nothing_between_two_servers(self) -> None:
        left, _ = self.runs("continuwuity")
        _, right = self.runs("synapse")
        self.assertEqual(len(judge(left, right, [self.entry()]).unexplained), 1)

    def test_the_side_left_without_has_to_be_the_left(self) -> None:
        right, left = self.runs("continuwuity")
        self.assertEqual(len(judge(left, right, [self.entry()]).unexplained), 1)

    def test_any_value_takes_a_server(self) -> None:
        with self.assertRaises(BadAllowlist):
            self.entry(server=None)


class NamingTheUser(unittest.TestCase):
    def test_only_the_selector_changes(self) -> None:
        body = json.dumps({"required_state": [["m.room.member", "$ME"], ["m.room.member", "$LAZY"]]})
        named = json.loads(with_user_named(body.encode(), "@tested:localhost"))
        self.assertEqual(
            named["required_state"],
            [["m.room.member", "@tested:localhost"], ["m.room.member", "$LAZY"]],
        )

    def test_servers_that_expand_it_are_left_to_do_so(self) -> None:
        self.assertTrue(Synapse.expands_me)
        self.assertFalse(Continuwuity.expands_me)


class AllowlistEntries(unittest.TestCase):
    def entry(self, left=1, right=0) -> Allowance:
        return Allowance("barriers/*/rooms/*/unreadCount", "why", left, right)

    def difference(self, path="barriers/0/rooms/room:a/unreadCount", left=1, right=0):
        return Difference(path, left, right)

    def test_a_wildcard_matches_one_segment(self):
        self.assertTrue(self.entry().explains(self.difference(), NO_FACTS))

    def test_a_wildcard_does_not_span_segments(self):
        deeper = self.difference("barriers/0/rooms/room:a/extra/unreadCount")
        self.assertFalse(self.entry().explains(deeper, NO_FACTS))

    def test_a_wildcard_does_not_match_nothing(self):
        self.assertFalse(self.entry().explains(self.difference("barriers/0/rooms/unreadCount"), NO_FACTS))

    def test_another_field_is_not_explained(self):
        other = self.difference("barriers/0/rooms/room:a/unreadMentionsCount")
        self.assertFalse(self.entry().explains(other, NO_FACTS))

    def test_other_left_value_is_not_explained(self):
        self.assertFalse(self.entry().explains(self.difference(left=2), NO_FACTS))

    def test_other_right_value_is_not_explained(self):
        self.assertFalse(self.entry().explains(self.difference(right=1), NO_FACTS))

    def test_a_field_only_one_side_has(self):
        entry = self.entry(right=MISSING)
        self.assertTrue(entry.explains(self.difference(right=MISSING), NO_FACTS))

    def test_null_has_a_spelling(self):
        entry = self.entry(left=NULL)
        self.assertTrue(entry.explains(self.difference(left=None), NO_FACTS))

    def test_a_slash_in_a_key_stays_inside_its_segment(self):
        left = {"barriers": {"a/b": {"unreadCount": 1}}}
        right = {"barriers": {"a/b": {"unreadCount": 0}}}
        (found,) = differences(left, right)
        self.assertTrue(Allowance("barriers/*/unreadCount", "why", 1, 0).explains(found, NO_FACTS))

    def test_broad_paths_are_refused(self):
        for path in (
            "*",
            "**",
            "barriers",
            "barriers/*",
            "barriers/**",
            "barriers/**/unreadCount",
            "*/0/unreadCount",
            "barriers/1*/unreadCount",
            "barriers/?/unreadCount",
            "barriers/[01]/unreadCount",
            "barriers//unreadCount",
            "elsewhere/0/unreadCount",
        ):
            with self.subTest(path), self.assertRaises(BadAllowlist):
                Allowance(path, "why", 1, 0)

    def test_an_entry_needs_every_key(self):
        complete = {"path": '"barriers/*/x"', "why": '"because"', "left": "1", "right": "0"}
        for key in complete:
            rest = {name: value for name, value in complete.items() if name != key}
            toml = "[[allow]]\n" + "".join(f"{k} = {v}\n" for k, v in rest.items())
            with self.subTest(key), self.assertRaises(BadAllowlist):
                entries_of(toml)

    def test_a_blank_explanation_is_an_error(self):
        with self.assertRaises(BadAllowlist):
            entries_of('[[allow]]\npath = "barriers/*/x"\nleft = 1\nright = 0\nwhy = " "\n')

    def test_unknown_keys_are_an_error(self):
        toml = '[[allow]]\npath = "barriers/*/x"\nleft = 1\nright = 0\nwhy = "w"\nbroad = true\n'
        with self.assertRaises(BadAllowlist):
            entries_of(toml)

    def test_a_complete_entry_loads(self):
        toml = '[[allow]]\npath = "barriers/*/x"\nleft = 1\nright = 0\nwhy = "w"\n'
        self.assertEqual(len(entries_of(toml)), 1)

    def test_the_checked_in_allowlist_loads(self):
        load_allowlist(Path(__file__).resolve().parents[1] / "allowlist.toml")


class CommandsOfABuild:
    """A client that answers the commands a build has, and `notPorted` to the
    rest, as the headless client does."""

    def __init__(self, known: set[str], failing: dict[str, str] | None = None):
        self.known = known
        self.failing = failing or {}
        self.sent: list[tuple[str, dict]] = []

    def command(self, cmd: str, args: dict | None = None, account: str | None = None):
        self.sent.append((cmd, args or {}))
        if cmd in self.failing:
            raise CommandFailed(cmd, self.failing[cmd], "")
        if cmd not in self.known:
            raise CommandFailed(cmd, NOT_PORTED, f"Command {cmd} is not ported")
        return None


class Pinning(unittest.TestCase):
    def test_a_build_with_priorities_sets_one(self):
        client = CommandsOfABuild({"set_room_priority"})
        pin_room(client, "!r", True)
        pin_room(client, "!r", False)
        self.assertEqual(
            client.sent,
            [
                ("set_room_priority", {"roomId": "!r", "priority": "favourite"}),
                ("set_room_priority", {"roomId": "!r", "priority": "normal"}),
            ],
        )

    def test_an_older_build_pins_as_it_did(self):
        client = CommandsOfABuild({OLDER_BUILDS_PIN})
        pin_room(client, "!r", True)
        self.assertEqual(client.sent[-1], (OLDER_BUILDS_PIN, {"roomId": "!r", "isPinned": True}))

    def test_any_other_failure_stays_a_failure(self):
        client = CommandsOfABuild({"set_room_priority"}, {"set_room_priority": "network"})
        with self.assertRaises(CommandFailed):
            pin_room(client, "!r", True)
        self.assertEqual([cmd for cmd, _ in client.sent], ["set_room_priority"])


class CommandSurface(unittest.TestCase):
    """A command this build no longer has fails a run only once it gets there,
    so the names the tool sends are checked against the surface up front."""

    def test_the_tool_sends_only_commands_this_build_has(self):
        root = Path(__file__).resolve().parents[3]
        table = (root / "native/hub/src/ffi/commands/table.rs").read_text()
        commands = set(re.findall(r"^ {8}(\w+)\(\w*\)(?: -> [^;]+)?;$", table, re.MULTILINE))
        self.assertIn("timeline_open", commands)
        protocol = (root / "native/headless/PROTOCOL.md").read_text()
        process_commands = set(re.findall(r"^\| `(\w+)` \|", protocol, re.MULTILINE))
        known = commands | process_commands
        tool = Path(__file__).resolve().parents[1]
        sent = {
            (path.name, name)
            for path in tool.rglob("*.py")
            if "tests" not in path.parts
            for name in re.findall(r"\.command\(\s*\"(\w+)\"", path.read_text())
        }
        self.assertTrue(sent)
        self.assertEqual({entry for entry in sent if entry[1] not in known}, set())


if __name__ == "__main__":
    unittest.main()
