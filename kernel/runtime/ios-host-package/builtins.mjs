// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/engine/plugins/ios-host/builtins.mjs
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: auto-enables each builtin plugin ONCE on first boot (recorded in `builtins.json`),
// then leaves enable/disable strictly under user control in Plugin Manager (never re-enables if user disables it).

import { readFile, writeFile, rename } from 'node:fs/promises';
import path from 'node:path';
import { PINS } from './pins.mjs';

/** The record of builtins already switched on once: `{name: version}`. */
export const builtinsRecord = (dir) => path.join(dir, 'builtins.json');

async function writeAtomic(file, content) {
  const tmp = `${file}.tmp-${process.pid}-${Date.now()}`;
  await writeFile(tmp, content, { mode: 0o600 });
  await rename(tmp, file);
}

/**
 * Switch on every builtin not switched on before (AUTO-ENABLE ONCE AT FIRST START, THEN USER-CONTROLLABLE).
 * @param {{ setBundleEnabled: (name: string, enabled: boolean) => Promise<unknown> }} manager
 * @param {string} dir - where `builtins.json` lives (DS-Bot profile directory).
 * @param {{ pins?: object, warn?: (message: string) => void }} [options]
 * @returns {Promise<string[]>} the names switched on now.
 */
export async function enableBuiltins(manager, dir, { pins = PINS, warn = () => {} } = {}) {
  const file = builtinsRecord(dir);
  const record = await readFile(file, 'utf8').then(JSON.parse).catch(() => ({}));
  const enabled = [];
  for (const [name, pin] of Object.entries(pins)) {
    if (pin.builtin !== true || Object.hasOwn(record, name)) continue;
    try {
      const result = await manager.setBundleEnabled(name, true);
      if (result?.error) throw new Error(result.error.diagnostic ?? result.error.code);
      record[name] = pin.version;
      enabled.push(name);
    } catch (error) {
      warn(`builtin ${name} not switched on: ${error?.message ?? error}`);
    }
  }
  if (enabled.length > 0) {
    await writeAtomic(file, `${JSON.stringify(record, null, 2)}\n`);
  }
  return enabled;
}
