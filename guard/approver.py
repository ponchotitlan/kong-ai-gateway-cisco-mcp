"""Gets a human's approval for a tool call through a Duo push (or a mock, for tests).

Every failure ends as a refusal: the caller only forwards on result == "allow".
"""
import asyncio
import os
import time
import urllib.parse
from dataclasses import dataclass


@dataclass(frozen=True)
class Decision:
    result: str          # allow | deny | timeout | unavailable
    reason: str = ""
    txid: str | None = None


class Approver:
    mode = "none"

    async def approve(self, user: str, fields: dict[str, str], push_type: str, timeout: float) -> Decision:
        raise NotImplementedError


def interpret_status(status: dict) -> tuple[str | None, str]:
    """Reads Duo's /auth/v2/auth_status answer. Returns (outcome, message).

    outcome is "allow", "deny", "timeout", or None while Duo is still waiting.
    The real answers look like (captured from Duo):
        {'waiting': True,  'success': False, 'status': 'pushed', 'status_msg': 'Pushed a login request to your phone...'}
        {'waiting': False, 'success': True,  'status': 'allow',  'status_msg': 'Success. Logging you in...'}
    The synchronous /auth endpoint instead answers {'result': 'allow'|'deny', 'status': ...}.
    Anything not clearly "allow" once Duo has stopped waiting is a refusal, and an
    answer in an unknown shape just keeps waiting until the deadline: never an approval.
    """
    msg = str(status.get("status_msg", ""))
    outcome = status.get("status")
    result = status.get("result")
    if result == "allow" or (status.get("waiting") is False and status.get("success") is True and outcome == "allow"):
        return "allow", msg
    if result == "deny" or status.get("waiting") is False:
        return ("timeout" if outcome == "timeout" else "deny"), msg
    return None, msg


class UnconfiguredApprover(Approver):
    """Gated tools are refused until Duo is configured: never fail open."""
    mode = "unconfigured"

    def __init__(self, why: str):
        self.why = why

    async def approve(self, user, fields, push_type, timeout):
        return Decision("unavailable", self.why)


class MockApprover(Approver):
    """For tests and demos without a phone. DUO_MOCK_RESULT=allow|deny|timeout|down."""
    mode = "mock"

    def __init__(self, result: str, delay: float):
        if result not in ("allow", "deny", "timeout", "down"):
            raise SystemExit("DUO_MOCK_RESULT must be allow, deny, timeout or down")
        self.result, self.delay = result, delay

    async def approve(self, user, fields, push_type, timeout):
        await asyncio.sleep(self.delay)
        if self.result == "allow":
            return Decision("allow", "mock approval", "mock-txid")
        if self.result == "deny":
            return Decision("deny", "mock denial", "mock-txid")
        if self.result == "timeout":
            return Decision("timeout", "mock: nobody answered")
        return Decision("unavailable", "mock: Duo is down")


class DuoApprover(Approver):
    """Duo Auth API push (/auth/v2/auth, asynchronous, then wait for the answer)."""
    mode = "duo"

    def __init__(self, ikey: str, skey: str, host: str, ca_file: str | None):
        import duo_client  # imported here so mock mode needs no Duo library work
        self._duo_client = duo_client
        self._ikey, self._skey, self._host, self._ca_file = ikey, skey, host, ca_file

    def _auth(self, timeout: float):
        kwargs = {"ca_certs": self._ca_file} if self._ca_file else {}
        return self._duo_client.Auth(self._ikey, self._skey, self._host, timeout=timeout, **kwargs)

    async def approve(self, user, fields, push_type, timeout):
        deadline = time.monotonic() + timeout
        auth = self._auth(timeout + 5)
        try:
            started = await asyncio.wait_for(asyncio.to_thread(
                auth.auth, factor="push", username=user, device="auto", async_txn=True,
                type=push_type, display_username=user,
                pushinfo=urllib.parse.urlencode(fields)), 15)
        except asyncio.TimeoutError:
            return Decision("unavailable", "Duo did not answer in time")
        except Exception as exc:  # duo_client raises plain RuntimeError/ApiError subclasses
            return Decision("unavailable", f"Duo could not send a push to {user}: {_short(exc)}")
        txid = started.get("txid")
        if not txid:
            return Decision("unavailable", "Duo did not start a push")
        last = "no status yet"
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return Decision("timeout", f"no answer in time (Duo's last status: {last})", txid)
            try:
                status = await asyncio.wait_for(asyncio.to_thread(auth.auth_status, txid), remaining)
            except asyncio.TimeoutError:
                return Decision("timeout", f"no answer in time (Duo's last status: {last})", txid)
            except Exception as exc:
                return Decision("unavailable", f"Duo status check failed: {_short(exc)}", txid)
            last = str(status.get("status", "?"))
            outcome, message = interpret_status(status)
            if outcome is not None:
                return Decision(outcome, message, txid)
            await asyncio.sleep(0.5)


def _short(exc: Exception) -> str:
    return f"{type(exc).__name__}: {str(exc)[:160]}"


def build_approver() -> Approver:
    mode = os.environ.get("DUO_MODE", "real").strip().lower()
    if mode == "mock":
        return MockApprover(os.environ.get("DUO_MOCK_RESULT", "allow"), float(os.environ.get("DUO_MOCK_DELAY", "0.2")))
    host = (os.environ.get("DUO_AUTH_API_HOST") or os.environ.get("DUO_API_HOST") or "").replace("https://", "").strip("/")
    ikey, skey = os.environ.get("DUO_AUTH_IKEY", "").strip(), os.environ.get("DUO_AUTH_SKEY", "").strip()
    if not (host and ikey and skey):
        return UnconfiguredApprover("Duo approval is not configured on the guard (DUO_AUTH_IKEY, DUO_AUTH_SKEY, DUO_AUTH_API_HOST)")
    return DuoApprover(ikey, skey, host, os.environ.get("DUO_CA_FILE") or None)
