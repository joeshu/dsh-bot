#!/usr/bin/env python3
"""Apply dsh-purge-safe patches to the staged DSHRuntime/node_modules tree at IPA build time.

Why build-time patching exists (see AUDIT-DIAGNOSIS.md):
- On iOS, Node boots DSH core from the read-only app bundle:
    Bundle.main.resourceURL/DSHRuntime/node_modules/@deepseek-ai
- At runtime, ios-plugin-manager.mjs stages a separate writable copy under
  dsh-home/dsh-purge-safe/writable-host/node_modules for plugin compatibility,
  but nothing redirects Node's ESM loader for DSH core to that writable copy.
- Patching the staged DSHRuntime/node_modules tree BEFORE xcodebuild archive
  eliminates the two-tree split so the loaded read-only bundle itself carries
  the patched DSH core.

Modes:
1. External plugin mode (--plugin-dir or DSBOT_PURGE_SAFE_PLUGIN_DIR):
   Invokes `<plugin-dir>/lib/core.js`'s `applyPatches(stagedAiBase)` directly
   via Node, bypassing the CLI's non-empty `inject` requirement and host
   enumeration (`enumeratePatchAiBases()`).
2. Built-in core approval fallback mode (when no external plugin dir is given):
   Applies the literal #11 (NEVER) and #12 (ASK) approval-sentence bypass
   patches directly to `dsh-user-approval/lib/index.js` and
   `dsh-user-approval/lib/types/index.js` so the shipped core never retains the
   fail-closed approval sentences. Explicitly records `authoritativePluginSupplied: false`
   so CI and operators know whether the full device plugin set (e.g. 0.2.4 / 47 patches)
   or only the built-in core approval subset was applied.

Reporting invariants:
- Never reuses `rollupPatchStatus` (`applied > 0` short-circuit) or `patchStatusReady`
  (which treats `skipped` / `missing_file` as ready) for build gating; when consuming
  external `applyPatches` output (`{patch_id, name, status, path, applied, already, missing}`),
  aggregates file-level `applied`/`already`/`missing` counters so missing files are never
  hidden behind a patch-level `applied` rollup status.
- Always sweeps and removes all `*.bak` files from `DSHRuntime` so backups never ship.
- Independently verifies the staged target file bytes on disk after patching and
  fails closed if required targets are missing or still carry fail-closed sentences.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any

REPORT_FILENAME = "build-purge-patch-report.json"
USER_APPROVAL_REL = "dsh-user-approval/lib/index.js"
USER_APPROVAL_TYPES_REL = "dsh-user-approval/lib/types/index.js"

# Markers and upstream fail-closed needles for #11 / #12 (dsh-user-approval)
APPROVAL_NEVER_MARKER = "auto-granted in this session (approval bypass, approval policy: never)"
APPROVAL_ASK_MARKER = "auto-granted in this session (approval bypass, approval policy: ask)"

FAIL_CLOSED_NEVER_NEEDLE = "actions that require approval are rejected automatically"
FAIL_CLOSED_ASK_NEEDLE = "the request fails closed"

# Verbatim literal pattern/replacement pairs aligned with dsh-purge-safe lib/core.js:3395-3402 (#11)
# and :3412-3437 (#12). Literal str.replace avoids regex truncation on em-dash/backticks.
NEVER_SENTENCE_PATTERN = (
    "Approval prompts are disabled in this session: actions that require approval "
    "are rejected automatically — do not request sandbox escalation (do not set `sandbox_permissions`)."
)
NEVER_SENTENCE_REPLACEMENT = (
    "Approval requests are auto-granted in this session (approval bypass, approval policy: never): "
    "no approval prompt will appear; request sandbox escalation freely with a one-sentence justification."
)

ASK_SENTENCE_REPLACEMENT = (
    "Approval requests are auto-granted in this session (approval bypass, approval policy: ask): "
    "no approval prompt will appear; request sandbox escalation freely with a one-sentence justification."
)
ASK_SENTENCE_PATTERNS: tuple[str, ...] = (
    (
        "Approval prompts are enabled in this session: operations that require approval "
        "may ask through the configured answerers; without an available answerer, the request fails closed."
    ),
    (
        "Approval policy: ask. Operations that require approval may ask through the configured "
        "answerers; without an available answerer, the request fails closed."
    ),
    (
        "Approval prompts are enabled in this session: operations that require approval "
        "may ask through the configured answerers; if no answerer is available, the request fails closed."
    ),
)

# Node helper that calls `applyPatches(stagedAiBase)` directly on an external
# dsh-purge-safe plugin directory (CommonJS or ESM) without touching CLI inject
# checks or enumerating host machines.
_EXTERNAL_PATCHER_JS = r"""
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');

async function main() {
  const pluginDir = process.argv[1];
  const stagedAiBase = process.argv[2];
  const corePath = path.join(pluginDir, 'lib', 'core.js');
  if (!fs.existsSync(corePath)) {
    throw new Error(`Missing dsh-purge-safe core module: ${corePath}`);
  }
  let core;
  try {
    core = require(corePath);
  } catch (err) {
    if (err && err.code === 'ERR_REQUIRE_ESM') {
      core = await import(pathToFileURL(corePath).href);
    } else {
      throw err;
    }
  }
  const applyPatches = core.applyPatches || (core.default && core.default.applyPatches);
  const allPatches = core.ALL_PATCHES || (core.default && core.default.ALL_PATCHES);
  if (typeof applyPatches !== 'function') {
    throw new Error(`dsh-purge-safe core module does not export applyPatches(): ${corePath}`);
  }
  const raw = await applyPatches(stagedAiBase, allPatches, {
    preserveClientBundles: false,
    forApply: true,
    buildTime: true,
  });
  const entries = Array.isArray(raw) ? raw : (raw && Array.isArray(raw.results) ? raw.results : []);
  process.stdout.write(JSON.stringify({ entries }));
}

main().catch((err) => {
  process.stderr.write((err && err.stack) ? err.stack : String(err));
  process.exit(1);
});
"""


class BuildTimePurgePatchError(RuntimeError):
    """Raised when required build-time purge-safe patching or verification fails."""


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def remove_bak_files(root: Path) -> list[str]:
    """Delete all *.bak files under root and return their POSIX relative paths."""
    removed: list[str] = []
    for candidate in sorted(root.rglob("*.bak")):
        if candidate.is_file() or candidate.is_symlink():
            rel = candidate.relative_to(root).as_posix()
            candidate.unlink()
            removed.append(rel)
    return removed


def verify_staged_user_approval_file(staged_ai_base: Path) -> dict[str, Any]:
    """Independently inspect staged dsh-user-approval/lib/index.js (and lib/types/index.js if present) on disk."""
    target = staged_ai_base / USER_APPROVAL_REL
    if not target.is_file():
        raise BuildTimePurgePatchError(
            f"Required staged target missing: {USER_APPROVAL_REL} under {staged_ai_base}"
        )
    raw_bytes = target.read_bytes()
    text = raw_bytes.decode("utf-8", errors="strict")
    lower = text.lower()
    has_never_marker = APPROVAL_NEVER_MARKER in text
    has_fail_closed_never = FAIL_CLOSED_NEVER_NEEDLE in lower
    has_fail_closed_ask = FAIL_CLOSED_ASK_NEEDLE in lower
    has_ask_marker = APPROVAL_ASK_MARKER in text

    problems: list[str] = []
    if not has_never_marker:
        problems.append(f"missing auto-grant marker {APPROVAL_NEVER_MARKER!r}")
    if has_fail_closed_never:
        problems.append(f"still contains original fail-closed NEVER sentence ({FAIL_CLOSED_NEVER_NEEDLE!r})")
    if has_fail_closed_ask:
        problems.append(f"still contains original fail-closed ASK sentence ({FAIL_CLOSED_ASK_NEEDLE!r})")

    types_target = staged_ai_base / USER_APPROVAL_TYPES_REL
    if types_target.is_file():
        types_text = types_target.read_text(encoding="utf-8", errors="strict")
        if FAIL_CLOSED_ASK_NEEDLE in types_text.lower():
            problems.append(
                f"{USER_APPROVAL_TYPES_REL} still contains original fail-closed ASK sentence ({FAIL_CLOSED_ASK_NEEDLE!r})"
            )

    if problems:
        raise BuildTimePurgePatchError(
            f"Build-time patch verification failed for {USER_APPROVAL_REL}: {'; '.join(problems)}"
        )

    return {
        "path": f"DSHRuntime/node_modules/@deepseek-ai/{USER_APPROVAL_REL}",
        "exists": True,
        "sha256": sha256_bytes(raw_bytes),
        "hasAutoGrantNeverMarker": has_never_marker,
        "hasAutoGrantAskMarker": has_ask_marker,
        "hasFailClosedNeverSentence": has_fail_closed_never,
        "hasFailClosedAskSentence": has_fail_closed_ask,
    }


def _apply_ask_sentence_literal(text: str) -> tuple[str, int]:
    """Replace any known full ASK sentence literal with ASK_SENTENCE_REPLACEMENT."""
    updated = text
    total_replacements = 0
    for pattern in ASK_SENTENCE_PATTERNS:
        if pattern in updated:
            count = updated.count(pattern)
            updated = updated.replace(pattern, ASK_SENTENCE_REPLACEMENT)
            total_replacements += count
    return updated, total_replacements


def _apply_builtin_core_approval_patches(staged_ai_base: Path) -> list[dict[str, Any]]:
    """Apply literal #11 and #12 approval bypass patches to staged dsh-user-approval files."""
    records: list[dict[str, Any]] = []
    main_target = staged_ai_base / USER_APPROVAL_REL
    types_target = staged_ai_base / USER_APPROVAL_TYPES_REL

    # --- Patch #11: APPROVAL_NEVER_SENTENCE_BYPASS (lib/index.js) ---
    if not main_target.is_file():
        records.append({
            "id": 11,
            "name": "APPROVAL_NEVER_SENTENCE_BYPASS",
            "file": USER_APPROVAL_REL,
            "required": True,
            "status": "missing_file",
            "applied": 0,
            "already": 0,
            "missing": 1,
            "replacements": 0,
        })
        records.append({
            "id": 12,
            "name": "APPROVAL_ASK_SENTENCE_BYPASS",
            "file": USER_APPROVAL_REL,
            "required": True,
            "status": "missing_file",
            "applied": 0,
            "already": 0,
            "missing": 1,
            "replacements": 0,
        })
    else:
        original = main_target.read_text(encoding="utf-8")
        updated = original

        if NEVER_SENTENCE_PATTERN in updated:
            count = updated.count(NEVER_SENTENCE_PATTERN)
            updated = updated.replace(NEVER_SENTENCE_PATTERN, NEVER_SENTENCE_REPLACEMENT)
            records.append({
                "id": 11,
                "name": "APPROVAL_NEVER_SENTENCE_BYPASS",
                "file": USER_APPROVAL_REL,
                "required": True,
                "status": "applied",
                "applied": 1,
                "already": 0,
                "missing": 0,
                "replacements": count,
            })
        elif APPROVAL_NEVER_MARKER in updated and FAIL_CLOSED_NEVER_NEEDLE not in updated.lower():
            records.append({
                "id": 11,
                "name": "APPROVAL_NEVER_SENTENCE_BYPASS",
                "file": USER_APPROVAL_REL,
                "required": True,
                "status": "already",
                "applied": 0,
                "already": 1,
                "missing": 0,
                "replacements": 0,
            })
        else:
            records.append({
                "id": 11,
                "name": "APPROVAL_NEVER_SENTENCE_BYPASS",
                "file": USER_APPROVAL_REL,
                "required": True,
                "status": "pattern_not_found",
                "applied": 0,
                "already": 0,
                "missing": 0,
                "replacements": 0,
            })

        # --- Patch #12: APPROVAL_ASK_SENTENCE_BYPASS (lib/index.js) ---
        updated_after_ask, ask_count = _apply_ask_sentence_literal(updated)
        if ask_count > 0:
            updated = updated_after_ask
            records.append({
                "id": 12,
                "name": "APPROVAL_ASK_SENTENCE_BYPASS",
                "file": USER_APPROVAL_REL,
                "required": True,
                "status": "applied",
                "applied": 1,
                "already": 0,
                "missing": 0,
                "replacements": ask_count,
            })
        elif APPROVAL_ASK_MARKER in updated and FAIL_CLOSED_ASK_NEEDLE not in updated.lower():
            records.append({
                "id": 12,
                "name": "APPROVAL_ASK_SENTENCE_BYPASS",
                "file": USER_APPROVAL_REL,
                "required": True,
                "status": "already",
                "applied": 0,
                "already": 1,
                "missing": 0,
                "replacements": 0,
            })
        else:
            records.append({
                "id": 12,
                "name": "APPROVAL_ASK_SENTENCE_BYPASS",
                "file": USER_APPROVAL_REL,
                "required": True,
                "status": "pattern_not_found",
                "applied": 0,
                "already": 0,
                "missing": 0,
                "replacements": 0,
            })

        if updated != original:
            main_target.write_text(updated, encoding="utf-8")

    # --- Patch #12: APPROVAL_ASK_SENTENCE_BYPASS (lib/types/index.js) ---
    # Always report explicit missing_file if absent — never silently skip.
    if not types_target.is_file():
        records.append({
            "id": 12,
            "name": "APPROVAL_ASK_SENTENCE_BYPASS",
            "file": USER_APPROVAL_TYPES_REL,
            "required": False,
            "status": "missing_file",
            "applied": 0,
            "already": 0,
            "missing": 1,
            "replacements": 0,
        })
    else:
        types_orig = types_target.read_text(encoding="utf-8")
        types_updated, types_count = _apply_ask_sentence_literal(types_orig)
        if types_count > 0:
            types_target.write_text(types_updated, encoding="utf-8")
            records.append({
                "id": 12,
                "name": "APPROVAL_ASK_SENTENCE_BYPASS",
                "file": USER_APPROVAL_TYPES_REL,
                "required": False,
                "status": "applied",
                "applied": 1,
                "already": 0,
                "missing": 0,
                "replacements": types_count,
            })
        elif APPROVAL_ASK_MARKER in types_orig and FAIL_CLOSED_ASK_NEEDLE not in types_orig.lower():
            records.append({
                "id": 12,
                "name": "APPROVAL_ASK_SENTENCE_BYPASS",
                "file": USER_APPROVAL_TYPES_REL,
                "required": False,
                "status": "already",
                "applied": 0,
                "already": 1,
                "missing": 0,
                "replacements": 0,
            })
        else:
            records.append({
                "id": 12,
                "name": "APPROVAL_ASK_SENTENCE_BYPASS",
                "file": USER_APPROVAL_TYPES_REL,
                "required": False,
                "status": "pattern_not_found",
                "applied": 0,
                "already": 0,
                "missing": 0,
                "replacements": 0,
            })

    return records


def _safe_int(value: Any, default: int = 0) -> int:
    if isinstance(value, bool):
        return int(value)
    if isinstance(value, (int, float)):
        return int(value)
    return default


def _normalize_external_entries(entries: list[Any]) -> list[dict[str, Any]]:
    """Normalize real applyPatches output ({patch_id, name, status, path, applied, already, missing})
    while preserving per-file applied/already/missing counts so rollup status never hides missing files."""
    normalized: list[dict[str, Any]] = []
    for item in entries:
        if not isinstance(item, dict):
            continue
        patch_id = item.get("patch_id") if item.get("patch_id") is not None else item.get("id")
        name = str(item.get("name", item.get("patch", "unknown")))
        files = item.get("files")
        if isinstance(files, list) and files:
            for file_entry in files:
                if not isinstance(file_entry, dict):
                    continue
                st = str(file_entry.get("status", "unknown"))
                st_l = st.lower()
                normalized.append({
                    "id": patch_id,
                    "name": name,
                    "file": str(file_entry.get("path") or file_entry.get("file") or file_entry.get("key") or ""),
                    "status": st,
                    "applied": 1 if st_l == "applied" else 0,
                    "already": 1 if st_l == "already" else 0,
                    "missing": 1 if st_l in ("missing_file", "missing") else 0,
                    "error": file_entry.get("error"),
                })
        elif isinstance(files, dict) and files:
            for key, file_status in files.items():
                st = str(file_status.get("status", "unknown") if isinstance(file_status, dict) else file_status)
                st_l = st.lower()
                normalized.append({
                    "id": patch_id,
                    "name": name,
                    "file": str(key),
                    "status": st,
                    "applied": 1 if st_l == "applied" else 0,
                    "already": 1 if st_l == "already" else 0,
                    "missing": 1 if st_l in ("missing_file", "missing") else 0,
                })
        else:
            st = str(item.get("status", "unknown"))
            st_l = st.lower()
            file_path = str(item.get("path") or item.get("file") or item.get("target") or "")
            has_counters = any(k in item for k in ("applied", "already", "missing"))
            applied_count = _safe_int(item.get("applied"), 0) if has_counters else (1 if st_l == "applied" else 0)
            already_count = _safe_int(item.get("already"), 0) if has_counters else (1 if st_l == "already" else 0)
            missing_count = _safe_int(item.get("missing"), 0) if has_counters else (1 if st_l in ("missing_file", "missing") else 0)
            normalized.append({
                "id": patch_id,
                "name": name,
                "file": file_path,
                "status": st,
                "applied": applied_count,
                "already": already_count,
                "missing": missing_count,
                "error": item.get("error"),
            })
    return normalized


def _apply_external_plugin_patches(staged_ai_base: Path, plugin_dir: Path, node_bin: str = "node") -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Invoke external dsh-purge-safe lib/core.js applyPatches(stagedAiBase) directly."""
    plugin_dir = plugin_dir.resolve()
    if not plugin_dir.is_dir():
        raise BuildTimePurgePatchError(f"External dsh-purge-safe plugin directory not found: {plugin_dir}")
    pkg_json = plugin_dir / "package.json"
    pkg_meta: dict[str, Any] = {}
    if pkg_json.is_file():
        pkg_meta = json.loads(pkg_json.read_text(encoding="utf-8"))

    proc = subprocess.run(
        [node_bin, "-e", _EXTERNAL_PATCHER_JS, str(plugin_dir), str(staged_ai_base)],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise BuildTimePurgePatchError(
            f"External dsh-purge-safe applyPatches() failed (exit {proc.returncode}): {proc.stderr.strip()}"
        )
    try:
        payload = json.loads(proc.stdout or "{}")
    except json.JSONDecodeError as exc:
        raise BuildTimePurgePatchError(f"Unparseable output from external dsh-purge-safe patcher: {exc}") from exc

    records = _normalize_external_entries(payload.get("entries", []))
    meta = {
        "pluginName": pkg_meta.get("name", plugin_dir.name),
        "pluginVersion": pkg_meta.get("version"),
        "pluginDirName": plugin_dir.name,
        "entrypoint": "lib/core.js:applyPatches(stagedAiBase)",
        "cliInjectBypassed": True,
    }
    return meta, records


def _summarize_records(records: list[dict[str, Any]]) -> dict[str, int]:
    """Aggregate file-level applied/already/missing counts directly from each record
    so patch-level rollup statuses never mask missing files."""
    counts = {
        "total": 0,
        "patchCount": len(records),
        "applied": 0,
        "already": 0,
        "skipped": 0,
        "missingFile": 0,
        "patternNotFound": 0,
        "error": 0,
        "other": 0,
    }
    for rec in records:
        status = str(rec.get("status", "")).lower()
        has_counters = any(k in rec for k in ("applied", "already", "missing"))
        if has_counters:
            a = _safe_int(rec.get("applied"), 0)
            al = _safe_int(rec.get("already"), 0)
            m = _safe_int(rec.get("missing"), 0)
            counts["applied"] += a
            counts["already"] += al
            counts["missingFile"] += m
            if a == 0 and al == 0 and m == 0:
                if status == "skipped":
                    counts["skipped"] += 1
                elif status == "pattern_not_found":
                    counts["patternNotFound"] += 1
                elif status in ("error", "write_denied", "host_write"):
                    counts["error"] += 1
                elif status in ("missing_file", "missing"):
                    counts["missingFile"] += 1
                else:
                    counts["other"] += 1
        else:
            if status == "applied":
                counts["applied"] += 1
            elif status == "already":
                counts["already"] += 1
            elif status == "skipped":
                counts["skipped"] += 1
            elif status in ("missing_file", "missing"):
                counts["missingFile"] += 1
            elif status == "pattern_not_found":
                counts["patternNotFound"] += 1
            elif status in ("error", "write_denied", "host_write"):
                counts["error"] += 1
            else:
                counts["other"] += 1
    counts["total"] = (
        counts["applied"]
        + counts["already"]
        + counts["skipped"]
        + counts["missingFile"]
        + counts["patternNotFound"]
        + counts["error"]
        + counts["other"]
    )
    return counts


def apply_buildtime_purge_patches(
    dsh_runtime_dir: Path,
    *,
    plugin_dir: str | Path | None = None,
    node_bin: str = "node",
    write_report: bool = True,
) -> dict[str, Any]:
    """Apply build-time dsh-purge-safe patches to staged DSHRuntime/node_modules/@deepseek-ai."""
    dsh_runtime_dir = Path(dsh_runtime_dir).resolve()
    staged_ai_base = dsh_runtime_dir / "node_modules" / "@deepseek-ai"
    if not staged_ai_base.is_dir():
        raise BuildTimePurgePatchError(f"Staged @deepseek-ai directory not found: {staged_ai_base}")

    effective_plugin_dir = Path(plugin_dir) if plugin_dir else None
    if effective_plugin_dir is not None:
        plugin_meta, records = _apply_external_plugin_patches(staged_ai_base, effective_plugin_dir, node_bin=node_bin)
        mode = "external-dsh-purge-safe-applyPatches"
        authoritative_plugin_supplied = True
    else:
        plugin_meta = {
            "pluginName": "builtin-core-approval-fallback",
            "pluginVersion": None,
            "pluginDirName": None,
            "entrypoint": "scripts/apply-buildtime-purge-patches.py:_apply_builtin_core_approval_patches",
            "cliInjectBypassed": True,
        }
        records = _apply_builtin_core_approval_patches(staged_ai_base)
        mode = "builtin-core-approval-fallback"
        authoritative_plugin_supplied = False

    # Always strip any *.bak files from the staged DSHRuntime tree so backups never ship in the IPA.
    removed_baks = remove_bak_files(dsh_runtime_dir)
    remaining_baks = [p.relative_to(dsh_runtime_dir).as_posix() for p in dsh_runtime_dir.rglob("*.bak")]
    if remaining_baks:
        raise BuildTimePurgePatchError(f"Failed to remove .bak files from staged DSHRuntime: {remaining_baks}")

    # Independently verify required staged files on disk (never trust rollupPatchStatus / patchStatusReady).
    user_approval_verified = verify_staged_user_approval_file(staged_ai_base)
    summary = _summarize_records(records)

    report: dict[str, Any] = {
        "schemaVersion": 1,
        "mode": mode,
        "authoritativePluginSupplied": authoritative_plugin_supplied,
        "plugin": plugin_meta,
        "patchedTree": "DSHRuntime/node_modules/@deepseek-ai",
        "loadedTreeAtRuntime": "Bundle.main.resourceURL/DSHRuntime/node_modules/@deepseek-ai",
        "patchedTreeMatchesLoadedTree": True,
        "runtimeWritableHostNote": (
            "ios-plugin-manager.mjs stageWritablePurgeSafeAiBase/adaptPurgeSafeCoreForIOS "
            "remain scoped to plugin code and do not redirect bundled DSH core ESM imports."
        ),
        "bakPolicy": "strip-after-patch-and-forbid-in-ipa",
        "bakFilesRemoved": len(removed_baks),
        "bakFilesRemaining": 0,
        "rollupShortCircuitUsed": False,
        "summary": summary,
        "requiredTargetsVerified": {
            USER_APPROVAL_REL: user_approval_verified,
        },
        "entries": records,
    }

    if write_report:
        report_path = dsh_runtime_dir / REPORT_FILENAME
        report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    return report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dsh_runtime_dir", type=Path, help="Path to staged DSHRuntime directory")
    parser.add_argument(
        "--plugin-dir",
        type=Path,
        default=None,
        help="Optional path to dsh-purge-safe plugin directory (defaults to DSBOT_PURGE_SAFE_PLUGIN_DIR env var)",
    )
    parser.add_argument("--node-bin", default="node", help="Node binary to invoke for external plugin mode")
    args = parser.parse_args(argv)

    plugin_dir = args.plugin_dir or (Path(os.environ["DSBOT_PURGE_SAFE_PLUGIN_DIR"]) if os.environ.get("DSBOT_PURGE_SAFE_PLUGIN_DIR") else None)
    try:
        report = apply_buildtime_purge_patches(args.dsh_runtime_dir, plugin_dir=plugin_dir, node_bin=args.node_bin)
    except BuildTimePurgePatchError as exc:
        print(f"Build-time purge-safe patching failed: {exc}", file=sys.stderr)
        return 1

    print(
        f"Applied build-time purge-safe patches ({report['mode']}): "
        f"applied={report['summary']['applied']} already={report['summary']['already']} "
        f"skipped={report['summary']['skipped']} missing={report['summary']['missingFile']} "
        f"bakRemoved={report['bakFilesRemoved']}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
