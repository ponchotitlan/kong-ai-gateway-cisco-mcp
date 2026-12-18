"""Tests for how the guard reads Duo's answers. Run: ./guard/tests/run-unit-tests.sh

The status dictionaries below are real Duo /auth/v2/auth_status answers (the
"allow" one was captured from the tenant); a mock that skips this shape is what
let a wrong field name through once, so these must stay.
"""
import asyncio
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import approver  # noqa: E402

PUSHED = {"waiting": True, "success": False, "status": "pushed", "status_msg": "Pushed a login request to your phone..."}
ALLOWED = {"waiting": False, "success": True, "status": "allow", "status_msg": "Success. Logging you in..."}
DENIED = {"waiting": False, "success": False, "status": "deny", "status_msg": "Login request denied."}
TIMED_OUT = {"waiting": False, "success": False, "status": "timeout", "status_msg": "Login timed out."}


class Interpret(unittest.TestCase):
    def test_real_allow_shape(self):
        self.assertEqual(approver.interpret_status(ALLOWED)[0], "allow")

    def test_still_waiting(self):
        self.assertIsNone(approver.interpret_status(PUSHED)[0])

    def test_denied(self):
        self.assertEqual(approver.interpret_status(DENIED)[0], "deny")

    def test_duo_side_timeout(self):
        self.assertEqual(approver.interpret_status(TIMED_OUT)[0], "timeout")

    def test_sync_auth_result_shape(self):
        self.assertEqual(approver.interpret_status({"result": "allow", "status": "allow"})[0], "allow")
        self.assertEqual(approver.interpret_status({"result": "deny", "status": "deny"})[0], "deny")

    def test_never_allows_on_an_unexpected_shape(self):
        for odd in ({}, {"foo": "bar"}, {"success": True}, {"status": "allow"}, {"waiting": False, "success": True, "status": "deny"},
                    {"waiting": True, "success": True, "status": "allow"}):
            self.assertNotEqual(approver.interpret_status(odd)[0], "allow", odd)

    def test_stopped_waiting_without_allow_is_a_refusal(self):
        self.assertEqual(approver.interpret_status({"waiting": False, "success": False, "status": "fraud"})[0], "deny")


class FakeAuth:
    """Stands in for duo_client.Auth: a push that is answered after a few polls."""
    def __init__(self, answers, start=None, fail_start=None):
        self.answers, self.polls, self._start, self._fail = list(answers), 0, ({"txid": "tx-1"} if start is None else start), fail_start

    def auth(self, **kw):
        if self._fail:
            raise self._fail
        self.kw = kw
        return self._start

    def auth_status(self, txid):
        self.polls += 1
        return self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]


def make(fake):
    a = approver.DuoApprover("ik", "sk", "api-x.duosecurity.com", None)
    a._auth = lambda timeout: fake
    return a


def run(coro):
    return asyncio.run(coro)


class DuoApproverFlow(unittest.TestCase):
    def test_approved_after_a_few_polls(self):
        fake = FakeAuth([PUSHED, PUSHED, ALLOWED])
        d = run(make(fake).approve("alice", {"Tool": "t"}, "MCP tool call", 5))
        self.assertEqual((d.result, d.txid), ("allow", "tx-1"))
        self.assertEqual(fake.kw["username"], "alice")
        self.assertTrue(fake.kw["async_txn"])
        self.assertIn("Tool=t", fake.kw["pushinfo"])

    def test_denied(self):
        self.assertEqual(run(make(FakeAuth([PUSHED, DENIED])).approve("a", {}, "x", 5)).result, "deny")

    def test_duo_reports_timeout(self):
        self.assertEqual(run(make(FakeAuth([TIMED_OUT])).approve("a", {}, "x", 5)).result, "timeout")

    def test_nobody_answers_before_our_deadline(self):
        d = run(make(FakeAuth([PUSHED])).approve("a", {}, "x", 1.2))
        self.assertEqual(d.result, "timeout")
        self.assertIn("pushed", d.reason)  # says what Duo last reported, to ease debugging

    def test_push_cannot_be_started(self):
        d = run(make(FakeAuth([ALLOWED], fail_start=RuntimeError("no devices"))).approve("a", {}, "x", 5))
        self.assertEqual(d.result, "unavailable")

    def test_no_txid_is_unavailable(self):
        self.assertEqual(run(make(FakeAuth([ALLOWED], start={})).approve("a", {}, "x", 5)).result, "unavailable")


if __name__ == "__main__":
    unittest.main()
