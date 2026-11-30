// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/engine/plugins/ios-host/builtins.mjs
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: auto-enables each builtin plugin ONCE on first boot and reconciles
// missing manifest bundle entries unless explicitly user-disabled (`userDisabled` vs `autoEnabledOnce`).

import { readFile, writeFile, rename } from 'node:fs/promises';
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { PINS } from './pins.mjs';

/** The record of builtins state: `{ autoEnabledOnce, userDisabled, ...legacyVersionKeys }`. */
export const builtinsRecord = (dir) => path.join(dir, 'builtins.json');

async function writeAtomic(file, content) {
  const tmp = `${file}.tmp-${process.pid}-${Date.now()}`;
  await writeFile(tmp, content, { mode: 0o600 });
  await rename(tmp, file);
}

function normalizeRecord(raw) {
  const autoEnabledOnce = {};
  const userDisabled = {};
  if (raw && typeof raw === 'object' && !Array.isArray(raw)) {
    if (raw.autoEnabledOnce && typeof raw.autoEnabledOnce === 'object') {
      for (const [k, v] of Object.entries(raw.autoEnabledOnce)) {
        if (typeof v === 'string') autoEnabledOnce[k] = v;
      }
    }
    if (raw.userDisabled && typeof raw.userDisabled === 'object') {
      for (const [k, v] of Object.entries(raw.userDisabled)) {
        if (v === true) userDisabled[k] = true;
      }
    }
    // Backward compatibility with legacy flat `{ "ds-bot": "0.3.8" }` format
    for (const [k, v] of Object.entries(raw)) {
      if (k === 'autoEnabledOnce' || k === 'userDisabled') continue;
      if (typeof v === 'string' && !Object.hasOwn(autoEnabledOnce, k)) {
        autoEnabledOnce[k] = v;
      }
    }
  }
  return { autoEnabledOnce, userDisabled };
}

function serializeRecord(state) {
  const out = {
    ...state.autoEnabledOnce,
    autoEnabledOnce: { ...state.autoEnabledOnce },
    userDisabled: { ...state.userDisabled },
  };
  return `${JSON.stringify(out, null, 2)}
`;
}

/** Synchronous read-only snapshot of `builtins.json` for diagnostics/status. */
export function readBuiltinsState(dir) {
  const file = builtinsRecord(dir);
  const exists = existsSync(file);
  if (!exists) {
    return { exists: false, autoEnabledOnce: {}, userDisabled: {}, rawError: '' };
  }
  try {
    const parsed = JSON.parse(readFileSync(file, 'utf8'));
    const normalized = normalizeRecord(parsed);
    return { exists: true, ...normalized, rawError: '' };
  } catch (error) {
    return { exists: true, autoEnabledOnce: {}, userDisabled: {}, rawError: error?.message ?? String(error) };
  }
}

/** Persist explicit user enable/disable choice for a pinned builtin plugin. */
export async function setBuiltinUserDisabled(dir, name, disabled) {
  const file = builtinsRecord(dir);
  const raw = await readFile(file, 'utf8').then(JSON.parse).catch(() => ({}));
  const state = normalizeRecord(raw);
  if (disabled) {
    state.userDisabled[name] = true;
  } else {
    delete state.userDisabled[name];
    if (PINS[name]?.version) {
      state.autoEnabledOnce[name] = PINS[name].version;
    }
  }
  await writeAtomic(file, serializeRecord(state));
  return state;
}

/**
 * Switch on every pinned builtin not yet enabled (or missing from manifest bundles when
 * `currentBundles` is supplied for reconciliation), while strictly respecting `userDisabled`.
 * @param {{ setBundleEnabled: (name: string, enabled: boolean) => Promise<unknown> }} manager
 * @param {string} dir - where `builtins.json` lives (DS-Bot profile directory).
 * @param {{
 *   pins?: object,
 *   warn?: (message: string) => void,
 *   currentBundles?: string[] | Set<string>,
 *   onReport?: (report: object) => void,
 * }} [options]
 * @returns {Promise<string[]>} the names switched on (or reconciled) now.
 */
export async function enableBuiltins(manager, dir, { pins = PINS, warn = () => {}, currentBundles, onReport } = {}) {
  const file = builtinsRecord(dir);
  const raw = await readFile(file, 'utf8').then(JSON.parse).catch(() => ({}));
  const state = normalizeRecord(raw);
  const hasBundleSnapshot = currentBundles !== undefined && currentBundles !== null;
  const bundleSet = hasBundleSnapshot ? new Set(currentBundles) : null;

  const enabled = [];
  const reconciled = [];
  const skippedUserDisabled = [];
  const errors = {};
  let dirty = false;

  for (const [name, pin] of Object.entries(pins)) {
    if (pin.builtin !== true) continue;
    if (state.userDisabled[name] === true) {
      skippedUserDisabled.push(name);
      continue;
    }
    const alreadyRecorded = Object.hasOwn(state.autoEnabledOnce, name);
    if (hasBundleSnapshot) {
      // Reconcile mode: if already present in manifest bundles, ensure record reflects it and continue
      if (bundleSet.has(name)) {
        if (!alreadyRecorded) {
          state.autoEnabledOnce[name] = pin.version;
          dirty = true;
        }
        continue;
      }
    } else if (alreadyRecorded) {
      // Legacy caller without manifest bundle snapshot: preserve once-only behavior
      continue;
    }

    try {
      const result = await manager.setBundleEnabled(name, true);
      if (result?.error) throw new Error(result.error.diagnostic ?? result.error.code);
      state.autoEnabledOnce[name] = pin.version;
      enabled.push(name);
      if (alreadyRecorded) reconciled.push(name);
      dirty = true;
    } catch (error) {
      const msg = error?.message ?? String(error);
      errors[name] = msg;
      warn(`builtin ${name} not switched on: ${msg}`);
    }
  }
  if (dirty) {
    await writeAtomic(file, serializeRecord(state));
  }
  if (typeof onReport === 'function') {
    onReport({
      enabled,
      reconciled,
      skippedUserDisabled,
      errors,
      attemptedAt: new Date().toISOString(),
    });
  }
  return enabled;
}
