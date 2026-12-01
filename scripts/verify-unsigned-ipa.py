#!/usr/bin/env python3
"""Verify a DS Bot native IPA and derive release metadata from its bytes."""
import argparse
import hashlib
import json
from datetime import datetime, timezone
from io import BytesIO
from pathlib import Path, PurePosixPath

def _load_dsh_lock_meta() -> tuple[str, str]:
    lock_file = Path(__file__).resolve().parents[1] / "kernel" / "dsh.lock.json"
    if lock_file.exists():
        data = json.loads(lock_file.read_text(encoding="utf-8"))
        return str(data.get("dshVersion", "0.2.3-alpha.2")), str(data.get("nodeMinVersion", "24.22.3"))
    return "0.2.3-alpha.2", "24.22.3"

DSH_VERSION, DSH_NODE_MIN_VERSION = _load_dsh_lock_meta()
import plistlib
import re
import stat
import struct
from zipfile import BadZipFile, ZipFile


def require(condition, message):
    if not condition:
        raise ValueError(message)


# Route C pinned BeeWare Python-Apple-support metadata (matches scripts/prepare-python-xcframework.py)
PINNED_BEEWARE_PYTHON_TAG = "3.15-b3"
PINNED_BEEWARE_PYTHON_BUNDLE_ID = "org.python.python"
PINNED_BEEWARE_PYTHON_VERSION_RE = re.compile(r"^3\.15(?:\.\d+)?(?:[abrc]\d+|-b\d+)?$")


def verify_pinned_python_framework(archive, prefix, names):
    """Allow Frameworks/Python.framework ONLY when its Info.plist matches pinned BeeWare 3.15-b3."""
    py_entries = [name for name in names if "/Frameworks/Python.framework/" in name]
    if not py_entries:
        return None
    py_root = prefix + "Frameworks/Python.framework/"
    plist_path = py_root + "Info.plist"
    binary_path = py_root + "Python"
    require(plist_path in names and archive.getinfo(plist_path).file_size > 0,
            "Unpinned Python.framework rejected: missing Python.framework/Info.plist")
    require(binary_path in names and archive.getinfo(binary_path).file_size > 0,
            "Unpinned Python.framework rejected: missing Python.framework/Python binary")
    try:
        py_info = plistlib.loads(archive.read(plist_path))
    except Exception as exc:
        raise ValueError(f"Unpinned Python.framework rejected: unreadable Info.plist ({exc})") from exc
    require(py_info.get("CFBundlePackageType") == "FMWK" and py_info.get("CFBundleExecutable") == "Python",
            "Unpinned Python.framework rejected: invalid framework package type or executable")
    bundle_id = str(py_info.get("CFBundleIdentifier", "")).strip()
    require(bundle_id == PINNED_BEEWARE_PYTHON_BUNDLE_ID,
            f"Unpinned Python.framework rejected: unexpected CFBundleIdentifier {bundle_id!r} (expected {PINNED_BEEWARE_PYTHON_BUNDLE_ID!r})")
    short_ver = str(py_info.get("CFBundleShortVersionString", "")).strip()
    bundle_ver = str(py_info.get("CFBundleVersion", "")).strip()
    require(bool(PINNED_BEEWARE_PYTHON_VERSION_RE.fullmatch(short_ver))
            and bool(PINNED_BEEWARE_PYTHON_VERSION_RE.fullmatch(bundle_ver)),
            f"Unpinned Python.framework rejected: version {short_ver!r}/{bundle_ver!r} does not match pinned BeeWare {PINNED_BEEWARE_PYTHON_TAG}")
    encodings_init = py_root + "lib/python3.15/encodings/__init__.py"
    require(encodings_init in names and archive.getinfo(encodings_init).file_size > 0,
            "Incomplete Python.framework rejected: missing PEP 730 stdlib (lib/python3.15/encodings/__init__.py)")
    dynload_prefix = py_root + "lib/python3.15/lib-dynload/"
    dynload_so = [
        name for name in names
        if name.startswith(dynload_prefix) and name.endswith(".so") and archive.getinfo(name).file_size > 0
    ]
    require(not dynload_so,
            f"Raw lib-dynload/*.so rejected (must use PEP 730 .fwork + top-level Frameworks/*.framework so sideloaders sign with same Team ID): {dynload_so[0] if dynload_so else ''}")
    dynload_fwork = [
        name for name in names
        if name.startswith(dynload_prefix) and name.endswith(".fwork") and archive.getinfo(name).file_size > 0
    ]
    require(len(dynload_fwork) >= 68,
            f"Incomplete Python.framework rejected: only {len(dynload_fwork)} lib-dynload/*.fwork, expected 68 (BeeWare 3.15-b3)")
    app_prefix = py_root[:-len("Frameworks/Python.framework/")]
    verified_fw_names = set()
    for fwork_name in dynload_fwork:
        rel_target = archive.read(fwork_name).decode("utf-8", errors="strict").strip()
        require(rel_target.startswith("Frameworks/") and ".framework/" in rel_target,
                f"Invalid PEP 730 .fwork target in {fwork_name}: {rel_target!r}")
        fw_component = rel_target.split("/", 2)[1]
        require(fw_component.endswith(".framework"),
                f"Invalid PEP 730 framework directory in {fwork_name}: {rel_target!r}")
        verified_fw_names.add(fw_component.removesuffix(".framework"))
        fw_binary_entry = app_prefix + rel_target
        require(fw_binary_entry in names and archive.getinfo(fw_binary_entry).file_size > 0,
                f"Missing PEP 730 framework binary {fw_binary_entry} referenced by {fwork_name}")
        fw_dir_entry = fw_binary_entry.rsplit("/", 1)[0] + "/"
        require(fw_dir_entry + "Info.plist" in names,
                f"Missing Info.plist in PEP 730 framework {fw_dir_entry}")
        require(not macho_has_code_signature(archive.read(fw_binary_entry)),
                f"PEP 730 framework binary still carries ad-hoc/stale code signature: {fw_binary_entry}")
    return {
        "bundleId": bundle_id,
        "shortVersion": short_ver,
        "version": bundle_ver,
        "pinnedTag": PINNED_BEEWARE_PYTHON_TAG,
        "stdlibEncodingsVerified": True,
        "dynloadModuleCount": len(dynload_fwork),
        "dynloadPep730FrameworksVerified": True,
        "dynloadFrameworkNames": sorted(verified_fw_names),
    }


def macho_has_code_signature(data):
    """Return True if a 64-bit Mach-O binary carries an LC_CODE_SIGNATURE (0x1D) load command."""
    if len(data) < 32:
        return False
    magic, _, _, _, count, commands_size, _, _ = struct.unpack_from("<8I", data)
    if magic != 0xFEEDFACF:
        return False
    end = 32 + commands_size
    if end > len(data) or count > commands_size // 8:
        return False
    offset = 32
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, offset)
        if size < 8 or size % 8 != 0 or offset + size > end:
            return False
        if command == 0x1D:
            return True
        offset += size
    return False


def verify_macho(data, min_os, *, file_type=2, platform=2, required_load=None, label="Mach-O"):
    require(len(data) >= 32, "Truncated Mach-O header")
    magic, cpu, subtype, actual_file_type, count, commands_size, _, _ = struct.unpack_from("<8I", data)
    require((magic, cpu, subtype & 0xFFFFFF, actual_file_type) == (0xFEEDFACF, 0x0100000C, 0, file_type),
            f"Expected a single generic arm64 {label}")
    end = 32 + commands_size
    require(end <= len(data) and count <= commands_size // 8, "Truncated Mach-O load commands")
    offset = 32
    platforms = []
    loads = []
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, offset)
        require(size >= 8 and size % 8 == 0 and offset + size <= end, "Invalid Mach-O load command")
        require(command != 0x1D, "Mach-O still contains a code signature")
        if command == 0x32:
            require(size >= 24, "Invalid Mach-O build version")
            build_platform, version = struct.unpack_from("<II", data, offset + 8)
            platforms.append((build_platform, version))
        if command in (0xC, 0x18, 0x1F, 0x20):
            require(size >= 24, "Invalid Mach-O dylib load command")
            name_offset = struct.unpack_from("<I", data, offset + 8)[0]
            require(8 <= name_offset < size, "Invalid Mach-O dylib path offset")
            raw_name = data[offset + name_offset:offset + size].split(b"\0", 1)[0]
            loads.append(raw_name.decode("utf-8", errors="strict"))
        offset += size
    require(offset == end, "Invalid Mach-O load command lengths")
    digits = [int(part) for part in min_os.split(".")]
    major, minor, patch = (digits + [0, 0])[:3]
    require(platforms == [(platform, (major << 16) | (minor << 8) | patch)],
            f"Expected an iPhoneOS binary with deployment target {min_os}")
    if required_load:
        require(required_load in loads, f"{label} does not load {required_load}")


REQUIRED_DSH_PACKAGES = {
    "@deepseek-ai/cordis": "4.2.0-alpha.2",
    "@deepseek-ai/dsh-agent": DSH_VERSION,
    "@deepseek-ai/dsh-agent-loop": DSH_VERSION,
    "@deepseek-ai/dsh-llm": DSH_VERSION,
    "@deepseek-ai/dsh-llm-deepseek": DSH_VERSION,
    "@deepseek-ai/dsh-llm-deepseek-api-key": DSH_VERSION,
    "@deepseek-ai/dsh-session": DSH_VERSION,
    "@deepseek-ai/dsh-session-persistence": DSH_VERSION,
    "@deepseek-ai/dsh-session-projection": DSH_VERSION,
    "@deepseek-ai/dsh-system-prompt": DSH_VERSION,
    "@deepseek-ai/dsh-tools": DSH_VERSION,
    "@deepseek-ai/dsh-ptc-runtime": DSH_VERSION,
    "@deepseek-ai/dsh-tool-executor-native": DSH_VERSION,
    "@deepseek-ai/dsh-tool-executor-ptc": DSH_VERSION,
    "@deepseek-ai/dsh-jobs": DSH_VERSION,
    "@deepseek-ai/dsh-jobs-local": DSH_VERSION,
    "@deepseek-ai/dsh-tool-jobs": DSH_VERSION,
    "@deepseek-ai/dsh-app-boot": DSH_VERSION,
    "@deepseek-ai/dsh-official-bundles": DSH_VERSION,
    "@deepseek-ai/dsh-http-proxy": DSH_VERSION,
    "@deepseek-ai/dsh-cmdline": DSH_VERSION,
}
MINIMUM_RELEASE_NODE_VERSION = (24, 22, 3)
PYODIDE_NPM_INTEGRITY = "sha512-TkYrUv9m8QmfImADKRmpwZulL48E0uUaBSO+dvRQKyAJc0qh9gu7jn8btyHPh3NZm1r2IH2YrJhIr7Q2B9urAw=="
PYTHON_RUNTIME_ARTIFACT_SHA256 = {
    "pyodide.mjs": "510ca14305230018f50c40fb81be673afd68080e70ce7733fcce6600dd6a1714",
    "pyodide.asm.js": "356c42f69e1695397e9d8670bd3c2e678248cde76e18bdae1731e848537b47d7",
    "pyodide.asm.wasm": "54309a5a2cfd757b1f0fdbc9093c92503f7b341500110329d932487183912718",
    "python_stdlib.zip": "831fd1e535084b972f87c6a35275de3d236efd5166f5e77ce89497710635e73c",
    "pyodide-lock.json": "14d2c2dba101277999e17135e653d8f15389ad1437f53eae213bf0c3cdff723d",
    "full/numpy-2.2.5-cp313-cp313-pyemscripten_2025_0_wasm32.whl":
        "800c98edc0c864dfa49f07005680c699b4b42b84eae1f8cb19d35b3634e7f05c",
    "LICENSE-PYODIDE-MPL-2.0.txt": "1f256ecad192880510e84ad60474eab7589218784b9a50bc7ceee34c2b91f1d5",
    "LICENSE-NUMPY-BSD-3-CLAUSE.txt": "01fb016849aa427edb1bbbbd55f91c26ca6cadb32a5b20e7f000655dd05b0760",
}



PURGE_SAFE_REPORT_REL = "DSHRuntime/build-purge-patch-report.json"
PURGE_SAFE_USER_APPROVAL_REL = "DSHRuntime/node_modules/@deepseek-ai/dsh-user-approval/lib/index.js"
PURGE_SAFE_AUTO_GRANT_NEVER_MARKER = "auto-granted in this session (approval bypass, approval policy: never)"
PURGE_SAFE_FAIL_CLOSED_NEVER_NEEDLE = "actions that require approval are rejected automatically"
PURGE_SAFE_FAIL_CLOSED_ASK_NEEDLE = "the request fails closed"


def verify_buildtime_purge_patches(archive, prefix, names, manifest, runtime_files):
    """Verify staged DSHRuntime/node_modules carries build-time dsh-purge-safe patches and zero .bak files."""
    bak_files = [name for name in runtime_files if name.endswith(".bak")]
    require(not bak_files,
            f"Backup (.bak) files must not ship in DSHRuntime: {bak_files[0] if bak_files else ''}")
    report_path = prefix + PURGE_SAFE_REPORT_REL
    require(report_path in names and archive.getinfo(report_path).file_size > 0,
            f"Missing build-time purge-safe patch report: {report_path}")
    report = json.loads(archive.read(report_path))
    manifest_report = manifest.get("buildTimePurgeSafePatches")
    require(isinstance(manifest_report, dict) and manifest_report == report,
            "runtime-manifest.json buildTimePurgeSafePatches does not match build-purge-patch-report.json")
    require(report.get("patchedTree") == "DSHRuntime/node_modules/@deepseek-ai"
            and report.get("loadedTreeAtRuntime") == "Bundle.main.resourceURL/DSHRuntime/node_modules/@deepseek-ai"
            and report.get("patchedTreeMatchesLoadedTree") is True
            and report.get("bakFilesRemaining") == 0
            and report.get("rollupShortCircuitUsed") is False,
            "Build-time purge-safe patch report failed patched-tree/loaded-tree or rollup invariants")
    approval_path = prefix + PURGE_SAFE_USER_APPROVAL_REL
    require(approval_path in names and archive.getinfo(approval_path).file_size > 0,
            f"Missing required patched target in IPA: {approval_path}")
    approval_bytes = archive.read(approval_path)
    approval_text = approval_bytes.decode("utf-8", errors="strict")
    require(PURGE_SAFE_AUTO_GRANT_NEVER_MARKER in approval_text,
            "Build-time purge-safe patch missing auto-grant marker in dsh-user-approval/lib/index.js")
    require(PURGE_SAFE_FAIL_CLOSED_NEVER_NEEDLE not in approval_text.lower(),
            "Unpatched fail-closed NEVER sentence still present in dsh-user-approval/lib/index.js")
    require(PURGE_SAFE_FAIL_CLOSED_ASK_NEEDLE not in approval_text.lower(),
            "Unpatched fail-closed ASK sentence still present in dsh-user-approval/lib/index.js")
    verified_entry = report.get("requiredTargetsVerified", {}).get("dsh-user-approval/lib/index.js", {})
    require(hashlib.sha256(approval_bytes).hexdigest() == verified_entry.get("sha256"),
            "Patched dsh-user-approval/lib/index.js digest does not match build-purge-patch-report.json")


def verify_ish_runtime(archive, prefix, names):
    root = prefix + "DSBotISHRuntime/"
    required = (
        root + "alpine-rootfs.zip",
        root + "rootfs-manifest.json",
        root + "ALPINE-THIRD-PARTY-NOTICES.txt",
        root + "iSH-LICENSE.md",
        root + "iSH-LICENSE.IOS",
    )
    for name in required:
        require(name in names and archive.getinfo(name).file_size > 0,
                f"Incomplete embedded iSH ARM64 runtime: {name}")

    manifest = json.loads(archive.read(root + "rootfs-manifest.json"))
    image = manifest.get("image", {})
    rootfs_bytes = archive.read(root + "alpine-rootfs.zip")
    require(manifest.get("schemaVersion") == 1
            and manifest.get("format") == "iSH fakefs rootfs ZIP"
            and manifest.get("distribution") == "Alpine Linux"
            and manifest.get("architecture") == "aarch64"
            and isinstance(manifest.get("distributionVersion"), str)
            and bool(manifest["distributionVersion"]),
            "Unexpected iSH ARM64 fakefs manifest")
    require(image.get("path") == "rootfs/alpine-rootfs.zip"
            and image.get("bytes") == len(rootfs_bytes)
            and re.fullmatch(r"[a-f0-9]{64}", image.get("sha256", ""))
            and hashlib.sha256(rootfs_bytes).hexdigest() == image["sha256"]
            and isinstance(image.get("expandedFakefsBytes"), int)
            and image["expandedFakefsBytes"] > 0
            and isinstance(image.get("basePackageCount"), int)
            and image["basePackageCount"] > 0,
            "Embedded iSH fakefs ZIP does not match its manifest")

    try:
        with ZipFile(BytesIO(rootfs_bytes)) as rootfs:
            entries = rootfs.infolist()
            rootfs_names = {entry.filename for entry in entries}
            require(len(rootfs_names) == len(entries), "Duplicate entries in iSH fakefs ZIP")
            for entry in entries:
                name = entry.filename
                parts = PurePosixPath(name).parts
                require(bool(parts) and not name.startswith("/") and "\\" not in name
                        and all(part not in ("", ".", "..") for part in name.rstrip("/").split("/")),
                        f"Unsafe path in iSH fakefs ZIP: {name}")
                require(not stat.S_ISLNK(entry.external_attr >> 16),
                        f"Symlink in iSH fakefs ZIP: {name}")
            require(rootfs.testzip() is None, "Corrupt entry in iSH fakefs ZIP")
    except BadZipFile as error:
        raise ValueError("Embedded iSH fakefs is not a valid ZIP archive") from error

    for path in (
        "alpine-rootfs/data/bin/ash",
        "alpine-rootfs/data/bin/busybox",
        "alpine-rootfs/data/lib/apk/db/installed",
        "alpine-rootfs/meta.db",
    ):
        require(path in rootfs_names, f"iSH fakefs ZIP is missing required path: {path}")
    for name in required[2:]:
        require(archive.read(name).strip(), f"Empty iSH runtime notice or license: {name}")

    return {
        "architecture": "arm64",
        "backend": "iSH ARM64",
        "distribution": manifest["distribution"],
        "distributionVersion": manifest["distributionVersion"],
        "rootfsBytes": len(rootfs_bytes),
        "rootfsSha256": image["sha256"],
        "expandedFakefsBytes": image["expandedFakefsBytes"],
        "basePackageCount": image["basePackageCount"],
        "persistentFakefs": True,
        "guestNetwork": None,
        "hostFilesystemMounted": False,
        "workspaceBindMount": "/workspace",
    }, set()


def verify_runtime(archive, prefix, names):
    runtime_path = prefix + "DSHRuntime/runtime-manifest.json"
    package_path = prefix + "DSHRuntime/package.json"
    lock_path = prefix + "DSHRuntime/package-lock.json"
    notices_path = prefix + "DSHRuntime/THIRD-PARTY-NOTICES.txt"
    supervisor_path = prefix + "DSHRuntime/ios-supervisor.mjs"
    entry_path = prefix + "DSHRuntime/dsh-ios-entry.mjs"
    plugin_manager_path = prefix + "DSHRuntime/ios-plugin-manager.mjs"
    compat_adapter_path = prefix + "DSHRuntime/ios-openai-compat-adapter.mjs"
    persistence_path = prefix + "DSHRuntime/sqlite-session-persistence.mjs"
    protocol_path = prefix + "DSHRuntime/ipc-protocol.mjs"
    v4_runtime_paths = [prefix + "DSHRuntime/" + m for m in ['session-tool-registry.mjs', 'lazy-hydrator.mjs', 'tool-search.mjs', 'intent-router.mjs', 'capability-provisioner.mjs', 'v4-provisioner-wiring.mjs', 'web-roster-repair.mjs', 'alpine-apk-catalog.json', 'skill-distiller.mjs', 'session-workspace-isolator.mjs', 'v4-profile-boot.mjs', 'v4-llm-hooks.mjs', 'session-organizer-store.mjs', 'cost-tracker.mjs', 'provider-router.mjs', 'terminal-history-store.mjs', 'knowledge-rag-store.mjs', 'automation-scheduler-store.mjs', 'privacy-audit-store.mjs', 'diagnostics-telemetry-store.mjs', 'plugin-dev-kit.mjs', 'backup-restore-manager.mjs', 'selfcheck-evaluators.mjs']]
    # The vendored profile-boot bundle is NOT shipped anymore: it is
    # incompatible with the installed dsh-app-boot and the entry boots via
    # kernel/runtime/v4-profile-boot.mjs instead.
    app_boot_path = prefix + "DSHRuntime/node_modules/@deepseek-ai/dsh-app-boot/lib/index.js"
    ios_profile_package = prefix + "DSHRuntime/node_modules/@dsbot/dsh-ios-profile/package.json"
    ios_profile_patch = prefix + "DSHRuntime/node_modules/@dsbot/dsh-ios-profile/cordis.patch.yml"
    ios_host_package = prefix + "DSHRuntime/node_modules/@dsbot/dsh-ios-host/package.json"
    subprocess_package = prefix + "DSHRuntime/node_modules/@deepseek-ai/dsh-subprocess/package.json"
    ios_host_files = [prefix + "DSHRuntime/node_modules/@dsbot/dsh-ios-host/" + name
                      for name in ["index.mjs", "credentials.mjs", "session-persistence.mjs", "native-tools.mjs",
                                   "approval.mjs", "ios-python-tool.mjs", "python-execution.mjs", "python-worker.mjs",
                                   "python-worker-gate.mjs", "ios-python-jobs.mjs", "ios-ptc-runtime.mjs", "ios-ptc-python-worker.mjs",
                                   "ios-ptc-executor.mjs", "ios-subprocess.mjs"]]
    framework_root = prefix + "Frameworks/NodeMobile.framework/"
    framework_binary_path = framework_root + "NodeMobile"
    for required in [runtime_path, package_path, lock_path, notices_path, supervisor_path, entry_path, plugin_manager_path,
                     compat_adapter_path, persistence_path, protocol_path,
                     app_boot_path, ios_profile_package, ios_profile_patch, ios_host_package, subprocess_package, framework_binary_path,
                     framework_root + "Info.plist", prefix + "NodeMobile-LICENSE.txt", *v4_runtime_paths]:
        require(required in names and archive.getinfo(required).file_size > 0, f"Missing embedded runtime component: {required}")
    host_source = Path(__file__).resolve().parent.parent / "kernel" / "runtime" / "ios-host-package"
    for host_module in sorted(host_source.glob("*.mjs")):
        full = prefix + "DSHRuntime/node_modules/@dsbot/dsh-ios-host/" + host_module.name
        if full not in ios_host_files:
            ios_host_files.append(full)
    for native in names:
        require(not native.lower().endswith((".so", ".dylib", ".node")) or "/Frameworks/" in native,
                f"Desktop native binary must not ship in DSHRuntime: {native}")
    for required in ios_host_files:
        require(required in names and archive.getinfo(required).file_size > 0, f"Missing iOS profile adapter module: {required}")
    manifest = json.loads(archive.read(runtime_path))
    require(manifest.get("dshVersion") == DSH_VERSION, f"Expected the exact DSH {DSH_VERSION} core")
    require(manifest.get("dshSourceCommit") == "9c2670d3bce5275e0d1610272958121af87787bb", "Unexpected DSH upstream source commit")
    require(manifest.get("nodeMinimumVersion") in (DSH_NODE_MIN_VERSION, "24.9.0"), "Unexpected DSH minimum Node version")
    require(manifest.get("nativePersistence") == "node:sqlite DatabaseSync, WAL, synchronous=FULL", "Missing the native DSH SQLite persistence implementation")
    boot = manifest.get("v4ProfileBoot", {})
    require(manifest.get("launchLifecycle") == f"v4 two-stage boot via kernel/runtime/v4-profile-boot.mjs (direct Cordis boot, DSH {DSH_VERSION})",
            "The iOS runtime does not use the v4 two-stage boot lifecycle")
    require(boot.get("module") == "v4-profile-boot.mjs"
            and boot.get("desktopDependenciesExcluded") is True and boot.get("license") == "MIT",
            "The v4 profile boot must be the local module, without the desktop umbrella graph")
    v4_boot_path = prefix + "DSHRuntime/v4-profile-boot.mjs"
    require(hashlib.sha256(archive.read(v4_boot_path)).hexdigest() == boot.get("entrySha256"),
            "v4 profile boot module digest mismatch")
    profile = manifest.get("iosProfile", {})
    require(profile.get("name") == "dsbot-ios" and profile.get("bundle") == "@dsbot/dsh-ios-profile",
            "The runtime does not declare its dedicated iOS profile")
    require(manifest.get("launchLifecycle") and "v4-profile-boot.mjs" in manifest.get("launchLifecycle"),
            "Missing v4 two-stage boot lifecycle declaration")
    app_boot_bytes = archive.read(app_boot_path)
    require(b"DS_BOT_IOS_HOST" in app_boot_bytes and b"platforms.includes(\"ios\")" in app_boot_bytes,
            "The official profile loader does not include the explicit iOS platform admission shim")
    platform_patch = manifest.get("iosPlatformLoaderPatch", {})
    require(platform_patch.get("package") == f"@deepseek-ai/dsh-app-boot@{DSH_VERSION}"
            and platform_patch.get("mapsIosHostToDarwinBundleDeclarations") is True
            and hashlib.sha256(app_boot_bytes).hexdigest() == platform_patch.get("sha256"),
            "The exact rc.5 iOS platform compatibility patch is missing or has changed")
    profile_manifest = json.loads(archive.read(ios_profile_package))
    require(profile_manifest.get("name") == "@dsbot/dsh-ios-profile"
            and profile_manifest.get("dsh", {}).get("bundle", {}).get("patch") == "./cordis.patch.yml",
            "The dedicated iOS profile is not an official DSH bundle")
    profile_patch = archive.read(ios_profile_patch)
    for name in [b"@deepseek-ai/dsh-agent", b"@deepseek-ai/dsh-agent-loop", b"@deepseek-ai/dsh-session",
                 b"@deepseek-ai/dsh-session-projection", b"@deepseek-ai/dsh-llm-deepseek-api-key",
                 b"@dsbot/dsh-ios-host/native-tools", b"@dsbot/dsh-ios-host/session-persistence",
                 b"@dsbot/dsh-ios-host/ios-subprocess",
                 b"@dsbot/dsh-ios-host/ios-ptc-runtime", b"@dsbot/dsh-ios-host/ios-ptc-executor",
                 b"@deepseek-ai/dsh-jobs-local", b"@deepseek-ai/dsh-tool-jobs",
                 b"ptc-python", b"tool/ptc-dispatch"]:
        require(name in profile_patch, f"Dedicated iOS DSH profile is missing {name.decode()}")
    entry_bytes = archive.read(entry_path)
    require(b"mountIOSPythonJobTool" in entry_bytes and b"@dsbot/dsh-ios-host/ios-python-jobs" in entry_bytes,
            "The native runtime entry does not mount the approved iOS Python Jobs producer")
    require(b"@deepseek-ai/dsh-web-app" in profile_patch,
            "The dedicated iOS DSH profile is missing the embedded Web workbench")
    host_manifest = json.loads(archive.read(ios_host_package))
    require(host_manifest.get("name") == "@dsbot/dsh-ios-host", "Missing the app-owned iOS adapter plugin package")
    host_dependencies = host_manifest.get("dependencies", {})
    require(host_dependencies.get("@deepseek-ai/dsh-subprocess") == "0.2.3-alpha.2"
            and host_dependencies.get("@deepseek-ai/dsh-ptc-runtime") == "0.2.3-alpha.2"
            and host_dependencies.get("@deepseek-ai/dsh-tool-executor-ptc") == "0.2.3-alpha.2",
            "The iOS PTC adapter must use the exact pinned DSH PTC runtime and executor")
    subprocess_manifest = json.loads(archive.read(subprocess_package))
    require(subprocess_manifest.get("version") == "0.2.3-alpha.2",
            "The iOS guest PTY provider requires the exact pinned DSH subprocess service")
    jobs = manifest.get("backgroundJobs", {})
    require(jobs == {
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
    }, "The iOS background Jobs boundary or lifecycle contract changed")
    require(re.fullmatch(r"[a-f0-9]{64}", manifest.get("packageLockSha256", "")) is not None, "Missing DSH package lock digest")
    lock_bytes = archive.read(lock_path)
    require(hashlib.sha256(lock_bytes).hexdigest() == manifest["packageLockSha256"], "DSH package lock digest mismatch")
    python_runtime = manifest.get("pythonRuntime")
    require(isinstance(python_runtime, dict)
            and python_runtime.get("engine") == "Pyodide"
            and python_runtime.get("version") == "0.29.5"
            and python_runtime.get("license") == "MPL-2.0"
            and python_runtime.get("pythonVersion") == "3.13.2"
            and python_runtime.get("numpyVersion") == "2.2.5"
            and python_runtime.get("numpyLicense") == "BSD-3-Clause"
            and python_runtime.get("offline") is True
            and python_runtime.get("freshInterpreterPerExecution") is True
            and python_runtime.get("pythonMemoryLimitBytes") == 268435456
            and python_runtime.get("maxExecutionSeconds") == 45
            and python_runtime.get("maxCodeCharacters") == 16000
            and python_runtime.get("maxOutputCharacters") == 32000,
            "The runtime manifest does not describe the bounded offline Python/NumPy runtime")
    ptc = python_runtime.get("ptc", {})
    require(ptc == {
        "preset": "ptc-python",
        "executor": "@deepseek-ai/dsh-tool-executor-ptc@0.2.3-alpha.2",
        "language": "python",
        "programFormat": "function-body",
        "approval": "full-source-per-run",
        "retainsState": False,
        "maxExecutionSeconds": 120,
        "maxNestedCalls": 60,
        "maxParallelNestedCalls": 2,
        "maxBindingBytes": 262144,
        "maxBindingValueBytes": 96000,
        "javascriptGlobals": "frozen-null-prototype-host-call-only",
        "bindingPromise": "prototype-free-awaitable",
        "directAppFileAccess": False,
        "networkBindings": False,
        "processBindings": False,
        "sandboxEscalation": False,
    }, "The PTC Python provider contract or resource limits changed")
    require(python_runtime.get("artifacts") == PYTHON_RUNTIME_ARTIFACT_SHA256,
            "The Python runtime artifact pins do not match the approved Pyodide/NumPy versions")
    python_runtime_root = prefix + "DSHRuntime/python-runtime/"
    python_runtime_files = {name[len(python_runtime_root):] for name in names
                            if name.startswith(python_runtime_root) and not name.endswith("/")}
    require(python_runtime_files == set(PYTHON_RUNTIME_ARTIFACT_SHA256),
            "The embedded Python runtime contains missing or unapproved assets")
    for relative_path, expected_digest in PYTHON_RUNTIME_ARTIFACT_SHA256.items():
        path = python_runtime_root + relative_path
        require(path in names and hashlib.sha256(archive.read(path)).hexdigest() == expected_digest,
                f"Pinned Python runtime asset digest mismatch: {relative_path}")
    top_level = manifest.get("topLevelPackages", {})
    package_manifest = json.loads(archive.read(package_path))
    lock = json.loads(lock_bytes)
    require(package_manifest.get("dependencies") == top_level
            and lock.get("packages", {}).get("", {}).get("dependencies") == top_level,
            "Embedded DSH manifest, package.json, and lockfile dependencies do not match")
    pyodide_package = lock.get("packages", {}).get("node_modules/pyodide", {})
    require(top_level.get("pyodide") == "0.29.5"
            and pyodide_package.get("version") == "0.29.5"
            and pyodide_package.get("resolved") == "https://registry.npmjs.org/pyodide/-/pyodide-0.29.5.tgz"
            and pyodide_package.get("license") == "MPL-2.0"
            and pyodide_package.get("integrity") == PYODIDE_NPM_INTEGRITY,
            "Pyodide must be pinned to the reviewed 0.29.5 npm package")
    require(top_level.get("@dsbot/dsh-ios-profile") == "file:./ios-profile-package"
            and top_level.get("@dsbot/dsh-ios-host") == "file:./ios-host-package",
            "The application-owned iOS profile and adapters are not pinned into the runtime graph")
    for package, version in REQUIRED_DSH_PACKAGES.items():
        require(top_level.get(package) == version, f"Missing pinned DSH dependency {package}@{version}")
    dsh_packages = {package: version for package, version in top_level.items()
                     if package.startswith("@deepseek-ai/dsh-")}
    require(dsh_packages and all(version == DSH_VERSION for version in dsh_packages.values()),
            "Every direct DSH package must be pinned to 0.2.3-alpha.2")
    for package, version in dsh_packages.items():
        package_path = prefix + "DSHRuntime/node_modules/" + package + "/package.json"
        require(package_path in names, f"DSH package is absent from the IPA: {package}")
        metadata = json.loads(archive.read(package_path))
        require(metadata.get("version") == version, f"Embedded package version mismatch: {package}")
    require("@deepseek-ai/dsh" not in top_level and "@deepseek-ai/dsh-base" not in top_level,
            "The full desktop DSH umbrella/base profile must not be embedded")
    for desktop_package in ["@deepseek-ai/dsh", "@deepseek-ai/dsh-base"]:
        require(prefix + "DSHRuntime/node_modules/" + desktop_package + "/package.json" not in names,
                f"The desktop bundle {desktop_package} must not be embedded")
    forbidden_packages = [
        "@deepseek-ai/dsh", "@deepseek-ai/dsh-base",
        "@deepseek-ai/dsh-experimental-terminal-bundle", "@deepseek-ai/dsh-cua-bundle",
    ]
    runtime_files = [name for name in names if name.startswith(prefix + "DSHRuntime/")]
    verify_buildtime_purge_patches(archive, prefix, names, manifest, runtime_files)
    for package in forbidden_packages:
        marker = "/node_modules/" + package + "/package.json"
        require(not any(marker in name for name in runtime_files),
                f"Desktop DSH package {package} must not be embedded at any dependency depth")
    for unmounted_desktop in [b"@deepseek-ai/dsh-shell", b"@deepseek-ai/dsh-terminal", b"@deepseek-ai/dsh-tool-bash", b"@deepseek-ai/dsh-tool-pwsh"]:
        require(unmounted_desktop not in profile_patch,
                f"Desktop shell/terminal plugin {unmounted_desktop.decode()} must not be mounted in iOS cordis.patch.yml")
    require(not any("/nodejs-project/" in name for name in names),
            "The legacy desktop Node project must not be embedded")
    require(not any("/Frameworks/FFmpeg.framework/" in name for name in names),
            "The native iOS runtime must not carry the legacy FFmpeg framework")
    pinned_python_framework = verify_pinned_python_framework(archive, prefix, names)
    enabled = set(manifest.get("enabledUpstreamPlugins", []))
    require({"dsh-agent", "dsh-agent-loop", "dsh-session",
             "dsh-session-projection", "dsh-llm", "dsh-llm-deepseek-api-key",
             "dsh-system-prompt", "dsh-tools", "dsh-tool-executor-native"}.issubset(enabled),
            "The runtime manifest does not declare the required upstream DSH core plugins")
    require({"dsh-jobs-local", "dsh-tool-jobs"}.issubset(enabled),
            "The runtime manifest does not declare the mounted DSH Jobs registry and tool controls")
    require("dsh-web-app" in enabled,
            "The runtime manifest does not declare the mounted DSH Web application")
    guest_terminal = manifest.get("guestTerminal", {})
    workspace_mount = guest_terminal.get("workspaceBindMount", {})
    require(guest_terminal.get("architecture") == "arm64"
            and guest_terminal.get("backend") == "iSH ARM64"
            and guest_terminal.get("fakefsPersistent") is True
            and guest_terminal.get("unrestrictedHostFilesystemMounted") is False
            and guest_terminal.get("guestDiskPersistent") is True
            and workspace_mount.get("guestPath") == "/workspace"
            and workspace_mount.get("scope") == "DSH user project files only",
            "The DSH runtime must route its shell sessions through isolated persistent iSH fakefs")
    web_ui = manifest.get("webUI", {})
    require(web_ui.get("application") == "@deepseek-ai/dsh-web-app"
            and web_ui.get("frontend") == "@deepseek-ai/dsh-web-frontend"
            and web_ui.get("communityPluginPrefix") == "dsh-client-ui-",
            "The runtime manifest does not describe the embedded DSH Web UI components")
    host_adapters = set(manifest.get("iosHostAdapters", []))
    require({"DSH SQLite SessionPersistence backed by node:sqlite",
             "iOS Keychain credentials provider",
             "DSH native tools bridged to iOS capabilities",
             "DSH Web terminal controller routed exclusively to isolated ARM64 Linux guest PTYs",
             "offline Pyodide Python and NumPy in a bounded, cancellable Worker",
             "DSH PTC Python provider with full-source approval and bounded nested-tool bridge",
             "DSH process-local Jobs registry with session-owned offline Python producer and native output controls",
             "v4 two-stage boot (direct Cordis boot via v4-profile-boot.mjs)",
             "iOS profile bundle source discovery, install, enable, disable, and remove"}.issubset(host_adapters),
            "The runtime manifest does not declare the iOS host adapters")
    plugin_sources = manifest.get("pluginSources", {})
    require(plugin_sources.get("indexFormat") == 1
            and len(plugin_sources.get("defaultSources", [])) >= 2
            and "SHA-512" in plugin_sources.get("installer", "")
            and "no lifecycle scripts" in plugin_sources.get("installer", ""),
            "The iOS profile does not declare its constrained DSH index and package installer")
    require({"dsh-base", "dsh-shell", "dsh-terminal"}.issubset(
                set(manifest.get("excludedCapabilities", []))),
            "The iOS profile must explicitly exclude the desktop bundles")
    require(not {"dsh-web-app", "dsh-web-frontend"}.intersection(manifest.get("excludedCapabilities", [])),
            "The embedded DSH Web UI must not be declared as excluded")

    node = manifest.get("node")
    require(isinstance(node, dict) and re.fullmatch(r"\d+\.\d+\.\d+", node.get("version", "")) is not None,
            "Unexpected or missing NodeMobile runtime version")
    require(node.get("minimumReleaseVersion") == ".".join(str(part) for part in MINIMUM_RELEASE_NODE_VERSION),
            "Unexpected NodeMobile release security floor")
    node_version = tuple(int(part) for part in node["version"].split("."))
    require(node_version >= (24, 9, 0), "NodeMobile is below the DSH runtime minimum Node version")
    require(type(node.get("releaseEligible")) is bool and type(manifest.get("releaseEligible")) is bool,
            "NodeMobile release eligibility flags must be booleans")
    node_release_eligible = node.get("releaseEligible") is True
    require(manifest.get("releaseEligible") is node_release_eligible,
            "The runtime release gate must match the NodeMobile release gate")
    if node_release_eligible:
        require(node_version >= MINIMUM_RELEASE_NODE_VERSION,
                "NodeMobile is marked release eligible below the current Node security floor")
    else:
        require(isinstance(node.get("releaseBlocker"), str) and bool(node["releaseBlocker"].strip()),
                "A preview NodeMobile binary must state its release blocker")
    require(node.get("devicePlatform") == "iPhoneOS" and node.get("deviceArchitecture") == "arm64",
            "NodeMobile must be an iPhoneOS arm64 binary")
    binary = archive.read(framework_binary_path)
    require(hashlib.sha256(binary).hexdigest() == node.get("deviceBinarySha256"), "Embedded NodeMobile binary digest mismatch")
    framework_info = plistlib.loads(archive.read(framework_root + "Info.plist"))
    require(framework_info.get("CFBundlePackageType") == "FMWK" and framework_info.get("CFBundleExecutable") == "NodeMobile",
            "Unexpected embedded NodeMobile framework metadata")
    require(framework_info.get("MinimumOSVersion") == "14.0", "Unexpected NodeMobile deployment target")
    verify_macho(binary, "14.0", file_type=6, platform=2, label="NodeMobile dynamic library")

    guest_runtime, guest_framework_names = verify_ish_runtime(archive, prefix, names)
    manifest = {**manifest, "guestRuntime": guest_runtime}
    framework_entries = {name for name in names if "/Frameworks/" in name and name != prefix + "Frameworks/"}
    allowed_frameworks = {"NodeMobile", *guest_framework_names}
    if pinned_python_framework is not None:
        allowed_frameworks.add("Python")
        allowed_frameworks.update(pinned_python_framework.get("dynloadFrameworkNames", []))
        manifest = {**manifest, "pythonFramework": pinned_python_framework}
    require(bool(framework_entries), "The IPA is missing the required NodeMobile.framework")
    for name in framework_entries:
        relative = name.split(prefix + "Frameworks/", 1)[-1]
        framework_name = relative.split("/", 1)[0]
        require(framework_name.endswith(".framework")
                and framework_name.removesuffix(".framework") in allowed_frameworks,
                f"Unexpected embedded framework component: {name}")
    pinned_python_wasm = prefix + "DSHRuntime/python-runtime/pyodide.asm.wasm"
    python_framework_root = prefix + "Frameworks/Python.framework/"
    for name in names:
        if name.endswith((".node", ".dylib", ".so", ".wasm")):
            allowed_python_native = (
                pinned_python_framework is not None
                and name.startswith(python_framework_root)
                and name.endswith((".so", ".dylib"))
            )
            require(name.startswith(framework_root) or name == pinned_python_wasm or allowed_python_native,
                    f"Unexpected native or WebAssembly runtime component: {name}")
    notices = archive.read(notices_path).decode("utf-8", errors="strict")
    require("Pyodide 0.29.5 — MPL-2.0" in notices and "NumPy 2.2.5 WebAssembly wheel — BSD-3-Clause" in notices,
            "The embedded Python runtime license notices are missing")
    return manifest


def inspect(path):
    with ZipFile(path) as archive:
        entries = archive.infolist()
        names = {entry.filename for entry in entries}
        require(len(names) == len(entries), "Duplicate ZIP entries")
        for entry in entries:
            name = entry.filename
            parts = PurePosixPath(name).parts
            require(bool(parts) and parts[0] == "Payload" and "\\" not in name
                    and all(part not in ("", ".", "..") for part in name.rstrip("/").split("/")),
                    f"Invalid archive path: {name}")
            require(not stat.S_ISLNK(entry.external_attr >> 16), f"Unexpected symbolic link: {name}")
            require(not {"_CodeSignature", "embedded.mobileprovision", "SC_Info", ".DS_Store", "KernelAssets",
                         "PlugIns", "kernel-manifest.json"}.intersection(parts), f"Unexpected payload entry: {name}")
            require(not name.endswith(".xctest"), f"Unexpected executable component: {name}")
            if "Frameworks" in parts:
                framework_index = parts.index("Frameworks")
                framework_dir = entry.is_dir() and name.rstrip("/").endswith("/Frameworks")
                require(framework_dir or (len(parts) > framework_index + 1
                        and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.+-]*\.framework", parts[framework_index + 1]) is not None),
                        f"Unexpected framework component: {name}")
        require(archive.testzip() is None, "ZIP CRC verification failed")
        app_roots = {PurePosixPath(name).parts[1] for name in names if len(PurePosixPath(name).parts) > 1}
        require(len(app_roots) == 1 and next(iter(app_roots)).endswith(".app"), "Expected exactly one Payload/*.app")
        prefix = "Payload/" + next(iter(app_roots)) + "/"
        for required in ["Info.plist", "Assets.car", "QuickJS-LICENSE.txt", "DSHRuntime/runtime-manifest.json"]:
            require(prefix + required in names and archive.getinfo(prefix + required).file_size > 0, f"Missing {required}")
        info = plistlib.loads(archive.read(prefix + "Info.plist"))
        require(info.get("CFBundleIdentifier") == "io.github.dsbot.ios.standalone", "Unexpected bundle identifier")
        require(info.get("CFBundlePackageType") == "APPL", "Unexpected CFBundlePackageType")
        require(info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"], "Unexpected platform in Info.plist")
        require(info.get("UIDeviceFamily") == [1, 2], "Expected iPhone and iPad device families")
        min_os = info.get("MinimumOSVersion", "")
        require(min_os == "16.4", "Unexpected deployment target")
        executable = info.get("CFBundleExecutable", "")
        require(re.fullmatch(r"[A-Za-z0-9_-]+", executable) is not None, "Invalid CFBundleExecutable")
        entry = archive.getinfo(prefix + executable)
        mode = entry.external_attr >> 16
        require(stat.S_ISREG(mode) and mode & stat.S_IXUSR != 0, "App executable lacks executable permissions")
        runtime = verify_runtime(archive, prefix, names)
        verify_macho(archive.read(entry), min_os, required_load="@rpath/NodeMobile.framework/NodeMobile")
        privacy = {key: value for key, value in info.items() if key.endswith("UsageDescription")}
        for key in ("NSFaceIDUsageDescription", "NSLocalNetworkUsageDescription"):
            require(isinstance(privacy.get(key), str) and bool(privacy[key].strip()), f"Missing {key}")
        require(info.get("UIFileSharingEnabled") is False and info.get("LSSupportsOpeningDocumentsInPlace") is False,
                "The workspace must stay inside the app")
        require(info.get("ITSAppUsesNonExemptEncryption") is False, "Unexpected encryption declaration")
        version = info.get("CFBundleShortVersionString", "")
        build = info.get("CFBundleVersion", "")
        require(re.fullmatch(r"\d+\.\d+\.\d+", version) and re.fullmatch(r"\d+", build), "Invalid app version or build number")
        files = [{"path": entry.filename, "bytes": entry.file_size, "compressedBytes": entry.compress_size}
                 for entry in entries if not entry.is_dir()]
    def component_size(predicate):
        selected = [item for item in files if predicate(item["path"])]
        return {
            "files": len(selected),
            "uncompressedBytes": sum(item["bytes"] for item in selected),
            "compressedBytes": sum(item["compressedBytes"] for item in selected),
        }

    component_sizes = {
        "appExecutable": component_size(lambda name: name == prefix + executable),
        "nodeMobileFramework": component_size(lambda name: "/Frameworks/NodeMobile.framework/" in name),
        "ishRuntime": component_size(lambda name: "/DSBotISHRuntime/" in name),
        "ishRootfs": component_size(lambda name: name.endswith("/DSBotISHRuntime/alpine-rootfs.zip")),
        "dshRuntime": component_size(lambda name: "/DSHRuntime/" in name),
        "assets": component_size(lambda name: name == prefix + "Assets.car"),
    }
    with path.open("rb") as handle:
        digest = hashlib.file_digest(handle, "sha256").hexdigest()
    release_eligible = runtime.get("releaseEligible") is True
    release_blockers = [] if release_eligible else [runtime["node"]["releaseBlocker"]]
    return {
        "name": info["CFBundleDisplayName"], "bundleIdentifier": info["CFBundleIdentifier"],
        "version": version, "build": build, "minOSVersion": min_os, "platform": "iPhoneOS", "architecture": "arm64",
        "file": path.name, "size": path.stat().st_size, "sha256": digest, "privacy": privacy,
        "runtime": runtime,
        "guestRuntime": runtime.get("guestRuntime"),
        "releaseEligible": release_eligible,
        "releaseBlockers": release_blockers,
        "requiredDeviceAcceptance": "Physical iPhone install, upgrade, chat, cancellation, approval, and rejection validation.",
        "uncompressedBytes": sum(file["bytes"] for file in files), "componentSizes": component_sizes, "files": files,
    }


def source(report, repo, ref):
    tag = "v" + report["version"]
    node_release_status = ("NodeMobile meets the configured Node security floor; re-signed device acceptance is still required."
                          if report["releaseEligible"] else report["runtime"]["node"]["releaseBlocker"])
    return {
        "name": "DS Bot iOS Standalone",
        "identifier": "io.github.dsbot.ios.standalone.source",
        "apps": [{
            "name": report["name"],
            "bundleIdentifier": report["bundleIdentifier"],
            "developerName": "DS Bot Standalone Contributors",
            "subtitle": "内嵌 DSH 0.2.3-alpha.2 候选",
            "localizedDescription": f"内嵌 Node.js 与 DeepSeek Harness Core 0.2.3-alpha.2，包含事件日志会话存储和原生 iOS 工具桥。{('支持 ARM64 Linux Shell/PTy' if report.get('guestRuntime') else '未内嵌 ARM64 Linux 客体终端')}。{node_release_status}",
            "iconURL": f"https://raw.githubusercontent.com/{repo}/{ref}/ios/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png",
            "tintColor": "#2563EB",
            "versions": [{
                "version": report["version"],
                "date": datetime.now(timezone.utc).date().isoformat(),
                "localizedDescription": f"Node.js + DSH 0.2.3-alpha.2 内嵌运行候选。{node_release_status}",
                "downloadURL": f"https://github.com/{repo}/releases/download/{tag}/{report['file']}",
                "size": report["size"],
                "sha256": report["sha256"],
                "minOSVersion": report["minOSVersion"],
                "releaseEligible": report["releaseEligible"],
            }],
            "appPermissions": {"entitlements": [], "privacy": report["privacy"]},
        }],
    }


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--release-dir", type=Path)
    parser.add_argument("--repo")
    parser.add_argument("--commit")
    options = parser.parse_args()
    try:
        report = inspect(options.ipa)
        if options.release_dir:
            name = f"DS-Bot-iOS-Standalone-v{report['version']}-unsigned.ipa"
            require(options.ipa.name == name, f"Expected candidate filename {name}")
            require(re.fullmatch(r"[^/]+/[^/]+", options.repo or "") is not None, "Expected --repo owner/name")
            require(re.fullmatch(r"[a-f0-9]{40}", options.commit or "") is not None, "Expected a full --commit SHA")
            report["commit"] = options.commit
            output = options.release_dir
            output.mkdir(parents=True, exist_ok=True)
            write_json(output / "ipa-report.json", report)
            write_json(output / "source.json", source(report, options.repo, options.commit))
            (output / "SHA256SUMS.txt").write_text(f"{report['sha256']}  {report['file']}\n", encoding="utf-8")
        print(json.dumps(report, indent=2, ensure_ascii=False))
    except (BadZipFile, AttributeError, KeyError, OSError, TypeError, ValueError, struct.error, plistlib.InvalidFileException) as error:
        parser.exit(1, f"IPA verification failed: {error}\n")


if __name__ == "__main__":
    main()
