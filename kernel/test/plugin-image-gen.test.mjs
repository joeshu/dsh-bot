import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { PINS, pinFor, pinRefusal } from '../runtime/ios-host-package/pins.mjs';
import { builtinsRecord, enableBuiltins } from '../runtime/ios-host-package/builtins.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '../..');

test('Plugin-Route-1: package.json & pins.json strictly pin dsh-image-gen to 0.11.4 (not latest / 0.12.3)', () => {
  const pkg = JSON.parse(fs.readFileSync(path.join(repoRoot, 'kernel/runtime/package.json'), 'utf8'));
  assert.equal(pkg.dependencies['dsh-image-gen'], '0.11.4');

  assert.equal(PINS['dsh-image-gen']?.version, '0.11.4');
  assert.equal(PINS['dsh-image-gen']?.repository, 'shanliuling/dsh-image-gen');
  assert.equal(PINS['dsh-image-gen']?.builtin, true);

  // pinFor allows exact 0.11.4, rewrites bare/range specs to 0.11.4, and refuses 0.12.3 / wrong GitHub tags
  assert.equal(pinFor('dsh-image-gen@0.11.4')?.refused, undefined);
  assert.equal(pinFor('dsh-image-gen@0.11.4')?.spec, 'dsh-image-gen@0.11.4');
  assert.equal(pinFor('dsh-image-gen')?.spec, 'dsh-image-gen@0.11.4');
  assert.equal(pinFor('dsh-image-gen@latest')?.spec, 'dsh-image-gen@0.11.4');
  assert.equal(pinFor('dsh-image-gen@^0.11.0')?.spec, 'dsh-image-gen@0.11.4');

  const refusedNpm = pinFor('dsh-image-gen@0.12.3');
  assert.equal(refusedNpm?.refused, true);
  assert.equal(refusedNpm?.wanted, '0.12.3');
  assert.ok(pinRefusal(refusedNpm).includes('DS Bot'));
  assert.ok(!pinRefusal(refusedNpm).includes('Fish Pocket'));

  const refusedGh = pinFor('shanliuling/dsh-image-gen#v0.12.3');
  assert.equal(refusedGh?.refused, true);
  assert.equal(pinFor('shanliuling/dsh-image-gen#v0.11.4')?.refused, undefined);
  assert.equal(pinFor('some-other-plugin@1.0.0'), undefined);
});

test('Plugin-Route-2: enableBuiltins auto-enables dsh-image-gen ONCE on first boot, then respects user disable forever', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-builtins-'));
  try {
    const enabledBundles = new Set();
    let setCalls = 0;
    const manager = {
      async setBundleEnabled(name, enabled) {
        setCalls += 1;
        if (enabled) enabledBundles.add(name);
        else enabledBundles.delete(name);
      },
    };

    // First boot: auto-enables both merged builtins once and writes builtins.json
    // (merged tree: dsh-image-gen from patch A + ds-bot from patch B, pins.json order)
    const first = await enableBuiltins(manager, tmpDir);
    assert.deepEqual(first, ['dsh-image-gen', 'ds-bot']);
    assert.equal(enabledBundles.has('dsh-image-gen'), true);
    assert.equal(setCalls, 2);
    const rec = JSON.parse(fs.readFileSync(builtinsRecord(tmpDir), 'utf8'));
    assert.equal(rec['dsh-image-gen'], '0.11.4');
    assert.equal(rec['ds-bot'], '0.3.8');

    // User manually disables dsh-image-gen in Plugin Manager
    enabledBundles.delete('dsh-image-gen');

    // Second boot: MUST NOT re-enable dsh-image-gen
    const second = await enableBuiltins(manager, tmpDir);
    assert.deepEqual(second, []);
    assert.equal(enabledBundles.has('dsh-image-gen'), false);
    assert.equal(setCalls, 2);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('Plugin-Route-3: dsh-ios-entry.mjs, ios-plugin-manager.mjs, and prepare-dsh-runtime.py wire pins & builtins cleanly', () => {
  const entry = fs.readFileSync(path.join(repoRoot, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8');
  const mgr = fs.readFileSync(path.join(repoRoot, 'kernel/runtime/ios-plugin-manager.mjs'), 'utf8');
  const prep = fs.readFileSync(path.join(repoRoot, 'scripts/prepare-dsh-runtime.py'), 'utf8');

  assert.ok(entry.includes("./ios-host-package/builtins.mjs"));
  assert.ok(entry.includes('await enableBuiltins('));
  assert.ok(mgr.includes("./ios-host-package/pins.mjs"));
  assert.ok(mgr.includes('pinFor('));
  assert.ok(mgr.includes('pinRefusal('));
  assert.ok(prep.includes('"ios-host-package/pins.json"'));
  assert.ok(prep.includes('"ios-host-package/pins.mjs"'));
  assert.ok(prep.includes('"ios-host-package/builtins.mjs"'));
});

test('Plugin-Route-4: ImageGen.swift, ImageGenSettingsView.swift, and PluginPins.swift use plugin routes, fixed ports (1455/56121/51121), MIT headers, and zero deprecated native files', () => {
  // Deprecated Round 3 native files must NOT exist in this plugin-route patch
  assert.equal(fs.existsSync(path.join(repoRoot, 'ios/Sources/Runtime/ComfyUINativeClient.swift')), false);
  assert.equal(fs.existsSync(path.join(repoRoot, 'ios/Sources/Runtime/SubscriptionOAuthBridge.swift')), false);

  const pinsSwift = fs.readFileSync(path.join(repoRoot, 'ios/Sources/Runtime/PluginPins.swift'), 'utf8');
  const imgGen = fs.readFileSync(path.join(repoRoot, 'ios/Sources/Runtime/ImageGen.swift'), 'utf8');
  const settings = fs.readFileSync(path.join(repoRoot, 'ios/Sources/UI/ImageGenSettingsView.swift'), 'utf8');

  for (const [name, src] of [
    ['PluginPins.swift', pinsSwift],
    ['ImageGen.swift', imgGen],
    ['ImageGenSettingsView.swift', settings],
  ]) {
    assert.ok(src.includes('Copyright (c) 2026 imsai-sh'), `${name} missing MIT copyright`);
    assert.ok(src.includes('https://github.com/imsai-sh/fish-pocket'), `${name} missing Fish Pocket repo link`);
    const codeOnly = src.replace(/^\s*\/\/.*$/gm, '');
    assert.ok(!/@Observable\b/.test(codeOnly), `${name} must not use iOS 17-only @Observable`);
    assert.ok(!/\.onChange\([^)]*initial:\s*true/.test(codeOnly), `${name} must not use iOS 17-only onChange(initial:)`);
    assert.ok(!/ALLOW_EXEC_CORE/.test(codeOnly), `${name} must not reference ALLOW_EXEC_CORE`);
    assert.ok(!/\.fileImporter/.test(codeOnly), `${name} must not use .fileImporter`);
    assert.ok(!/NWListener/.test(codeOnly), `${name} must not reimplement loopback OAuth in Swift`);
  }

  // Verify exact plugin routes & fixed loopback ports (1455 / 56121 / 51121 — NOT 5119/5180/5173)
  assert.ok(imgGen.includes('plugins/dsh-image-gen'));
  assert.ok(imgGen.includes('route("test"'));
  assert.ok(imgGen.includes('route("subscription-status")'));
  assert.ok(imgGen.includes('route("subscription-login"'));
  assert.ok(imgGen.includes('route("studio", method: "GET")'));
  assert.ok(imgGen.includes('return 1455'));
  assert.ok(imgGen.includes('return 56121'));
  assert.ok(imgGen.includes('return 51121'));
  assert.ok(!imgGen.includes('5119') && !imgGen.includes('5180') && !imgGen.includes('5173'));

  assert.ok(settings.includes('NativeDocumentPicker.present('));
  assert.ok(settings.includes('SFSafariViewController'));
  assert.ok(settings.includes('store.test('));
  assert.ok(settings.includes('store.models('));
  assert.ok(settings.includes('store.signIn('));

  // Version lock 2.6.12 / 66 untouched
  const projectYml = fs.readFileSync(path.join(repoRoot, 'ios/project.yml'), 'utf8');
  assert.ok(projectYml.includes('MARKETING_VERSION: "2.6.12"'));
  assert.ok(projectYml.includes('CURRENT_PROJECT_VERSION: "66"'));
});
