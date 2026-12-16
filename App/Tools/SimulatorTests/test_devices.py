"""Run with python3 -B -m unittest discover -s App/Tools/SimulatorTests."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from devices import select_devices


IOS = "com.apple.CoreSimulator.SimRuntime.iOS-"


def device(name, identifier, available=True):
    return {"name": name, "udid": identifier, "isAvailable": available}


class DeviceSelectionTests(unittest.TestCase):
    def test_large_tablet_before_newer_runtime_without_changing_phone(self):
        runtimes = {
            IOS + "26-1": [device("iPad Pro 13-inch (M4)", "large"), device("iPhone 16", "old")],
            IOS + "26-2": [device("iPad mini (A17 Pro)", "mini"), device("iPad Air 11-inch (M3)", "air"),
                           device("iPhone 17 Pro", "pro"), device("iPhone 17", "phone")],
        }
        phone, tablet = select_devices(runtimes, "26.2")
        self.assertEqual(phone[-1], "phone")
        self.assertEqual(tablet[-1], "large")
        self.assertEqual(tablet[0], (26, 1))

    def test_older_large_pro_and_newest_large_air(self):
        runtimes = {
            IOS + "17-5": [device("iPad Pro (12.9-inch) (6th generation)", "large")],
            IOS + "18-0": [device("iPad Pro 11-inch (M4)", "small")],
        }
        self.assertEqual(select_devices(runtimes, "18.0")[1][-1], "large")
        runtimes[IOS + "18-0"].append(device("iPad Air 13-inch (M2)", "air"))
        self.assertEqual(select_devices(runtimes, "18.0")[1][-1], "air")
        runtimes[IOS + "18-0"].append(device("iPad Pro 13-inch (M4)", "pro"))
        self.assertEqual(select_devices(runtimes, "18.0")[1][-1], "pro")

    def test_mini_chip_name_does_not_make_it_a_pro(self):
        choices = [device("iPad mini (A17 Pro)", "mini"), device("iPad Pro 13-inch", "offline", False)]
        runtimes = {IOS + "26-2": choices}
        self.assertEqual(select_devices(runtimes, "26.2")[1][-1], "mini")
        choices.append(device("iPad Air 11-inch (M3)", "air"))
        self.assertEqual(select_devices(runtimes, "26.2")[1][-1], "air")

    def test_bad_or_incompatible_versions_never_win(self):
        runtimes = {IOS + version: [device("iPad Pro 13-inch", "wrong"), device("iPhone 17", "wrong")]
                    for version in ("16-6", "26-4", "26-1-broken", "26", "unknown")}
        runtimes["com.apple.CoreSimulator.SimRuntime.tvOS-26-1"] = [device("iPad", "wrong")]
        self.assertEqual(select_devices(runtimes, "26.2.1"), (None, None))
        runtimes[IOS + "18-2-1"] = [device("iPhone 16", "valid")]
        self.assertEqual(select_devices(runtimes, "26.2.1")[0][-1], "valid")
        for sdk in ("", "unknown", "26.x"):
            self.assertEqual(select_devices(runtimes, sdk), (None, None))

    def test_command_outputs_only_ids_and_allows_phone_only(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "devices.json"

            def run(devices):
                path.write_text(json.dumps({"devices": {IOS + "26-0": devices}}))
                return subprocess.run([sys.executable, "-B", str(Path(__file__).with_name("devices.py")),
                                       str(path), "26.0"], capture_output=True, text=True)

            phone = device("iPhone 17", "phone")
            tablet = device("iPad Pro 13-inch", "tablet")
            self.assertEqual(run([phone, tablet]).stdout, "UDID=phone\nIPAD_UDID=tablet\n")
            missing = run([phone])
            self.assertEqual(missing.returncode, 0)
            self.assertEqual(missing.stdout, "UDID=phone\n")
            self.assertIn("::warning::", missing.stderr)
            self.assertNotEqual(run([tablet]).returncode, 0)
