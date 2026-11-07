"""Run with `python3 -m unittest discover tool/crash-matrix/tests`."""

import sqlite3
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from crash_matrix import (  # noqa: E402
    ALL_HELD,
    NOT_COVERED,
    SOME_VIOLATED,
    cases_of,
    only_case,
    summarize,
    verdict,
)
from server_trouble import not_once  # noqa: E402
from scenario import (  # noqa: E402
    FRESH,
    HELD,
    INVARIANTS,
    NOT_APPLICABLE,
    NOT_PORTED,
    RESTORED,
    UNCOVERED,
    UNFINISHED,
    VIOLATED,
    Case,
    CommandFailed,
    Outcome,
    reads_pending_in,
    Stalled,
    run_case,
)


def outcome(state: str = HELD, fired: bool = True) -> Outcome:
    return Outcome("p", 1, RESTORED, fired=fired, invariants=dict.fromkeys(INVARIANTS, state))


def one_left(state: str) -> Outcome:
    """A case among many that held, except for one invariant."""
    case = outcome()
    case.invariants["toDevice"] = state
    return case


def judged(dry: Outcome, outcomes: list[Outcome], declared=("p",)) -> int:
    passings = {FRESH: Counter(), RESTORED: Counter(p=1)}
    return verdict(summarize(dry, outcomes, passings, list(declared)))


class Reads(unittest.TestCase):
    ROOM = "!later:s"

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        native = self.directory / "a" / "accounts" / "k" / "native"
        native.mkdir(parents=True)
        self.database = native / "meteor.sqlite3"
        self.store = sqlite3.connect(self.database)
        self.addCleanup(self.store.close)
        self.store.execute("PRAGMA journal_mode=WAL")
        self.store.execute("CREATE TABLE pending_reads(room_id TEXT)")
        self.store.execute("CREATE TABLE pending_read_progress(room_id TEXT)")
        self.store.commit()

    def store_read(self):
        self.store.execute("INSERT INTO pending_reads VALUES (?)", (self.ROOM,))
        self.store.commit()

    def case(self, *, on_server=False) -> Case:
        """A case with `mark_room_as_read` asked, and cut off."""
        case = Case.__new__(Case)
        case.outcome = Outcome("store.commit.after", 1)
        case.directory = self.directory
        case.rooms = {"later": self.ROOM, "secret": "!secret:s"}
        case.reads_asked = {"mark_room_as_read"}
        case.reads_answered = set()
        case.reads_stored = set()
        accepted = [f"/rooms/{self.ROOM}/receipt/m.read/$e"] if on_server else []
        case.proxy = SimpleNamespace(reads_accepted=accepted)
        case.a = SimpleNamespace(until=lambda reached, _: self.assertTrue(reached()))
        return case

    def test_a_row_of_a_commit_nobody_was_told_of_is_found(self):
        self.store_read()
        self.assertEqual(reads_pending_in(self.database), {("pending_reads", self.ROOM)})

    def test_a_store_that_is_not_there_holds_nothing(self):
        self.assertEqual(reads_pending_in(None), set())
        self.assertEqual(reads_pending_in(self.directory / "gone"), set())

    def test_a_read_in_the_store_at_the_crash_is_owed_to_the_server(self):
        self.store_read()
        case = self.case()
        self.assertEqual(case.reads_on_disk(), {"mark_room_as_read"})

    def test_a_store_cut_off_before_its_tables_is_not_looked_into(self):
        self.store.execute("DROP TABLE pending_reads")
        self.store.commit()
        case = self.case()
        case.reads_asked = set()
        self.assertEqual(case.reads_on_disk(), set())

    def test_a_stored_read_dropped_by_the_restart_is_a_violation(self):
        case = self.case()
        case.reads_stored = {"mark_room_as_read"}
        case.check_reads()
        self.assertEqual(case.outcome.invariants["reads"], VIOLATED)
        self.assertIn("dropped", case.outcome.details["reads"])

    def test_a_stored_read_that_went_out_after_the_restart_held(self):
        case = self.case(on_server=True)
        case.reads_stored = {"mark_room_as_read"}
        case.check_reads()
        self.assertEqual(case.outcome.invariants["reads"], HELD)

    def test_a_read_cut_off_before_its_commit_is_owed_nothing(self):
        case = self.case()
        case.check_reads()
        self.assertNotIn("reads", case.outcome.invariants)

    def test_a_read_still_waiting_in_the_store_is_waited_for(self):
        self.store_read()
        case = self.case()
        self.assertFalse(case.read_is_settled("mark_room_as_read"))


class ServerTrouble(unittest.TestCase):
    SENT = ["through 500", "the answer got lost"]

    def test_once_each_is_fine(self):
        self.assertEqual(not_once(Counter(self.SENT), self.SENT), {})

    def test_a_retry_under_a_new_transaction_shows_as_a_second_message(self):
        seen = Counter(self.SENT) + Counter(["the answer got lost"])
        self.assertEqual(not_once(seen, self.SENT), {"the answer got lost": 2})

    def test_a_message_that_never_arrived_shows_too(self):
        seen = Counter(["through 500"])
        self.assertEqual(not_once(seen, self.SENT), {"the answer got lost": 0})


class Enumeration(unittest.TestCase):
    def test_every_passing_of_every_point_in_every_phase_is_a_case(self):
        passings = {FRESH: Counter(b=1), RESTORED: Counter(b=1, a=2)}
        self.assertEqual(
            cases_of(passings),
            [(FRESH, "b", 1), (RESTORED, "a", 1), (RESTORED, "a", 2), (RESTORED, "b", 1)],
        )

    def test_a_case_can_be_named_on_the_command_line(self):
        self.assertEqual(only_case("store.commit:3@restored"), (RESTORED, "store.commit", 3))

    def test_a_case_of_an_unknown_phase_is_refused(self):
        with self.assertRaises(SystemExit):
            only_case("store.commit:3@later")


class Verdict(unittest.TestCase):
    def test_all_held(self):
        self.assertEqual(judged(outcome(), [outcome()]), ALL_HELD)

    def test_not_applicable_is_no_gap_while_others_held_the_invariant(self):
        self.assertEqual(judged(outcome(), [outcome(), one_left(NOT_APPLICABLE)]), ALL_HELD)

    def test_one_violation_fails_the_matrix(self):
        self.assertEqual(judged(outcome(), [outcome(), outcome(VIOLATED)]), SOME_VIOLATED)

    def test_a_violation_outweighs_an_open_case(self):
        cases = [outcome(VIOLATED), one_left(UNFINISHED)]
        self.assertEqual(judged(outcome(), cases), SOME_VIOLATED)

    def test_uncovered_is_not_a_pass(self):
        self.assertEqual(judged(outcome(UNCOVERED), [outcome(UNCOVERED)]), NOT_COVERED)

    def test_one_uncovered_case_keeps_the_others_from_passing(self):
        cases = [outcome(), outcome(), one_left(UNCOVERED)]
        self.assertEqual(judged(outcome(), cases), NOT_COVERED)

    def test_an_uncovered_dry_run_keeps_the_cases_from_passing(self):
        self.assertEqual(judged(one_left(UNCOVERED), [outcome()]), NOT_COVERED)

    def test_a_stalled_case_is_unfinished_and_not_violated(self):
        cases = [outcome(), one_left(UNFINISHED)]
        self.assertEqual(judged(outcome(), cases), NOT_COVERED)

    def test_a_case_that_never_fired_is_not_a_pass(self):
        self.assertEqual(judged(outcome(), [outcome(), outcome(fired=False)]), NOT_COVERED)

    def test_a_declared_point_the_workload_misses_is_not_a_pass(self):
        self.assertEqual(judged(outcome(), [outcome()], declared=("p", "q")), NOT_COVERED)

    def test_nothing_fired_is_not_a_pass(self):
        self.assertEqual(judged(outcome(), []), NOT_COVERED)

    def test_an_invariant_no_case_held_is_not_a_pass(self):
        cases = [one_left(NOT_APPLICABLE)]
        self.assertEqual(judged(one_left(NOT_APPLICABLE), cases), NOT_COVERED)


class Ending(unittest.TestCase):
    """What the end of a case says, whatever the case did up to there."""

    def ended_by(self, failure: Exception) -> Outcome:
        class Ended:
            outcome = Outcome("p", 1, RESTORED)

            def run(self) -> None:
                raise failure

            def close(self) -> None:
                pass

        return run_case(Ended())

    def test_the_watchdog_leaves_a_case_unfinished(self):
        ended = self.ended_by(Stalled("waiting for a key"))
        self.assertEqual(set(ended.invariants.values()), {UNFINISHED})

    def test_a_command_that_is_not_ported_leaves_a_case_uncovered(self):
        ended = self.ended_by(CommandFailed("login", NOT_PORTED, "later"))
        self.assertEqual(set(ended.invariants.values()), {UNCOVERED})

    def test_any_other_failed_command_is_a_violation(self):
        ended = self.ended_by(CommandFailed("login", "internal", "no"))
        self.assertEqual(set(ended.invariants.values()), {VIOLATED})

    def test_the_watchdog_leaves_what_was_already_found_out(self):
        class Ended:
            outcome = Outcome("p", 1, RESTORED, invariants={"messages": VIOLATED})

            def run(self) -> None:
                raise Stalled("waiting for a key")

            def close(self) -> None:
                pass

        self.assertEqual(run_case(Ended()).invariants["messages"], VIOLATED)


class Recording(unittest.TestCase):
    def test_a_violation_is_not_overwritten(self):
        result = Outcome("p", 1, RESTORED)
        result.record("messages", VIOLATED, "lost")
        result.record("messages", HELD)
        self.assertEqual(result.invariants["messages"], VIOLATED)
        self.assertEqual(result.details["messages"], "lost")


if __name__ == "__main__":
    unittest.main()
