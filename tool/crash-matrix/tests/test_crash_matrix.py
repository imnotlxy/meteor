"""Run with `python3 -m unittest discover tool/crash-matrix/tests`."""

import sys
import unittest
from collections import Counter
from pathlib import Path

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
    CommandFailed,
    Outcome,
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
