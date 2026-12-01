#!/usr/bin/env python3
"""Convert BeeWare CPython 3.15 lib-dynload/*.so binaries into PEP 730 iOS Frameworks.

Why PEP 730 top-level Frameworks are required on iOS (see Python 3.15 docs §7.1.4):
- iOS sideloaders (Feather, AltStore, SideStore, Sideloadly, ESign, zsign) re-sign
  `Payload/<App>.app`, `Frameworks/*.framework`, and top-level `Frameworks/*.dylib`
  with the user's Team ID, but do NOT recurse into `Python.framework/lib/.../*.so`.
- Shipping raw `.so` files (especially ad-hoc `--sign -` signed) inside `lib-dynload`
  causes iOS dyld/amfid to reject `dlopen(_socket.cpython-315-iphoneos.so)` with
  "code signature invalid" (Team ID mismatch).
- CPython 3.15's built-in `AppleFrameworkLoader` automatically resolves `.fwork`
  redirect files in `lib-dynload/` to top-level `Frameworks/<fw>.framework/<fw>`
  bundles, which EVERY sideloader and Xcode codesign pass signs with the same Team ID.
"""
from __future__ import annotations

import argparse
import json
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path


def sanitize_bundle_id_component(name: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9-]+", "-", name).strip("-")
    return cleaned or "mod"


def convert_dynload_to_frameworks(
    app_bundle: Path,
    *,
    python_version: str = "3.15",
    bundle_id_prefix: str = "io.github.dsbot.ios.standalone.pyext",
    min_os_version: str = "16.0",
    platform: str = "iPhoneOS",
    run_darwin_tools: bool = True,
    strip_signature: bool = True,
) -> dict[str, object]:
    app_bundle = Path(app_bundle).resolve()
    frameworks_dir = app_bundle / "Frameworks"
    dynload_dir = frameworks_dir / "Python.framework" / "lib" / f"python{python_version}" / "lib-dynload"
    if not dynload_dir.is_dir():
        raise FileNotFoundError(f"Python lib-dynload directory not found: {dynload_dir}")

    so_files = sorted(p for p in dynload_dir.iterdir() if p.is_file() and p.name.endswith(".so"))
    if not so_files:
        # Check if already converted
        existing_fworks = sorted(p for p in dynload_dir.iterdir() if p.is_file() and p.name.endswith(".fwork"))
        if existing_fworks:
            return {
                "converted": 0,
                "alreadyConverted": len(existing_fworks),
                "frameworks": [p.read_text(encoding="utf-8").strip() for p in existing_fworks],
            }
        raise RuntimeError(f"No .so extension modules found in {dynload_dir}")

    install_name_tool = shutil.which("install_name_tool") if run_darwin_tools else None
    codesign_bin = shutil.which("codesign") if run_darwin_tools else None

    converted_entries: list[dict[str, str]] = []
    for so_path in so_files:
        so_name = so_path.name
        mod_stem = so_name.split(".", 1)[0]
        fw_exec = f"pyext_{mod_stem}"
        fw_name = f"{fw_exec}.framework"
        fw_dir = frameworks_dir / fw_name
        fw_bin = fw_dir / fw_exec
        fw_origin = fw_dir / f"{fw_exec}.origin"
        fw_plist = fw_dir / "Info.plist"

        fwork_name = so_name[:-3] + ".fwork"
        fwork_path = dynload_dir / fwork_name

        if fw_dir.exists():
            shutil.rmtree(fw_dir)
        fw_dir.mkdir(parents=True, exist_ok=True)

        shutil.move(str(so_path), str(fw_bin))
        fw_bin.chmod(0o755)

        if strip_signature and codesign_bin:
            subprocess.run(
                [codesign_bin, "--remove-signature", str(fw_bin)],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

        if install_name_tool:
            subprocess.run(
                [install_name_tool, "-id", f"@rpath/{fw_name}/{fw_exec}", str(fw_bin)],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )

        rel_fw_bin = f"Frameworks/{fw_name}/{fw_exec}"
        rel_fwork = f"Frameworks/Python.framework/lib/python{python_version}/lib-dynload/{fwork_name}"

        fwork_path.write_text(f"{rel_fw_bin}\n", encoding="utf-8")
        fw_origin.write_text(f"{rel_fwork}\n", encoding="utf-8")

        bundle_id = f"{bundle_id_prefix}.{sanitize_bundle_id_component(mod_stem)}"
        plist_data = {
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": fw_exec,
            "CFBundleIdentifier": bundle_id,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": fw_exec,
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": python_version,
            "CFBundleVersion": python_version,
            "CFBundleSupportedPlatforms": [platform],
            "MinimumOSVersion": min_os_version,
        }
        fw_plist.write_bytes(plistlib.dumps(plist_data))

        converted_entries.append({
            "module": mod_stem,
            "fwork": rel_fwork,
            "frameworkBinary": rel_fw_bin,
            "bundleIdentifier": bundle_id,
        })

    remaining_so = [p.name for p in dynload_dir.iterdir() if p.is_file() and p.name.endswith(".so")]
    if remaining_so:
        raise RuntimeError(f"Unexpected .so files left in lib-dynload after PEP 730 conversion: {remaining_so}")

    return {
        "converted": len(converted_entries),
        "alreadyConverted": 0,
        "entries": converted_entries,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app_bundle", type=Path, help="Path to built .app bundle")
    parser.add_argument("--python-version", default="3.15")
    parser.add_argument("--bundle-id-prefix", default="io.github.dsbot.ios.standalone.pyext")
    parser.add_argument("--min-os", default="16.0")
    parser.add_argument("--platform", default="iPhoneOS", choices=["iPhoneOS", "iPhoneSimulator"])
    parser.add_argument("--no-strip-signature", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)

    result = convert_dynload_to_frameworks(
        args.app_bundle,
        python_version=args.python_version,
        bundle_id_prefix=args.bundle_id_prefix,
        min_os_version=args.min_os,
        platform=args.platform,
        strip_signature=not args.no_strip_signature,
    )
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        print(f"Converted {result['converted']} Python lib-dynload .so modules into PEP 730 top-level Frameworks.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
