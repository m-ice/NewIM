"""Exercise simulator ownership and cleanup without starting CoreSimulator."""

import json
import os
import subprocess
import unittest
from unittest.mock import patch

import check


class SimulatorTest(unittest.TestCase):
    existing = "4920D924-D97C-47D0-B6AB-7B6170718069"
    created = "2FA797D1-E8E2-4FF4-A407-03306EAC31F1"

    def setUp(self):
        self.enterContext(patch.dict(os.environ, {"NEWIM_IOS_SIMULATOR_RUNTIME": "ios"}))
        self.run = self.enterContext(patch.object(check, "run"))
        self.capture = self.enterContext(patch.object(check, "capture"))
        self.capture.side_effect = self.simctl
        self.inventory = {
            "runtimes": [{"identifier": "ios", "platform": "iOS", "version": "18.6", "isAvailable": True}],
            "devicetypes": [{"identifier": "phone", "name": "iPhone Test"}],
            "devices": {"ios": [self.phone(self.existing, "NewIM SDK Tests")]},
        }
        self.reply = self.created.lower()
        self.matches = [self.created]

    @staticmethod
    def phone(identifier, name):
        return {"udid": identifier, "name": name, "isAvailable": True, "deviceTypeIdentifier": "phone"}

    def simctl(self, argv, **kwargs):
        if argv[2] == "list":
            return json.dumps(self.inventory)
        self.assertEqual(argv[2], "create")
        name, model, runtime = argv[3:]
        self.assertEqual((model, runtime), ("phone", "ios"))
        self.inventory["devices"][runtime].extend(self.phone(item, name) for item in self.matches)
        if isinstance(self.reply, BaseException):
            raise self.reply
        return self.reply

    def assert_deleted(self):
        self.run.assert_called_once_with(["xcrun", "simctl", "delete", self.created], timeout=60)

    def test_create_timeout_after_allocation(self):
        self.reply = subprocess.TimeoutExpired("simctl create", 90)
        with self.assertRaises(subprocess.TimeoutExpired) as raised, check.create_iphone_simulator():
            self.fail("create timed out")
        self.assertIs(raised.exception, self.reply)
        self.assert_deleted()

    def test_invalid_reply(self):
        self.reply = "incomplete"
        with self.assertRaises(ValueError), check.create_iphone_simulator():
            self.fail("invalid identifier")
        self.assert_deleted()

    def test_existing_device_cannot_be_used_or_deleted(self):
        self.reply = self.existing.lower()
        self.matches = []
        with self.assertRaisesRegex(RuntimeError, "existing simulator"), check.create_iphone_simulator():
            self.fail("simctl returned an existing identifier")
        self.run.assert_not_called()

    def test_failed_inventory_preserves_timeout(self):
        timeout = subprocess.TimeoutExpired("simctl create", 90)
        self.capture.side_effect = [json.dumps(self.inventory), timeout, "{"]
        with self.assertRaises(subprocess.TimeoutExpired) as raised, check.create_iphone_simulator():
            self.fail("create timed out")
        self.assertIs(raised.exception, timeout)
        self.assertIn("cleanup failed", timeout.__notes__[0])
        self.run.assert_not_called()

    def test_never_guess_ownership(self):
        self.reply = "incomplete"
        for matches in ([], [self.existing.lower()], [self.created, self.created], ["invalid"]):
            with self.subTest(matches=matches):
                self.inventory["devices"]["ios"] = [self.inventory["devices"]["ios"][0]]
                self.matches = matches
                with self.assertRaises(ValueError), check.create_iphone_simulator():
                    self.fail("invalid identifier")
                self.run.assert_not_called()

    def test_error_during_cleanup_preserves_original_failure(self):
        self.run.side_effect = subprocess.TimeoutExpired("simctl delete", 60)
        with self.assertRaisesRegex(RuntimeError, "test failed") as raised, check.create_iphone_simulator() as device:
            self.assertEqual(device, self.created)
            raise RuntimeError("test failed")
        self.assert_deleted()
        self.assertIn(self.created, raised.exception.__notes__[0])

    def test_error_during_cleanup_fails_successful_check(self):
        self.run.side_effect = subprocess.TimeoutExpired("simctl delete", 60)
        with self.assertRaises(subprocess.TimeoutExpired), check.create_iphone_simulator() as device:
            self.assertEqual(device, self.created)
        self.assert_deleted()


if __name__ == "__main__":
    unittest.main()
