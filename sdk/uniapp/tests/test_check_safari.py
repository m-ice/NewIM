import unittest

from check_safari import select_iphone


class SafariSimulatorTest(unittest.TestCase):
    def setUp(self):
        self.inventory = {
            "runtimes": [
                {"identifier": "older", "platform": "iOS", "version": "18.6", "isAvailable": True},
                {"identifier": "newer", "platform": "iOS", "version": "26.0", "isAvailable": True},
            ],
            "devicetypes": [
                {"identifier": "phone", "name": "iPhone 16"},
                {"identifier": "tablet", "name": "iPad Air"},
            ],
            "devices": {
                "older": [
                    {"name": "iPhone test", "deviceTypeIdentifier": "tablet", "isAvailable": True},
                    {"name": "Test phone", "deviceTypeIdentifier": "phone", "isAvailable": True},
                ],
                "newer": [{"name": "iPhone 16", "deviceTypeIdentifier": "phone", "isAvailable": True}],
            },
        }

    def test_selects_by_device_type_even_after_rename(self):
        self.assertEqual(select_iphone(self.inventory, "older"), ("18.6", "phone"))

    def test_missing_runtime_does_not_fall_back(self):
        self.inventory["runtimes"][0]["isAvailable"] = False
        with self.assertRaisesRegex(RuntimeError, "Unavailable iOS simulator runtime: older"):
            select_iphone(self.inventory, "older")

    def test_device_must_be_available_in_requested_runtime(self):
        self.inventory["devices"]["older"][1]["isAvailable"] = False
        with self.assertRaisesRegex(RuntimeError, "No available iPhone simulator for older"):
            select_iphone(self.inventory, "older")
