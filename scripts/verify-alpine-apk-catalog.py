#!/usr/bin/env python3
"""Validate the curated Alpine 3.23.8 aarch64 APK tool catalog (schema v1/v2).

Fail-closed rule: no package may set `installable: true` unless both a 64-char
SHA-256 digest and a pinned Alpine RSA signing key identifier are present.
"""
import json
import re
import sys
from pathlib import Path

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
VALID_RISK_TIERS = {"L0", "L1", "L2"}


def verify_catalog(catalog: dict) -> None:
    version = catalog.get("schemaVersion")
    if version not in (1, 2):
        raise ValueError(f"Unsupported catalog schemaVersion: {version!r}")
    if catalog.get("alpineRelease") != "3.23.8":
        raise ValueError("Catalog must target Alpine 3.23.8")
    if catalog.get("architecture") != "aarch64":
        raise ValueError("Catalog must target aarch64")
    if catalog.get("signaturePolicy") != "alpine-rsa-and-sha256-required":
        raise ValueError("Catalog must enforce alpine-rsa-and-sha256-required")
    packages = catalog.get("packages")
    if not isinstance(packages, list) or not packages:
        raise ValueError("Catalog must list at least one package")
    seen = set()
    for pkg in packages:
        name = pkg.get("name")
        if not isinstance(name, str) or not re.fullmatch(r"[a-z0-9][a-z0-9._+-]{0,63}", name):
            raise ValueError(f"Invalid package name: {name!r}")
        if name in seen:
            raise ValueError(f"Duplicate package entry: {name}")
        seen.add(name)
        if version >= 2:
            if not isinstance(pkg.get("dependencies"), list):
                raise ValueError(f"Package {name} missing dependencies list in schema v2")
            if pkg.get("riskTier") not in VALID_RISK_TIERS:
                raise ValueError(f"Package {name} has invalid riskTier: {pkg.get('riskTier')!r}")
            disk_mb = pkg.get("estimatedDiskMB")
            if not isinstance(disk_mb, (int, float)) or disk_mb <= 0:
                raise ValueError(f"Package {name} has invalid estimatedDiskMB: {disk_mb!r}")
        if pkg.get("installable") is True:
            sha = pkg.get("sha256")
            key = pkg.get("alpineRsaKeyId") or pkg.get("apkSignatureKey")
            if not isinstance(sha, str) or not SHA256_RE.fullmatch(sha):
                raise ValueError(f"Installable package {name} missing valid sha256")
            if not isinstance(key, str) or not key.strip():
                raise ValueError(f"Installable package {name} missing alpineRsaKeyId")


def main() -> int:
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent / "alpine-apk-catalog.json"
    data = json.loads(path.read_text(encoding="utf-8"))
    verify_catalog(data)
    print(
        f"Alpine APK catalog v{data['schemaVersion']} OK: "
        f"{len(data['packages'])} packages validated ({data['alpineRelease']}/{data['architecture']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
