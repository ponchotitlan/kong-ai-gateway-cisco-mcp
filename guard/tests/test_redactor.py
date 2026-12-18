import json
import unittest

import redactor as r

CONFIG = """hostname R1
enable secret 9 $9$abc123def456
enable password cisco123
username admin privilege 15 secret 9 $9$Zx8y$hash/with.chars
username bob password 7 0822455D0A16
username carol secret 0 plaintextpw
no service password-encryption
line vty 0 4
 password 7 104D000A0618
snmp-server community PUBLICSTR RO
snmp-server user u g v3 auth sha AuthKey123 priv aes 128 PrivKey456
tacacs-server host 10.1.1.1 key 7 060506324F41
radius-server key SharedSecret
crypto isakmp key MyPSK address 1.2.3.4
interface Gi1
 ip ospf authentication-key ospfpw
 ip ospf message-digest-key 1 md5 7 0A1B2C3D
key chain KC
 key 1
  key-string 7 14141B180F0B
aaa authentication login default local
crypto key generate rsa
"""
SECRETS = ["$9$abc123def456", "cisco123", "$9$Zx8y$hash/with.chars", "0822455D0A16", "plaintextpw", "104D000A0618",
           "PUBLICSTR", "AuthKey123", "PrivKey456", "060506324F41", "SharedSecret", "MyPSK", "ospfpw", "0A1B2C3D", "14141B180F0B"]


class Text(unittest.TestCase):
    def test_no_secret_survives(self):
        out = r.redact_text(CONFIG)
        for s in SECRETS:
            self.assertNotIn(s, out, s)

    def test_structure_is_kept(self):
        out = r.redact_text(CONFIG)
        self.assertIn("username admin privilege 15 secret 9 <redacted>", out)
        self.assertIn("enable password <redacted>", out)
        self.assertIn("snmp-server community <redacted> RO", out)
        self.assertIn("hostname R1", out)

    def test_not_overreaching(self):
        out = r.redact_text(CONFIG)
        for keep in ["no service password-encryption", "key chain KC", " key 1", "crypto key generate rsa",
                     "aaa authentication login default local", "interface Gi1"]:
            self.assertIn(keep, out)

    def test_idempotent(self):
        once = r.redact_text(CONFIG)
        self.assertEqual(r.redact_text(once), once)

    def test_counts(self):
        c = {}
        r.redact_text("enable secret 9 abc\nenable password x", c)
        self.assertEqual(c["password_secret"], 2)

    def test_named_values(self):
        out = r.redact_text('{"user": "a", "password": "hunter2", "api_key": "abcd1234"}\npassword: topsecret\ntoken=xyz987')
        for s in ["hunter2", "abcd1234", "topsecret", "xyz987"]:
            self.assertNotIn(s, out)
        self.assertIn('"user": "a"', out)

    def test_pem(self):
        pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIEow\nabc\n-----END RSA PRIVATE KEY-----"
        out = r.redact_text("x\n" + pem + "\ny")
        self.assertNotIn("MIIEow", out)
        self.assertIn("BEGIN RSA PRIVATE KEY", out)

    def test_bearer(self):
        self.assertNotIn("abcdefghijklmnop1234", r.redact_text("Authorization: Bearer abcdefghijklmnop1234"))

    def test_json_inside_json_does_not_swallow_following_lines(self):
        # pyATS returns the config inside a JSON string: line breaks are literal \\r\\n
        out = r.redact_text("enable password cisco\\r\\n!\\r\\nusername cisco privilege 15 password 0 cisco\\r\\n!\\r\\nvlan 10")
        self.assertEqual(out, "enable password <redacted>\\r\\n!\\r\\nusername cisco privilege 15 password 0 <redacted>\\r\\n!\\r\\nvlan 10")

    def test_plain_text_untouched(self):
        t = "GigabitEthernet1 is up, line protocol is up\nHardware is CSR vNIC"
        self.assertEqual(r.redact_text(t), t)


class Body(unittest.TestCase):
    def reply(self, text, **extra):
        return {"jsonrpc": "2.0", "id": 1, "result": {"content": [{"type": "text", "text": text}], **extra}}

    def test_json(self):
        body = json.dumps(self.reply(CONFIG)).encode()
        out, counts = r.redact_body(body, "application/json")
        self.assertTrue(counts)
        self.assertNotIn(b"cisco123", out)
        self.assertEqual(json.loads(out)["id"], 1)

    def test_structured_content(self):
        body = json.dumps(self.reply("ok", structuredContent={"users": [{"name": "a", "password": "pw12345"}]})).encode()
        out, _ = r.redact_body(body, "application/json")
        self.assertNotIn(b"pw12345", out)

    def test_clean_reply_is_returned_untouched(self):
        body = json.dumps(self.reply("all good")).encode()
        out, counts = r.redact_body(body, "application/json")
        self.assertEqual((out, counts), (body, {}))

    def test_sse_multi_event(self):
        sse = ("event: message\ndata: " + json.dumps({"jsonrpc": "2.0", "method": "notifications/message", "params": {"data": "secret 5 leak1"}})
               + "\n\nevent: message\ndata: " + json.dumps(self.reply("enable secret 9 leak2")) + "\n\n").encode()
        out, counts = r.redact_body(sse, "text/event-stream")
        self.assertNotIn(b"leak1", out)
        self.assertNotIn(b"leak2", out)
        self.assertTrue(out.startswith(b"event: message\ndata: "))

    def test_batch(self):
        body = json.dumps([self.reply("enable secret 9 leak"), self.reply("fine")]).encode()
        out, _ = r.redact_body(body, "application/json")
        self.assertNotIn(b"leak", out)

    def test_unparsable_raises(self):
        with self.assertRaises(r.Unredactable):
            r.redact_body(b"not json enable secret 9 x", "application/json")


if __name__ == "__main__":
    unittest.main()
