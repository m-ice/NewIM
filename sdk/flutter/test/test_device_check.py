import unittest
from contextlib import contextmanager, nullcontext
from types import SimpleNamespace
from unittest.mock import DEFAULT, patch

import device_check
import lifecycle_check


class PairedSettingsTest(unittest.TestCase):
    def setUp(self):
        self.running = False
        self.stages = []
        ios = SimpleNamespace(iphone_simulator=self.simulator)
        self.enterContext(patch.multiple(
            device_check,
            prepare_paired=lambda: ("android", ios, None),
            seeded_gateway=self.gateway,
            serve=lambda relay: nullcontext(8443),
            paired_credentials=lambda platform, *args: nullcontext((platform, {}, None)),
            flutter_test=self.stage,
            patch_background_draft=DEFAULT,
        ))
        self.enterContext(patch.multiple(lifecycle_check, background=DEFAULT, foreground=DEFAULT))
        self.enterContext(patch.object(device_check.ssl, "create_default_context"))
        self.enterContext(patch.object(device_check.time, "sleep"))

    @contextmanager
    def simulator(self):
        self.running = True
        try:
            yield "ios"
        finally:
            self.running = False

    def gateway(self, platform, fixture, work, *, paired):
        self.assertTrue(self.running, "gateway started before iOS finished booting")
        self.work = work
        settings = {key: key for key in (
            "account", "room", "pinRoom", "iosForegroundDraft", "androidForegroundDraft", "sentEdit",
        )}
        return nullcontext((settings, b"test", lambda target: None, None))

    def stage(self, identifier, entry, defines, *args):
        stage = defines["STAGE"]
        self.stages.append(stage)
        self.assertEqual(self.running, stage != "android_reopen")
        lines = iter(["NEWIM_LIFECYCLE_SETTINGS_READY", "NEWIM_LIFECYCLE_SETTINGS_PAUSED",
                      "NEWIM_SETTINGS_" + stage.upper()])
        return nullcontext((SimpleNamespace(wait=lambda timeout: 0), lines))

    def test_releases_ios_before_android_reopens(self):
        device_check.check_paired_settings()
        self.assertEqual(self.stages, ["android_write", "ios_update", "android_reopen"])
        self.assertFalse(self.running)
        self.assertFalse(self.work.exists())

    def test_android_failure_releases_prebooted_ios(self):
        with patch.object(device_check, "flutter_test", side_effect=RuntimeError("Android failed")):
            with self.assertRaisesRegex(RuntimeError, "Android failed"):
                device_check.check_paired_settings()
        self.assertFalse(self.running)
        self.assertFalse(self.work.exists())
