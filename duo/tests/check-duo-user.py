#!/usr/bin/env python3
"""Asks Duo what it knows about a username, WITHOUT sending a push.

Uses the Auth API application's keys from .env (DUO_AUTH_IKEY, DUO_AUTH_SKEY,
DUO_AUTH_API_HOST, falling back to DUO_API_HOST) and Duo's /auth/v2/preauth.
Use it when the Duo prompt says "Access denied" or the user isn't recognised.

  ./duo/tests/check-duo-user.py netops-admin-user alfsando@cisco.com

WARNING: Duo logs every probe as an authentication attempt in the Authentication
Log (a denied one when the application refuses the user), and its risk-based
policy can treat the call as a new, unknown device and "step up" the real user
for their next logins. Run it only for users you can afford to clear a step-up
for, and not repeatedly. Prefer a throwaway Duo user.

What the answer means:
  auth     the user exists, can log in, and has these devices -> ready
  enroll   Duo doesn't know the user (or it has no device) and would ask them
           to enrol -> create the Duo user with this exact username, add a phone
  allow    the user is in bypass mode (no prompt)  -> not what you want here
  deny     this application refuses the user. Read the message: "Application
           does not allow any users" = the application's Authorized groups
           policy is on but no group is selected; otherwise the user is
           disabled / locked out or not in an authorized group. Fix it in the
           Duo Admin Panel.

The Web SDK application (the login) has its own policy, separate from the Auth
API application checked here, so a user can pass here and still be denied there:
check both applications' Policy and Permitted groups.
"""
import base64, email.utils, hashlib, hmac, json, os, sys, urllib.error, urllib.parse, urllib.request

root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
env = {}
try:
    for line in open(os.path.join(root, ".env")):
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.rstrip("\n").split("=", 1)
            env[k] = v
except FileNotFoundError:
    sys.exit(".env not found")
env.update({k: v for k, v in os.environ.items() if k.startswith("DUO_")})

host = (env.get("DUO_AUTH_API_HOST") or env.get("DUO_API_HOST") or "").replace("https://", "").strip("/")
ikey, skey = env.get("DUO_AUTH_IKEY", ""), env.get("DUO_AUTH_SKEY", "")
if not (host and ikey and skey):
    sys.exit("Set DUO_AUTH_IKEY, DUO_AUTH_SKEY and DUO_AUTH_API_HOST (or DUO_API_HOST) in .env")
if len(sys.argv) < 2:
    sys.exit(__doc__)


def call(path, params):
    date = email.utils.formatdate()
    body = urllib.parse.urlencode(sorted(params.items()), quote_via=urllib.parse.quote, safe="~")
    canon = "\n".join([date, "POST", host.lower(), path, body])
    sig = hmac.new(skey.encode(), canon.encode(), hashlib.sha512).hexdigest()
    req = urllib.request.Request(
        f"https://{host}{path}", data=body.encode(), method="POST",
        headers={"Date": date, "Authorization": "Basic " + base64.b64encode(f"{ikey}:{sig}".encode()).decode(),
                 "Content-Type": "application/x-www-form-urlencoded"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return {**json.loads(e.read() or b"{}"), "_http": e.code}


chk = call("/auth/v2/check", {})
if chk.get("stat") != "OK":
    sys.exit(f"Duo rejected the Auth API keys: {chk.get('message')} ({chk.get('message_detail')}). Check DUO_AUTH_IKEY/SKEY/host.")
print(f"Duo Auth API at {host}: keys accepted\n")

for user in sys.argv[1:]:
    r = call("/auth/v2/preauth", {"username": user})
    resp = r.get("response", {})
    if r.get("stat") != "OK":
        print(f"{user}: error {r.get('message')} ({r.get('message_detail')})")
        continue
    devices = [f"{d.get('type')} {d.get('display_name', '')} [{', '.join(d.get('capabilities', []))}]".strip()
               for d in resp.get("devices", [])]
    print(f"{user}\n  result : {resp.get('result')}\n  message: {resp.get('status_msg')}")
    if devices:
        print("  devices: " + "; ".join(devices))
