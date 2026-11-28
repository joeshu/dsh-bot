import json
from pathlib import Path
import subprocess
import sys
import unittest


class DeviceEvidenceTests(unittest.TestCase):
    def test_ish_checks_are_required_on_each_device(self):
        cases = """cleanInstall sameIdentityUpgrade offlineColdLaunch deepSeekStreaming
            cancel backgroundResume sessionRecovery keychainRecovery toolApproval toolDenial
            pluginLifecycle pluginFailureRecovery ishBotTerminal ishWebTerminal ishColdRelaunch"""
        devices = [dict(model="test phone", ios=version, results=dict.fromkeys(cases.split(), "pass"))
                   for version in ("16.4", "26.0")]
        report = dict(commit="a" * 40, unsignedSha256="b" * 64, signedSha256="c" * 64,
                      signingToolVersion="fixture", devices=devices)
        script = Path(__file__).resolve().parents[1] / "verify-ios-device-evidence.py"

        def verify():
            return subprocess.run([sys.executable, script, report["commit"], report["unsignedSha256"]],
                                  input=json.dumps(report), text=True, capture_output=True)

        result = verify()
        self.assertEqual(result.returncode, 0, result.stderr)
        for case in ("ishBotTerminal", "ishWebTerminal", "ishColdRelaunch"):
            with self.subTest(case=case):
                del devices[1]["results"][case]
                result = verify()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(case, result.stderr)
                devices[1]["results"][case] = "pass"
