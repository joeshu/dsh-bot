import importlib.util
import plistlib
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
_SPEC = importlib.util.spec_from_file_location(
    "package_python_ios_frameworks",
    SCRIPTS_DIR / "package-python-ios-frameworks.py",
)
packager = importlib.util.module_from_spec(_SPEC)
assert _SPEC and _SPEC.loader
_SPEC.loader.exec_module(packager)


class TestPackagePythonIOSFrameworks(unittest.TestCase):
    def test_converts_68_so_modules_to_pep730_top_level_frameworks_idempotently(self):
        with tempfile.TemporaryDirectory() as tmp:
            app_dir = Path(tmp) / "DSBotStandalone.app"
            dynload_dir = app_dir / "Frameworks" / "Python.framework" / "lib" / "python3.15" / "lib-dynload"
            dynload_dir.mkdir(parents=True)

            modules = ["_socket", "_ssl", "_sqlite3", "_json"] + [f"_mod_{i:02d}" for i in range(64)]
            for mod in modules:
                (dynload_dir / f"{mod}.cpython-315-iphoneos.so").write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 64)

            res = packager.convert_dynload_to_frameworks(
                app_dir,
                run_darwin_tools=False,
                strip_signature=False,
            )
            self.assertEqual(res["converted"], 68)
            self.assertEqual(res["alreadyConverted"], 0)

            # Zero raw .so remain in lib-dynload
            self.assertEqual(list(dynload_dir.glob("*.so")), [])
            fworks = sorted(dynload_dir.glob("*.fwork"))
            self.assertEqual(len(fworks), 68)

            # Verify _socket specifically
            socket_fwork = dynload_dir / "_socket.cpython-315-iphoneos.fwork"
            self.assertTrue(socket_fwork.is_file())
            self.assertEqual(
                socket_fwork.read_text(encoding="utf-8").strip(),
                "Frameworks/pyext__socket.framework/pyext__socket",
            )
            fw_dir = app_dir / "Frameworks" / "pyext__socket.framework"
            self.assertTrue((fw_dir / "pyext__socket").is_file())
            self.assertEqual(
                (fw_dir / "pyext__socket.origin").read_text(encoding="utf-8").strip(),
                "Frameworks/Python.framework/lib/python3.15/lib-dynload/_socket.cpython-315-iphoneos.fwork",
            )
            plist = plistlib.loads((fw_dir / "Info.plist").read_bytes())
            self.assertEqual(plist["CFBundlePackageType"], "FMWK")
            self.assertEqual(plist["CFBundleExecutable"], "pyext__socket")
            self.assertEqual(plist["CFBundleIdentifier"], "io.github.dsbot.ios.standalone.pyext.socket")
            self.assertEqual(plist["CFBundleSupportedPlatforms"], ["iPhoneOS"])

            # Idempotent second run
            res2 = packager.convert_dynload_to_frameworks(
                app_dir,
                run_darwin_tools=False,
                strip_signature=False,
            )
            self.assertEqual(res2["converted"], 0)
            self.assertEqual(res2["alreadyConverted"], 68)


if __name__ == "__main__":
    unittest.main()
