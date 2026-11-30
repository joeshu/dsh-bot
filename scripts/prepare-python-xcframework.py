#!/usr/bin/env python3
"""Download, verify, and prune BeeWare Python-Apple-support Python.xcframework for iOS Route C.

Usage:
  python3 scripts/prepare-python-xcframework.py
  python3 scripts/prepare-python-xcframework.py --keep-tests   # skip stdlib pruning
  python3 scripts/prepare-python-xcframework.py --tag 3.15-b3 --sha256 <hex>

Requires outbound internet access to github.com/beeware/Python-Apple-support/releases
(run on developer macOS or GitHub Actions CI before `xcodegen generate` / `xcodebuild`).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import tarfile
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VENDOR_DIR = ROOT / "ios" / "Vendor"
DEST_XCFRAMEWORK = VENDOR_DIR / "Python.xcframework"

# Recorded from https://github.com/beeware/Python-Apple-support/releases metadata (Oct 25, 2026).
# Must be verified on first networked run in macOS/CI (offline sandbox has no outbound internet).
DEFAULT_TAG = "3.15-b3"
DEFAULT_ASSET = "Python-3.15-iOS-support.b3.tar.gz"
DEFAULT_SHA256 = "429080dcfab3778b75bbc6548cbfd754dc943cfc6092a92b72022541ff3212a0"

# Safe stdlib directories to prune on iOS (no GUI/Tk, no test suite, no pip bootstrap).
# Saves ~18-25 MB uncompressed (~10-15 MB IPA compressed).
PRUNE_STDLIB_DIRS = (
    "test",
    "tests",
    "idlelib",
    "tkinter",
    "turtledemo",
    "turtle.py",
    "ensurepip",
    "lib2to3",
    "pydoc_data",
    "__pycache__",
)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def locate_stdlib_dirs(xcframework_root: Path) -> list[Path]:
    """Locate PEP 730 stdlib directories (e.g. Python.xcframework/lib/python3.15) containing encodings/__init__.py."""
    candidates: list[Path] = []
    direct = xcframework_root / "lib" / "python3.15"
    if (direct / "encodings" / "__init__.py").is_file():
        candidates.append(direct)
    if not candidates:
        for enc_init in xcframework_root.rglob("encodings/__init__.py"):
            stdlib_dir = enc_init.parent.parent
            if stdlib_dir not in candidates:
                candidates.append(stdlib_dir)
    return candidates


def prune_stdlib(xcframework_root: Path) -> int:
    stdlib_dirs = locate_stdlib_dirs(xcframework_root)
    if not stdlib_dirs:
        raise SystemExit(
            f"PEP 730 Python stdlib (lib/python3.15/encodings/__init__.py) not found under {xcframework_root}; "
            "refusing to silently skip pruning."
        )
    removed_bytes = 0
    for stdlib in stdlib_dirs:
        for name in PRUNE_STDLIB_DIRS:
            target = stdlib / name
            if target.is_dir():
                for p in target.rglob("*"):
                    if p.is_file():
                        removed_bytes += p.stat().st_size
                shutil.rmtree(target)
            elif target.is_file():
                removed_bytes += target.stat().st_size
                target.unlink()
        for pyc in list(stdlib.rglob("*.pyc")) + list(stdlib.rglob("*.pyo")):
            removed_bytes += pyc.stat().st_size
            pyc.unlink()
    return removed_bytes


def main() -> None:
    parser = argparse.ArgumentParser(description="Prepare BeeWare Python.xcframework for DS-Bot iOS")
    parser.add_argument("--tag", default=DEFAULT_TAG, help=f"BeeWare release tag (default: {DEFAULT_TAG})")
    parser.add_argument("--asset", default=DEFAULT_ASSET, help=f"Release tarball filename (default: {DEFAULT_ASSET})")
    parser.add_argument("--sha256", default=DEFAULT_SHA256, help="Expected SHA-256 hex digest of the tarball")
    parser.add_argument("--keep-tests", action="store_true", help="Do not prune test/tkinter/idlelib from lib/python3.15")
    args = parser.parse_args()

    url = f"https://github.com/beeware/Python-Apple-support/releases/download/{args.tag}/{args.asset}"
    print(f"Downloading {url} ...")

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        tarball = tmp_path / args.asset
        req = urllib.request.Request(url, headers={"User-Agent": "ds-bot-ios-builder/1.0"})
        with urllib.request.urlopen(req, timeout=180) as resp, tarball.open("wb") as out:
            shutil.copyfileobj(resp, out)

        actual_sha = sha256_file(tarball)
        if args.sha256 and actual_sha.lower() != args.sha256.lower():
            raise SystemExit(
                f"SHA-256 mismatch for {args.asset}!\n"
                f"  expected: {args.sha256}\n"
                f"  actual:   {actual_sha}"
            )
        print(f"Verified SHA-256: {actual_sha}")

        extract_dir = tmp_path / "extracted"
        extract_dir.mkdir()
        with tarfile.open(tarball, "r:gz") as tf:
            try:
                tf.extractall(extract_dir, filter="data")
            except TypeError:
                tf.extractall(extract_dir)

        xc_candidates = list(extract_dir.rglob("Python.xcframework"))
        if not xc_candidates:
            raise SystemExit("Python.xcframework not found inside BeeWare support archive")
        src_xc = xc_candidates[0]

        VENDOR_DIR.mkdir(parents=True, exist_ok=True)
        if DEST_XCFRAMEWORK.exists():
            shutil.rmtree(DEST_XCFRAMEWORK)
        shutil.copytree(src_xc, DEST_XCFRAMEWORK, symlinks=True)

        pruned = 0 if args.keep_tests else prune_stdlib(DEST_XCFRAMEWORK)
        manifest = {
            "source": "beeware/Python-Apple-support",
            "tag": args.tag,
            "asset": args.asset,
            "tarballSha256": actual_sha,
            "prunedBytes": pruned,
        }
        (DEST_XCFRAMEWORK / "python-support-manifest.json").write_text(
            json.dumps(manifest, indent=2) + "\n", encoding="utf-8"
        )
        print(f"Staged {DEST_XCFRAMEWORK} (pruned {pruned / (1024 * 1024):.1f} MiB from stdlib)")


if __name__ == "__main__":
    main()
