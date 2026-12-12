"""Test disposal of the simulator owned by the iOS order check."""

import io
import os
import subprocess
import unittest
from contextlib import redirect_stderr
from unittest.mock import call, patch

import check_ios


class SimulatorCleanupTest(unittest.TestCase):
    device = "46EAE238-3D0D-47C3-8971-085A53CF2A79"

    def setUp(self):
        self.enterContext(patch.dict(os.environ, {"NEWIM_IOS_RUNTIME": "test-runtime"}))
        self.simctl = self.enterContext(patch.object(check_ios, "simctl"))
        self.created = subprocess.CompletedProcess("create", 0, stdout=self.device.lower() + "\n")

    def assert_deleted(self):
        self.assertEqual(self.simctl.call_args_list[1:], [
            call("boot", self.device),
            call("bootstatus", self.device, "-b", timeout=120),
            call("shutdown", self.device, check=False, capture_output=True, timeout=40),
            call("delete", self.device, timeout=60),
        ])

    def test_shutdown_timeout_still_deletes(self):
        timeout = subprocess.TimeoutExpired("simctl shutdown", 40, stderr=b"shutdown still pending")
        self.simctl.side_effect = [self.created, None, None, timeout, None]
        stderr = io.StringIO()
        with redirect_stderr(stderr), check_ios.simulator() as device:
            self.assertEqual(device, self.device)
        self.assert_deleted()
        self.assertIn("timed out after 40 seconds", stderr.getvalue())
        self.assertIn("shutdown still pending", stderr.getvalue())

    def test_delete_failure_fails_successful_body(self):
        failure = subprocess.CalledProcessError(1, ["simctl", "delete", self.device])
        self.simctl.side_effect = [self.created, None, None, None, failure]
        with self.assertRaises(subprocess.CalledProcessError) as raised, check_ios.simulator():
            pass
        self.assert_deleted()
        self.assertIs(raised.exception, failure)

    def test_body_failure_still_deletes(self):
        failure = RuntimeError("bridge order failed")
        self.simctl.side_effect = [self.created, None, None, None, None]
        with self.assertRaises(RuntimeError) as raised, check_ios.simulator():
            raise failure
        self.assert_deleted()
        self.assertIs(raised.exception, failure)

    def test_body_failure_preserves_delete_failure_as_note(self):
        failure = RuntimeError("bridge order failed")
        cleanup = subprocess.TimeoutExpired(["simctl", "delete", self.device], 60)
        self.simctl.side_effect = [self.created, None, None, None, cleanup]
        with self.assertRaises(RuntimeError) as raised, check_ios.simulator():
            raise failure
        self.assert_deleted()
        self.assertIs(raised.exception, failure)
        self.assertIn(self.device, failure.__notes__[0])
        self.assertIn("timed out after 60 seconds", failure.__notes__[0])
