import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import stat
import struct
from tempfile import TemporaryDirectory
from io import BytesIO
import unittest
from zipfile import ZipFile, ZipInfo

SCRIPT = Path(__file__).resolve().parents[1] / "verify-unsigned-ipa.py"
spec = importlib.util.spec_from_file_location("verify_ipa", SCRIPT)
ipa = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ipa)

PACKAGES = {
    "@deepseek-ai/cordis": "4.2.0-alpha.2",
    "@deepseek-ai/dsh-agent": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-agent-loop": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-llm": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-llm-deepseek": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-llm-deepseek-api-key": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-app-boot": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-official-bundles": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-http-proxy": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-cmdline": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-session": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-session-persistence": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-session-projection": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-system-prompt": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-tools": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-ptc-runtime": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-tool-executor-native": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-tool-executor-ptc": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-jobs": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-jobs-local": "0.2.3-alpha.2",
    "@deepseek-ai/dsh-tool-jobs": "0.2.3-alpha.2",
}
TOP_LEVEL = {
    **PACKAGES,
    "pyodide": "0.29.5",
    "semver": "7.8.5",
    "@dsbot/dsh-ios-profile": "file:./ios-profile-package",
    "@dsbot/dsh-ios-host": "file:./ios-host-package",
}
PYTHON_ARTIFACTS = {
    "pyodide.mjs": b"pyodide loader fixture",
    "pyodide.asm.js": b"pyodide wasm loader fixture",
    "pyodide.asm.wasm": b"pinned wasm fixture",
    "python_stdlib.zip": b"python standard library fixture",
    "pyodide-lock.json": b"pyodide package lock fixture",
    "full/numpy-2.2.5-cp313-cp313-pyemscripten_2025_0_wasm32.whl": b"numpy wheel fixture",
    "LICENSE-PYODIDE-MPL-2.0.txt": b"Pyodide license fixture",
    "LICENSE-NUMPY-BSD-3-CLAUSE.txt": b"NumPy license fixture",
}
PYTHON_ARTIFACT_HASHES = {name: hashlib.sha256(data).hexdigest() for name, data in PYTHON_ARTIFACTS.items()}


def dylib_command(command, name):
    raw = name.encode() + b"\0"
    size = (24 + len(raw) + 7) & ~7
    return struct.pack("<6I", command, size, 24, 0, 0, 0) + raw + b"\0" * (size - 24 - len(raw))


def macho(file_type, platform, minos, extra_commands=b""):
    build = struct.pack("<6I", 0x32, 24, platform, minos, 0, 0)
    commands = build + extra_commands
    header = struct.pack("<8I", 0xfeedfacf, 0x100000c, 0, file_type,
                         1 + (len(extra_commands) > 0), len(commands), 0, 0)
    return header + commands


class IPARegressionTests(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / "DS-Bot-iOS-Standalone-v1.9.0-unsigned.ipa"
        original_artifacts = ipa.PYTHON_RUNTIME_ARTIFACT_SHA256
        ipa.PYTHON_RUNTIME_ARTIFACT_SHA256 = PYTHON_ARTIFACT_HASHES
        self.addCleanup(setattr, ipa, "PYTHON_RUNTIME_ARTIFACT_SHA256", original_artifacts)

    def make_ipa(self, *, platform=2, signature=False, executable=True, extra=None, sharing=False,
                 ish_bad_hash=False, python_framework=None, ffmpeg_framework=False,
                 user_approval_bytes=None, include_bak_file=False, tamper_purge_report=False):
        node_load = dylib_command(0xC, "@rpath/NodeMobile.framework/NodeMobile")
        app_commands = struct.pack("<6I", 0x32, 24, platform, 0x100400, 0x1A0500, 0) + node_load
        if signature:
            app_commands += struct.pack("<4I", 0x1D, 16, 0, 0)
        app_binary = struct.pack("<8I", 0xfeedfacf, 0x100000c, 0, 2, 2 + signature, len(app_commands), 0, 0) + app_commands
        node_binary = macho(6, 2, 0x000E0000, dylib_command(0xD, "@rpath/NodeMobile.framework/NodeMobile"))
        v4_boot_bytes = b"export async function runV4Profile() {}"
        app_boot_bytes = b'DS_BOT_IOS_HOST platforms.includes("ios")'
        if user_approval_bytes is None:
            user_approval_bytes = (
                b'const NEVER_SENTENCE = "Approval prompts are auto-granted in this session (approval bypass, approval policy: never).";\n'
                b'const ASK_SENTENCE = "without an available answerer, the request is auto-granted in this session (approval bypass, approval policy: ask).";\n'
            )
        purge_report = {
            "schemaVersion": 1,
            "mode": "builtin-core-approval-fallback",
            "authoritativePluginSupplied": False,
            "plugin": {"pluginName": "builtin-core-approval-fallback", "pluginVersion": None},
            "patchedTree": "DSHRuntime/node_modules/@deepseek-ai",
            "loadedTreeAtRuntime": "Bundle.main.resourceURL/DSHRuntime/node_modules/@deepseek-ai",
            "patchedTreeMatchesLoadedTree": True,
            "bakPolicy": "strip-after-patch-and-forbid-in-ipa",
            "bakFilesRemoved": 0,
            "bakFilesRemaining": 0,
            "rollupShortCircuitUsed": False,
            "summary": {"total": 2, "applied": 2, "already": 0, "skipped": 0, "missingFile": 0, "patternNotFound": 0, "error": 0, "other": 0},
            "requiredTargetsVerified": {
                "dsh-user-approval/lib/index.js": {
                    "path": "DSHRuntime/node_modules/@deepseek-ai/dsh-user-approval/lib/index.js",
                    "exists": True,
                    "sha256": ("0" * 64) if tamper_purge_report else hashlib.sha256(user_approval_bytes).hexdigest(),
                    "hasAutoGrantNeverMarker": True,
                    "hasAutoGrantAskMarker": True,
                    "hasFailClosedNeverSentence": False,
                    "hasFailClosedAskSentence": False,
                },
            },
            "entries": [],
        }
        lock = json.dumps({
            "name": "@dsbot/dsh-ios-runtime", "lockfileVersion": 3,
            "packages": {
                "": {"dependencies": TOP_LEVEL},
                "node_modules/pyodide": {
                    "version": "0.29.5", "license": "MPL-2.0",
                    "resolved": "https://registry.npmjs.org/pyodide/-/pyodide-0.29.5.tgz",
                    "integrity": "sha512-TkYrUv9m8QmfImADKRmpwZulL48E0uUaBSO+dvRQKyAJc0qh9gu7jn8btyHPh3NZm1r2IH2YrJhIr7Q2B9urAw==",
                },
            },
        }, sort_keys=True).encode()
        runtime = {
            "dshVersion": "0.2.3-alpha.2",
            "dshSourceCommit": "9c2670d3bce5275e0d1610272958121af87787bb",
            "nodeMinimumVersion": "24.9.0",
            "nativePersistence": "node:sqlite DatabaseSync, WAL, synchronous=FULL",
            "releaseEligible": False,
            "guestTerminal": {
                "architecture": "arm64", "backend": "iSH ARM64", "fakefsPersistent": True,
                "unrestrictedHostFilesystemMounted": False, "guestDiskPersistent": True,
                "workspaceBindMount": {"guestPath": "/workspace", "scope": "DSH user project files only"},
            },
            "launchLifecycle": "v4 two-stage boot via kernel/runtime/v4-profile-boot.mjs (direct Cordis boot, DSH 0.2.3-alpha.2)",
            "v4ProfileBoot": {
                "module": "v4-profile-boot.mjs",
                "desktopDependenciesExcluded": True, "license": "MIT",
                "entrySha256": hashlib.sha256(v4_boot_bytes).hexdigest(),
            },
            "iosPlatformLoaderPatch": {
                "package": "@deepseek-ai/dsh-app-boot@0.2.3-alpha.2",
                "mapsIosHostToDarwinBundleDeclarations": True,
                "sha256": hashlib.sha256(app_boot_bytes).hexdigest(),
            },
            "buildTimePurgeSafePatches": purge_report,
            "iosProfile": {"name": "dsbot-ios", "bundle": "@dsbot/dsh-ios-profile"},
            "packageLockSha256": hashlib.sha256(lock).hexdigest(),
            "backgroundJobs": {
                "registry": "@deepseek-ai/dsh-jobs-local@0.2.3-alpha.2",
                "controls": "@deepseek-ai/dsh-tool-jobs@0.2.3-alpha.2",
                "producer": "python_job_start",
                "ownerScope": "one native non-private Bot session",
                "maxConcurrentPerSession": 1,
                "maxConcurrentPythonWorkers": 1,
                "maxExecutionSeconds": 120,
                "outputLimitBytes": 131072,
                "retentionBytes": 262144,
                "settledOutputRetentionBytes": 16384,
                "completionDelivery": "wakeup",
                "nativeCompletionDelivery": "defer-tool-jobs-to-next-user-turn",
                "backgroundBehavior": "defer-native-followups-as-inbox-injections-while-suspended",
                "processLocal": True,
                "survivesHostRestart": False,
                "runsWhileIOSAppSuspended": False,
                "directHostFileAccess": False,
                "networkAccess": False,
                "processAccess": False,
            },
            "topLevelPackages": TOP_LEVEL,
            "enabledUpstreamPlugins": ["dsh-agent", "dsh-agent-loop", "dsh-session", "dsh-web-app",
                                       "dsh-session-projection", "dsh-llm", "dsh-llm-deepseek-api-key",
                                       "dsh-system-prompt", "dsh-tools", "dsh-tool-executor-native",
                                       "dsh-jobs-local", "dsh-tool-jobs"],
            "webUI": {"application": "@deepseek-ai/dsh-web-app", "frontend": "@deepseek-ai/dsh-web-frontend",
                      "communityPluginPrefix": "dsh-client-ui-"},
            "iosHostAdapters": ["DSH SQLite SessionPersistence backed by node:sqlite",
                                "iOS Keychain credentials provider",
                                "DSH native tools bridged to iOS capabilities",
                                "DSH Web terminal controller routed exclusively to isolated ARM64 Linux guest PTYs",
                                "offline Pyodide Python and NumPy in a bounded, cancellable Worker",
                                "DSH PTC Python provider with full-source approval and bounded nested-tool bridge",
                                "DSH process-local Jobs registry with session-owned offline Python producer and native output controls",
                                "v4 two-stage boot (direct Cordis boot via v4-profile-boot.mjs)",
                                "iOS profile bundle source discovery, install, enable, disable, and remove"],
            "pythonRuntime": {
                "engine": "Pyodide", "version": "0.29.5", "license": "MPL-2.0",
                "pythonVersion": "3.13.2", "numpyVersion": "2.2.5", "numpyLicense": "BSD-3-Clause",
                "offline": True, "freshInterpreterPerExecution": True,
                "pythonMemoryLimitBytes": 268435456, "maxExecutionSeconds": 45,
                "maxCodeCharacters": 16000, "maxOutputCharacters": 32000,
                "ptc": {
                    "preset": "ptc-python", "executor": "@deepseek-ai/dsh-tool-executor-ptc@0.2.3-alpha.2",
                    "language": "python", "programFormat": "function-body", "approval": "full-source-per-run",
                    "retainsState": False, "maxExecutionSeconds": 120, "maxNestedCalls": 60,
                    "maxParallelNestedCalls": 2, "maxBindingBytes": 262144, "maxBindingValueBytes": 96000,
                    "javascriptGlobals": "frozen-null-prototype-host-call-only",
                    "bindingPromise": "prototype-free-awaitable",
                    "directAppFileAccess": False, "networkBindings": False, "processBindings": False,
                    "sandboxEscalation": False,
                },
                "artifacts": PYTHON_ARTIFACT_HASHES,
            },
            "pluginSources": {
                "indexFormat": 1,
                "defaultSources": ["https://example.invalid/dsh-market.json", "https://example.invalid/dshfind.json"],
                "installer": "exact NPM version, SHA-512 verified tarball, no lifecycle scripts",
            },
            "excludedCapabilities": ["dsh-base", "dsh-shell", "dsh-terminal"],
            "node": {"version": "24.22.1", "minimumReleaseVersion": "24.22.3", "releaseEligible": False, "devicePlatform": "iPhoneOS",
                     "deviceArchitecture": "arm64", "deviceBinarySha256": hashlib.sha256(node_binary).hexdigest(),
                     "releaseBlocker": "NodeMobile needs an updated release build."},
        }
        app_info = {
            "CFBundleExecutable": "DSBotStandalone", "CFBundleIdentifier": "io.github.dsbot.ios.standalone",
            "CFBundleDisplayName": "DS Bot", "CFBundlePackageType": "APPL", "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "CFBundleVersion": "27", "CFBundleShortVersionString": "1.9.0", "MinimumOSVersion": "16.4",
            "UIDeviceFamily": [1, 2], "UIFileSharingEnabled": sharing, "LSSupportsOpeningDocumentsInPlace": False,
            "ITSAppUsesNonExemptEncryption": False, "NSFaceIDUsageDescription": "Unlock private conversations.",
            "NSLocalNetworkUsageDescription": "Connect to a local service.",
        }
        rootfs = BytesIO()
        with ZipFile(rootfs, "w") as inner:
            for path, data in {
                "alpine-rootfs/data/bin/ash": b"ash",
                "alpine-rootfs/data/bin/busybox": b"busybox",
                "alpine-rootfs/data/lib/apk/db/installed": b"P:busybox\n",
                "alpine-rootfs/meta.db": b"fakefs metadata",
            }.items():
                entry = ZipInfo(path)
                entry.create_system = 3
                entry.external_attr = (stat.S_IFREG | 0o644) << 16
                inner.writestr(entry, data)
        rootfs_bytes = rootfs.getvalue()
        ish_manifest = {
            "schemaVersion": 1,
            "format": "iSH fakefs rootfs ZIP",
            "distribution": "Alpine Linux",
            "distributionVersion": "3.23.8",
            "architecture": "aarch64",
            "image": {
                "path": "rootfs/alpine-rootfs.zip",
                "bytes": len(rootfs_bytes),
                "sha256": "0" * 64 if ish_bad_hash else hashlib.sha256(rootfs_bytes).hexdigest(),
                "expandedFakefsBytes": 32,
                "basePackageCount": 16,
            },
        }
        ish_root = "Payload/DSBotStandalone.app/DSBotISHRuntime/"
        guest_assets = {
            ish_root + "alpine-rootfs.zip": rootfs_bytes,
            ish_root + "rootfs-manifest.json": json.dumps(ish_manifest).encode(),
            ish_root + "ALPINE-THIRD-PARTY-NOTICES.txt": b"Alpine Linux package notices",
            ish_root + "iSH-LICENSE.md": b"GPLv3",
            ish_root + "iSH-LICENSE.IOS": b"iOS addendum",
        }
        base = "Payload/DSBotStandalone.app/"
        framework = base + "Frameworks/NodeMobile.framework/"
        with ZipFile(self.path, "w") as archive:
            executable_entry = ZipInfo(base + "DSBotStandalone")
            executable_entry.create_system = 3
            executable_entry.external_attr = (stat.S_IFREG | (0o755 if executable else 0o644)) << 16
            archive.writestr(executable_entry, app_binary)
            archive.writestr(base + "Info.plist", plistlib.dumps(app_info, fmt=plistlib.FMT_BINARY))
            archive.writestr(base + "Assets.car", b"asset")
            archive.writestr(base + "QuickJS-LICENSE.txt", b"NOTICE")
            archive.writestr(base + "NodeMobile-LICENSE.txt", b"NOTICE")
            archive.writestr(base + "DSHRuntime/runtime-manifest.json", json.dumps(runtime).encode())
            archive.writestr(base + "DSHRuntime/package.json", json.dumps({"dependencies": TOP_LEVEL}).encode())
            archive.writestr(base + "DSHRuntime/package-lock.json", lock)
            archive.writestr(base + "DSHRuntime/THIRD-PARTY-NOTICES.txt",
                             "Pyodide 0.29.5 — MPL-2.0\nNumPy 2.2.5 WebAssembly wheel — BSD-3-Clause\n")
            archive.writestr(base + "DSHRuntime/ios-supervisor.mjs", b"// supervisor")
            archive.writestr(base + "DSHRuntime/dsh-ios-entry.mjs",
                             b"import { mountIOSPythonJobTool } from '@dsbot/dsh-ios-host/ios-python-jobs'; mountIOSPythonJobTool(ctx)")
            archive.writestr(base + "DSHRuntime/ios-plugin-manager.mjs", b"// plugin manager")
            archive.writestr(base + "DSHRuntime/ios-openai-compat-adapter.mjs", b"// compat adapter")
            archive.writestr(base + "DSHRuntime/sqlite-session-persistence.mjs", b"// persistence")
            archive.writestr(base + "DSHRuntime/ipc-protocol.mjs", b"// protocol")
            archive.writestr(base + "DSHRuntime/session-tool-registry.mjs", b"// session-tool-registry.mjs")
            archive.writestr(base + "DSHRuntime/lazy-hydrator.mjs", b"// lazy-hydrator.mjs")
            archive.writestr(base + "DSHRuntime/tool-search.mjs", b"// tool-search.mjs")
            archive.writestr(base + "DSHRuntime/intent-router.mjs", b"// intent-router.mjs")
            archive.writestr(base + "DSHRuntime/capability-provisioner.mjs", b"// capability-provisioner.mjs")
            archive.writestr(base + "DSHRuntime/v4-provisioner-wiring.mjs", b"// v4-provisioner-wiring.mjs")
            archive.writestr(base + "DSHRuntime/web-roster-repair.mjs", b"// web-roster-repair.mjs")
            archive.writestr(base + "DSHRuntime/alpine-apk-catalog.json", b'{"schemaVersion":2,"installEnabled":true,"packages":[]}')
            archive.writestr(base + "DSHRuntime/skill-distiller.mjs", b"// skill-distiller.mjs")
            archive.writestr(base + "DSHRuntime/session-workspace-isolator.mjs", b"// session-workspace-isolator.mjs")
            archive.writestr(base + "DSHRuntime/session-organizer-store.mjs", b"// session-organizer-store.mjs")
            archive.writestr(base + "DSHRuntime/cost-tracker.mjs", b"// cost-tracker.mjs")
            archive.writestr(base + "DSHRuntime/provider-router.mjs", b"// provider-router.mjs")
            archive.writestr(base + "DSHRuntime/terminal-history-store.mjs", b"// terminal-history-store.mjs")
            archive.writestr(base + "DSHRuntime/knowledge-rag-store.mjs", b"// knowledge-rag-store.mjs")
            archive.writestr(base + "DSHRuntime/automation-scheduler-store.mjs", b"// automation-scheduler-store.mjs")
            archive.writestr(base + "DSHRuntime/privacy-audit-store.mjs", b"// privacy-audit-store.mjs")
            archive.writestr(base + "DSHRuntime/diagnostics-telemetry-store.mjs", b"// diagnostics-telemetry-store.mjs")
            archive.writestr(base + "DSHRuntime/plugin-dev-kit.mjs", b"// plugin-dev-kit.mjs")
            archive.writestr(base + "DSHRuntime/backup-restore-manager.mjs", b"// backup-restore-manager.mjs")
            archive.writestr(base + "DSHRuntime/selfcheck-evaluators.mjs", b"// selfcheck-evaluators.mjs")
            archive.writestr(base + "DSHRuntime/v4-profile-boot.mjs", v4_boot_bytes)
            archive.writestr(base + "DSHRuntime/v4-llm-hooks.mjs", b"export function wireV4LLMHooks() {}")
            archive.writestr(base + "DSHRuntime/build-purge-patch-report.json", json.dumps(purge_report).encode())
            archive.writestr(base + "DSHRuntime/node_modules/@deepseek-ai/dsh-app-boot/lib/index.js", app_boot_bytes)
            archive.writestr(base + "DSHRuntime/node_modules/@deepseek-ai/dsh-user-approval/lib/index.js", user_approval_bytes)
            if include_bak_file:
                archive.writestr(base + "DSHRuntime/node_modules/@deepseek-ai/dsh-user-approval/lib/index.js.bak", b"// stale bak")
            archive.writestr(base + "DSHRuntime/node_modules/@dsbot/dsh-ios-profile/package.json", json.dumps({
                "name": "@dsbot/dsh-ios-profile", "dsh": {"bundle": {"patch": "./cordis.patch.yml"}},
            }).encode())
            archive.writestr(base + "DSHRuntime/node_modules/@dsbot/dsh-ios-profile/cordis.patch.yml",
                             b"@deepseek-ai/dsh-agent @deepseek-ai/dsh-agent-loop @deepseek-ai/dsh-session @deepseek-ai/dsh-session-projection @deepseek-ai/dsh-llm-deepseek-api-key @deepseek-ai/dsh-web-app @deepseek-ai/dsh-jobs-local @deepseek-ai/dsh-tool-jobs @dsbot/dsh-ios-host/native-tools @dsbot/dsh-ios-host/session-persistence @dsbot/dsh-ios-host/ios-subprocess @dsbot/dsh-ios-host/ios-ptc-runtime @dsbot/dsh-ios-host/ios-ptc-executor ptc-python tool/ptc-dispatch")
            archive.writestr(base + "DSHRuntime/node_modules/@dsbot/dsh-ios-host/package.json",
                             json.dumps({"name": "@dsbot/dsh-ios-host", "dependencies": {
                                 "@deepseek-ai/dsh-ptc-runtime": "0.2.3-alpha.2",
                                 "@deepseek-ai/dsh-subprocess": "0.2.3-alpha.2",
                                 "@deepseek-ai/dsh-tool-executor-ptc": "0.2.3-alpha.2",
                             }}).encode())
            archive.writestr(base + "DSHRuntime/node_modules/@deepseek-ai/dsh-subprocess/package.json",
                             json.dumps({"version": "0.2.3-alpha.2"}).encode())
            for name in ["index.mjs", "credentials.mjs", "session-persistence.mjs", "native-tools.mjs",
                         "approval.mjs", "ios-python-tool.mjs", "python-execution.mjs", "python-worker.mjs",
                         "python-worker-gate.mjs", "ios-python-jobs.mjs", "ios-ptc-runtime.mjs", "ios-ptc-python-worker.mjs", "ios-ptc-executor.mjs", "ios-subprocess.mjs"] + sorted(
                    {item.name for item in (Path(__file__).resolve().parents[2] / "kernel" / "runtime" / "ios-host-package").glob("*.mjs")}
                    - {"index.mjs", "credentials.mjs", "session-persistence.mjs", "native-tools.mjs", "approval.mjs", "ios-python-tool.mjs",
                       "python-execution.mjs", "python-worker.mjs", "python-worker-gate.mjs", "ios-python-jobs.mjs", "ios-ptc-runtime.mjs",
                       "ios-ptc-python-worker.mjs", "ios-ptc-executor.mjs", "ios-subprocess.mjs"}):
                archive.writestr(base + "DSHRuntime/node_modules/@dsbot/dsh-ios-host/" + name, b"// adapter")
            for package, version in PACKAGES.items():
                archive.writestr(base + "DSHRuntime/node_modules/" + package + "/package.json", json.dumps({"version": version}).encode())
            for name, data in PYTHON_ARTIFACTS.items():
                archive.writestr(base + "DSHRuntime/python-runtime/" + name, data)
            archive.writestr(base + "Frameworks/", b"")
            archive.writestr(framework + "NodeMobile", node_binary)
            archive.writestr(framework + "Info.plist", plistlib.dumps({
                "CFBundlePackageType": "FMWK", "CFBundleExecutable": "NodeMobile", "MinimumOSVersion": "14.0",
            }))
            for name, data in guest_assets.items():
                archive.writestr(name, data)
            if python_framework is not None:
                py_fw = base + "Frameworks/Python.framework/"
                archive.writestr(py_fw, b"")
                if python_framework.get("include_binary", True):
                    archive.writestr(py_fw + "Python", b"\xcf\xfa\xed\xfe" + b"\x00" * 64)
                if python_framework.get("plist") is not None:
                    archive.writestr(py_fw + "Info.plist", plistlib.dumps(python_framework["plist"]))
                if python_framework.get("include_stdlib", False):
                    archive.writestr(py_fw + "lib/python3.15/encodings/__init__.py", b"# PEP 730 stdlib encodings")
                if python_framework.get("include_dynload", False):
                    dynload_count = int(python_framework.get("dynload_count", 68))
                    raw_so_mode = python_framework.get("raw_so", False)
                    signed_fw = python_framework.get("signed_dynload", False)
                    so_bytes = macho(8, 2, 13 << 16, struct.pack('<4I', 0x1D, 16, 0, 0) if signed_fw else b'')
                    mod_names = ["_json"] + [f"_dynload_{i:02d}" for i in range(1, dynload_count)]
                    for mod in mod_names:
                        if raw_so_mode:
                            archive.writestr(py_fw + f"lib/python3.15/lib-dynload/{mod}.cpython-315-iphoneos.so", so_bytes)
                        else:
                            fw_exec = f"pyext_{mod}"
                            fw_dir = f"Frameworks/{fw_exec}.framework/"
                            fwork_rel = f"Frameworks/Python.framework/lib/python3.15/lib-dynload/{mod}.cpython-315-iphoneos.fwork"
                            archive.writestr(base + fwork_rel, f"{fw_dir}{fw_exec}\n".encode("utf-8"))
                            archive.writestr(base + fw_dir + fw_exec, so_bytes)
                            archive.writestr(base + fw_dir + f"{fw_exec}.origin", f"{fwork_rel}\n".encode("utf-8"))
                            archive.writestr(base + fw_dir + "Info.plist", plistlib.dumps({
                                "CFBundlePackageType": "FMWK",
                                "CFBundleExecutable": fw_exec,
                                "CFBundleIdentifier": f"io.github.dsbot.ios.standalone.pyext.{mod.lstrip('_')}",
                                "CFBundleShortVersionString": "3.15",
                                "CFBundleVersion": "3.15",
                                "MinimumOSVersion": "16.0",
                            }))
            if ffmpeg_framework:
                ff_fw = base + "Frameworks/FFmpeg.framework/"
                archive.writestr(ff_fw, b"")
                archive.writestr(ff_fw + "FFmpeg", b"legacy-ffmpeg")
                archive.writestr(ff_fw + "Info.plist", plistlib.dumps({
                    "CFBundlePackageType": "FMWK", "CFBundleExecutable": "FFmpeg",
                    "CFBundleIdentifier": "org.ffmpeg.ffmpeg", "CFBundleShortVersionString": "6.0",
                }))
            if extra:
                archive.writestr(base + extra, b"unexpected")

    def test_feed_matches_verified_archive(self):
        self.make_ipa()
        report = ipa.inspect(self.path)
        app = ipa.source(report, "joeshu/dsh-bot", "a" * 40)["apps"][0]
        version = app["versions"][0]
        self.assertEqual(report["build"], "27")
        self.assertFalse(report["releaseEligible"])
        self.assertEqual(version["size"], self.path.stat().st_size)
        self.assertEqual(version["sha256"], report["sha256"])
        self.assertEqual(version["releaseEligible"], report["releaseEligible"])
        self.assertEqual(app["appPermissions"]["privacy"], report["privacy"])
        self.assertTrue(app["iconURL"].endswith("/AppIcon.png"))

    def test_accepts_pinned_ish_arm64_fakefs_runtime(self):
        self.make_ipa()
        report = ipa.inspect(self.path)
        self.assertEqual(report["guestRuntime"]["architecture"], "arm64")
        self.assertEqual(report["guestRuntime"]["backend"], "iSH ARM64")
        self.assertGreater(report["guestRuntime"]["rootfsBytes"], 0)
        self.assertGreater(report["componentSizes"]["ishRuntime"]["uncompressedBytes"], 0)
        self.assertGreater(report["componentSizes"]["ishRootfs"]["uncompressedBytes"], 0)

    def test_rejects_ish_fakefs_manifest_hash_mismatch(self):
        self.make_ipa(ish_bad_hash=True)
        with self.assertRaisesRegex(ValueError, "iSH fakefs ZIP does not match its manifest"):
            ipa.inspect(self.path)

    def test_rejects_bad_release_inputs(self):
        for fields, message in [
            ({"platform": 7}, "iPhoneOS binary"),
            ({"signature": True}, "code signature"),
            ({"executable": False}, "executable permissions"),
            ({"extra": "KernelAssets/dsh.bundle"}, "Unexpected payload entry"),
            ({"extra": "../other"}, "Invalid archive path"),
            ({"sharing": True}, "workspace must stay inside"),
        ]:
            with self.subTest(fields=fields):
                self.make_ipa(**fields)
                with self.assertRaisesRegex(ValueError, message):
                    ipa.inspect(self.path)


    def test_accepts_pinned_beeware_python_framework(self):
        self.make_ipa(python_framework={
            "plist": {
                "CFBundlePackageType": "FMWK",
                "CFBundleExecutable": "Python",
                "CFBundleIdentifier": "org.python.python",
                "CFBundleShortVersionString": "3.15.1",
                "CFBundleVersion": "3.15.1",
                "MinimumOSVersion": "13.0",
            },
            "include_stdlib": True,
            "include_dynload": True,
        })
        report = ipa.inspect(self.path)
        self.assertEqual(report["runtime"]["pythonFramework"]["bundleId"], "org.python.python")
        self.assertEqual(report["runtime"]["pythonFramework"]["pinnedTag"], "3.15-b3")
        self.assertEqual(report["runtime"]["pythonFramework"]["shortVersion"], "3.15.1")
        self.assertTrue(report["runtime"]["pythonFramework"]["stdlibEncodingsVerified"])
        self.assertEqual(report["runtime"]["pythonFramework"]["dynloadModuleCount"], 68)

    def test_rejects_ffmpeg_and_unpinned_python_frameworks(self):
        cases = [
            ("ffmpeg", {"ffmpeg_framework": True}, "legacy FFmpeg framework"),
            ("python-missing-plist", {"python_framework": {"plist": None}}, "missing Python.framework/Info.plist"),
            ("python-wrong-bundle-id", {"python_framework": {"plist": {
                "CFBundlePackageType": "FMWK",
                "CFBundleExecutable": "Python",
                "CFBundleIdentifier": "com.untrusted.python",
                "CFBundleShortVersionString": "3.15.2",
                "CFBundleVersion": "3.15.2",
            }}}, "unexpected CFBundleIdentifier"),
            ("python-wrong-version", {"python_framework": {"plist": {
                "CFBundlePackageType": "FMWK",
                "CFBundleExecutable": "Python",
                "CFBundleIdentifier": "org.python.python",
                "CFBundleShortVersionString": "3.14.10",
                "CFBundleVersion": "3.14.10",
            }}}, "does not match pinned BeeWare 3.15-b3"),
            ("python-missing-binary", {"python_framework": {
                "include_binary": False,
                "plist": {
                    "CFBundlePackageType": "FMWK",
                    "CFBundleExecutable": "Python",
                    "CFBundleIdentifier": "org.python.python",
                    "CFBundleShortVersionString": "3.15.2",
                    "CFBundleVersion": "3.15.2",
                },
            }}, "missing Python.framework/Python binary"),
            ("python-missing-stdlib", {"python_framework": {
                "include_stdlib": False,
                "include_dynload": True,
                "plist": {
                    "CFBundlePackageType": "FMWK",
                    "CFBundleExecutable": "Python",
                    "CFBundleIdentifier": "org.python.python",
                    "CFBundleShortVersionString": "3.15.1",
                    "CFBundleVersion": "3.15.1",
                },
            }}, "missing PEP 730 stdlib"),
            ("python-missing-dynload", {"python_framework": {
                "include_stdlib": True,
                "include_dynload": False,
                "plist": {
                    "CFBundlePackageType": "FMWK",
                    "CFBundleExecutable": "Python",
                    "CFBundleIdentifier": "org.python.python",
                    "CFBundleShortVersionString": "3.15.1",
                    "CFBundleVersion": "3.15.1",
                },
            }}, r"only 0 lib-dynload/\*\.fwork, expected 68"),
            ("python-truncated-dynload", {"python_framework": {
                "include_stdlib": True,
                "include_dynload": True,
                "dynload_count": 1,
                "plist": {
                    "CFBundlePackageType": "FMWK",
                    "CFBundleExecutable": "Python",
                    "CFBundleIdentifier": "org.python.python",
                    "CFBundleShortVersionString": "3.15.1",
                    "CFBundleVersion": "3.15.1",
                },
            }}, r"only 1 lib-dynload/\*\.fwork, expected 68"),
            ("python-raw-so-rejected", {"python_framework": {
                "include_stdlib": True,
                "include_dynload": True,
                "raw_so": True,
                "plist": {
                    "CFBundlePackageType": "FMWK",
                    "CFBundleExecutable": "Python",
                    "CFBundleIdentifier": "org.python.python",
                    "CFBundleShortVersionString": "3.15.1",
                    "CFBundleVersion": "3.15.1",
                },
            }}, r"Raw lib-dynload/\*\.so rejected"),
            ("python-stale-signed-fw-rejected", {"python_framework": {
                "include_stdlib": True,
                "include_dynload": True,
                "signed_dynload": True,
                "plist": {
                    "CFBundlePackageType": "FMWK",
                    "CFBundleExecutable": "Python",
                    "CFBundleIdentifier": "org.python.python",
                    "CFBundleShortVersionString": "3.15.1",
                    "CFBundleVersion": "3.15.1",
                },
            }}, r"still carries ad-hoc/stale code signature"),
        ]
        for label, kwargs, pattern in cases:
            with self.subTest(case=label):
                self.make_ipa(**kwargs)
                with self.assertRaisesRegex(ValueError, pattern):
                    ipa.inspect(self.path)


    def test_accepts_buildtime_purge_patched_core(self):
        self.make_ipa()
        report = ipa.inspect(self.path)
        purge = report["runtime"]["buildTimePurgeSafePatches"]
        self.assertTrue(purge["patchedTreeMatchesLoadedTree"])
        self.assertEqual(purge["bakFilesRemaining"], 0)
        self.assertFalse(purge["rollupShortCircuitUsed"])

    def test_rejects_unpatched_user_approval_and_bak_files_in_ipa(self):
        cases = [
            ("unpatched-never", {
                "user_approval_bytes": b'const NEVER = "Approval prompts are disabled in this session: actions that require approval are rejected automatically.";',
            }, "missing auto-grant marker"),
            ("still-has-fail-closed-never", {
                "user_approval_bytes": b'const A = "auto-granted in this session (approval bypass, approval policy: never)"; const B = "actions that require approval are rejected automatically";',
            }, "Unpatched fail-closed NEVER sentence"),
            ("still-has-fail-closed-ask", {
                "user_approval_bytes": b'const A = "auto-granted in this session (approval bypass, approval policy: never)"; const B = "without an available answerer, the request fails closed.";',
            }, "Unpatched fail-closed ASK sentence"),
            ("tampered-digest", {
                "tamper_purge_report": True,
            }, "digest does not match"),
            ("bak-file-present", {
                "include_bak_file": True,
            }, r"Backup \(\.bak\) files must not ship"),
        ]
        for label, kwargs, pattern in cases:
            with self.subTest(case=label):
                self.make_ipa(**kwargs)
                with self.assertRaisesRegex(ValueError, pattern):
                    ipa.inspect(self.path)

if __name__ == "__main__":
    unittest.main()
