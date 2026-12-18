"""Unit tests for what a Duo push shows. Run: ./guard/tests/run-unit-tests.sh"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import policy  # noqa: E402

RULES = policy.load(os.path.join(os.path.dirname(__file__), "..", "policy.yaml"))


def show(tool, args):
    return policy.summarize(tool, RULES.tools[tool], args)


class Summarize(unittest.TestCase):
    def test_config_call_shows_tool_device_and_first_lines(self):
        s = show("pyats_configure_device", {"device_name": "core-sw1", "config_commands": "interface Gi1/0/1\nshutdown"})
        self.assertEqual(s["Tool"], "pyats_configure_device")
        self.assertEqual(s["Target"], "core-sw1")
        self.assertEqual(s["Details"], "interface Gi1/0/1; shutdown")

    def test_more_lines_are_counted_not_hidden(self):
        cfg = "\n".join(f"line {i}" for i in range(10))
        s = show("pyats_configure_device", {"device_name": "r1", "config_commands": cfg})
        self.assertTrue(s["Details"].endswith("(+8 more lines)"), s["Details"])

    def test_secret_lines_are_never_shown(self):
        cfg = "username admin secret hunter2\nsnmp-server community PUBLIC rw\nenable password abc\ninterface Gi0"
        s = show("pyats_configure_device", {"device_name": "r1", "config_commands": cfg})
        for leaked in ("hunter2", "PUBLIC", "abc"):
            self.assertNotIn(leaked, s["Details"])
        self.assertIn("[redacted line]", s["Details"])

    def test_secret_in_a_later_line_is_not_shown_either(self):
        # only the first two lines are shown; a later secret must not leak via the count
        cfg = "a\nb\nenable secret topsecret"
        s = show("pyats_configure_device", {"device_name": "r1", "config_commands": cfg})
        self.assertNotIn("topsecret", str(s))

    def test_device_list_is_truncated_with_a_count(self):
        s = show("pyats_configure_devices_multi", {"device_names": [f"d{i}" for i in range(8)], "config_commands": ["x"]})
        self.assertEqual(s["Target"], "d0, d1, d2, d3, d4 (+3 more)")

    def test_config_commands_as_a_list(self):
        s = show("pyats_configure_device", {"device_name": "r1", "config_commands": ["a", "b", "c"]})
        self.assertEqual(s["Details"], "a; b (+1 more lines)")

    def test_rest_request_shows_method_and_url_without_the_query(self):
        s = show("pyats_rest_request", {"device_name": "n1", "method": "POST", "api_url": "/api/x?token=abc123&y=1"})
        self.assertEqual(s["Details"], "POST /api/x?…")
        self.assertNotIn("abc123", str(s))

    def test_long_detail_is_clipped(self):
        s = show("pyats_run_linux_command", {"device_name": "h", "command": "x" * 500})
        self.assertLessEqual(len(s["Details"]), policy.MAX_DETAIL)

    def test_missing_arguments_do_not_crash(self):
        s = show("pyats_configure_device", None)
        self.assertEqual(s["Target"], "not specified")
        self.assertEqual(s["Details"], "(empty)")

    def test_tool_without_detail_has_no_details_field(self):
        self.assertNotIn("Details", show("pyats_rollback_config", {"device_name": "r1"}))


class PolicyFile(unittest.TestCase):
    def test_the_dangerous_tools_are_listed(self):
        for t in ("pyats_configure_device", "pyats_run_linux_command", "pyats_rollback_config", "pyats_clean_device"):
            self.assertIn(t, RULES.tools)

    def test_read_only_and_testbed_tools_are_not_gated(self):
        for t in ("pyats_list_devices", "pyats_run_show_command", "pyats_testbed_build", "pyats_testbed_delete"):
            self.assertNotIn(t, RULES.tools)

    def test_timeout_is_below_kongs_limit(self):
        self.assertLess(RULES.timeout_seconds, 60)


if __name__ == "__main__":
    unittest.main()
