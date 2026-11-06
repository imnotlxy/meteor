"""Run with `python3 -m unittest discover tool/stack-diff/tests`."""

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from compare import (  # noqa: E402
    MISSING,
    NULL,
    Allowance,
    BadAllowlist,
    Difference,
    differences,
    gaps,
    judge,
    load_allowlist,
)
from normalize import (  # noqa: E402
    Labels,
    normalize_rooms,
    normalize_timeline,
    rank_timestamps,
    rewrite_ids,
)
from stack_diff import AGREEMENT, UNEXPLAINED, UNFINISHED, compare_results  # noqa: E402
from surfaces import (  # noqa: E402
    EXERCISED,
    REQUIRED_SURFACES,
    STEPS,
    TESTED,
    UNCOVERED,
    Surfaces,
    WrongCounts,
    keyword_counts,
    tiny_png,
)
from workload import ACTS_ON_WHAT_IS_SHOWN, generate  # noqa: E402


def run_of(unread: int) -> dict:
    barrier = {"rooms": {"room:a": {"unreadCount": unread}}}
    return {"blocked": None, "steps": 1, "barriers": {"0": barrier}, "surfaces": {}}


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


class AllowlistEntries(unittest.TestCase):
    def entry(self, left=1, right=0) -> Allowance:
        return Allowance("barriers/*/rooms/*/unreadCount", "why", left, right)

    def difference(self, path="barriers/0/rooms/room:a/unreadCount", left=1, right=0):
        return Difference(path, left, right)

    def test_a_wildcard_matches_one_segment(self):
        self.assertTrue(self.entry().explains(self.difference()))

    def test_a_wildcard_does_not_span_segments(self):
        deeper = self.difference("barriers/0/rooms/room:a/extra/unreadCount")
        self.assertFalse(self.entry().explains(deeper))

    def test_a_wildcard_does_not_match_nothing(self):
        self.assertFalse(self.entry().explains(self.difference("barriers/0/rooms/unreadCount")))

    def test_another_field_is_not_explained(self):
        other = self.difference("barriers/0/rooms/room:a/unreadMentionsCount")
        self.assertFalse(self.entry().explains(other))

    def test_other_left_value_is_not_explained(self):
        self.assertFalse(self.entry().explains(self.difference(left=2)))

    def test_other_right_value_is_not_explained(self):
        self.assertFalse(self.entry().explains(self.difference(right=1)))

    def test_a_field_only_one_side_has(self):
        entry = self.entry(right=MISSING)
        self.assertTrue(entry.explains(self.difference(right=MISSING)))

    def test_null_has_a_spelling(self):
        entry = self.entry(left=NULL)
        self.assertTrue(entry.explains(self.difference(left=None)))

    def test_a_slash_in_a_key_stays_inside_its_segment(self):
        left = {"barriers": {"a/b": {"unreadCount": 1}}}
        right = {"barriers": {"a/b": {"unreadCount": 0}}}
        (found,) = differences(left, right)
        self.assertTrue(Allowance("barriers/*/unreadCount", "why", 1, 0).explains(found))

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


if __name__ == "__main__":
    unittest.main()
