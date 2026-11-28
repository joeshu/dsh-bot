#!/usr/bin/env python3
"""Download and record the pinned Alpine ARM64 source used by iSH fakefs."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile
import urllib.parse
import urllib.request

from arm64_guest_common import ALPINE_VERSION, MINIROOTFS_ARTIFACT, sha256_file


def download_pinned_source(cache: Path) -> Path:
    spec = MINIROOTFS_ARTIFACT
    path = cache / spec["filename"]
    if path.is_file() and sha256_file(path) == spec["sha256"]:
        return path
    path.unlink(missing_ok=True)

    expected_url = urllib.parse.urlparse(spec["url"])
    if expected_url.scheme != "https" or expected_url.hostname != "dl-cdn.alpinelinux.org":
        raise RuntimeError("Refusing an untrusted Alpine source URL")
    cache.mkdir(parents=True, exist_ok=True)
    request = urllib.request.Request(spec["url"], headers={"User-Agent": "DSBot-iSH-rootfs-builder/1"})
    with urllib.request.urlopen(request, timeout=45) as response:
        final_url = urllib.parse.urlparse(response.geturl())
        if final_url.scheme != "https" or final_url.hostname != expected_url.hostname:
            raise RuntimeError("Refusing an untrusted Alpine source redirect")
        fd, temporary_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=cache)
        temporary = Path(temporary_name)
        digest = hashlib.sha256()
        total = 0
        try:
            with os.fdopen(fd, "wb") as output:
                while chunk := response.read(1024 * 1024):
                    total += len(chunk)
                    if total > spec["maxBytes"]:
                        raise RuntimeError(f"Alpine minirootfs exceeds {spec['maxBytes']} bytes")
                    digest.update(chunk)
                    output.write(chunk)
                output.flush()
                os.fsync(output.fileno())
            if digest.hexdigest() != spec["sha256"]:
                raise RuntimeError("Alpine minirootfs SHA-256 does not match the pinned source")
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)
    return path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="Directory for the pinned source and manifest")
    parser.add_argument(
        "--cache",
        type=Path,
        default=Path.home() / ".cache" / "dsbot-ish-arm64",
        help="Verified source download cache",
    )
    args = parser.parse_args()
    source = download_pinned_source(args.cache.resolve())
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    copied = output / MINIROOTFS_ARTIFACT["filename"]
    if source.resolve() != copied.resolve():
        copied.write_bytes(source.read_bytes())
    manifest = {
        "schemaVersion": 1,
        "purpose": "pinned Alpine source for iSH ARM64 fakefs conversion",
        "distribution": "Alpine Linux",
        "version": ALPINE_VERSION,
        "architecture": "aarch64",
        "upstream": {"url": MINIROOTFS_ARTIFACT["url"], "sha256": MINIROOTFS_ARTIFACT["sha256"]},
        "file": {
            "path": copied.name,
            "bytes": copied.stat().st_size,
            "sha256": sha256_file(copied),
        },
    }
    (output / "source-manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    print(json.dumps(manifest, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        raise SystemExit(f"Alpine source preparation failed: {error}")
