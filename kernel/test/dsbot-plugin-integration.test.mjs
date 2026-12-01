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

test('DSBot-Plugin-1: package.json pins ds-bot@0.3.8 and overrides all 5 wildcard peers to 0.2.3-alpha.2', () => {
  const pkg = JSON.parse(fs.readFileSync(path.join(repoRoot, 'kernel/runtime/package.json'), 'utf8'));
  assert.equal(pkg.dependencies['ds-bot'], '0.3.8');
  for (const peer of [
    '@deepseek-ai/dsh-llm',
    '@deepseek-ai/dsh-scope',
    '@deepseek-ai/dsh-tools',
    '@deepseek-ai/dsh-typert-protocol',
    '@deepseek-ai/dsh-web',
  ]) {
    assert.equal(pkg.overrides?.[peer], '0.2.3-alpha.2', `missing override for ${peer}`);
  }

  assert.equal(PINS['ds-bot']?.version, '0.3.8');
  assert.equal(PINS['ds-bot']?.repository, 'Fei2411/DS-Bot');
  assert.equal(PINS['ds-bot']?.builtin, true);

  assert.equal(pinFor('ds-bot@0.3.8')?.refused, undefined);
  assert.equal(pinFor('ds-bot')?.spec, 'ds-bot@0.3.8');
  assert.equal(pinFor('ds-bot@latest')?.spec, 'ds-bot@0.3.8');
  const refused = pinFor('ds-bot@0.4.2');
  assert.equal(refused?.refused, true);
  assert.equal(refused?.wanted, '0.4.2');
  assert.ok(pinRefusal(refused).includes('DS Bot'));
});

test('DSBot-Plugin-2: enableBuiltins enables ds-bot ONCE at first start and never re-enables after user disables it', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-plugin-builtins-'));
  try {
    const enabled = new Set();
    let calls = 0;
    const manager = {
      async setBundleEnabled(name, flag) {
        calls += 1;
        if (flag) enabled.add(name);
        else enabled.delete(name);
      },
    };
    // Merged tree: both builtins (dsh-image-gen from patch A + ds-bot from patch B)
    const first = await enableBuiltins(manager, tmpDir);
    assert.deepEqual(first, ['dsh-image-gen', 'ds-bot']);
    assert.equal(enabled.has('ds-bot'), true);
    assert.equal(calls, 2);

    const record = JSON.parse(fs.readFileSync(builtinsRecord(tmpDir), 'utf8'));
    assert.equal(record['ds-bot'], '0.3.8');
    assert.equal(record['dsh-image-gen'], '0.11.4');

    // User turns ds-bot off in Plugin Manager
    enabled.delete('ds-bot');

    // Next boot must respect user choice and NOT re-enable
    const second = await enableBuiltins(manager, tmpDir);
    assert.deepEqual(second, []);
    assert.equal(enabled.has('ds-bot'), false);
    assert.equal(calls, 2);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('DSBot-Plugin-3: dsh-ios-entry, ios-plugin-manager, and prepare-dsh-runtime wire ds-bot builtins & pins cleanly', () => {
  const entry = fs.readFileSync(path.join(repoRoot, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8');
  const mgr = fs.readFileSync(path.join(repoRoot, 'kernel/runtime/ios-plugin-manager.mjs'), 'utf8');
  const prep = fs.readFileSync(path.join(repoRoot, 'scripts/prepare-dsh-runtime.py'), 'utf8');

  assert.ok(entry.includes("./ios-host-package/builtins.mjs"));
  assert.ok(entry.includes('await enableBuiltins('));
  assert.ok(mgr.includes("./ios-host-package/pins.mjs"));
  assert.ok(mgr.includes('pinFor('));
  assert.ok(prep.includes('"ios-host-package/pins.json"'));
  assert.ok(prep.includes('"ios-host-package/pins.mjs"'));
  assert.ok(prep.includes('"ios-host-package/builtins.mjs"'));
});

test('DSBot-Plugin-4: Swift team model, room view, and approvals UI cover /api/bot, group-rows (ranged + legacy), 3 approval types, MIT headers, and iOS 16.4 compatibility', () => {
  const model = fs.readFileSync(path.join(repoRoot, 'ios/Sources/Runtime/DSBotTeamModel.swift'), 'utf8');
  const room = fs.readFileSync(path.join(repoRoot, 'ios/Sources/UI/DSBotRoomView.swift'), 'utf8');
  const approvals = fs.readFileSync(path.join(repoRoot, 'ios/Sources/UI/DSBotTeamApprovalsView.swift'), 'utf8');
  const standalone = fs.readFileSync(path.join(repoRoot, 'ios/Sources/UI/StandaloneViews.swift'), 'utf8');

  for (const [name, src] of [
    ['DSBotTeamModel.swift', model],
    ['DSBotRoomView.swift', room],
    ['DSBotTeamApprovalsView.swift', approvals],
  ]) {
    assert.ok(src.includes('Copyright (c) 2026 imsai-sh'), `${name} missing MIT copyright`);
    assert.ok(src.includes('https://github.com/imsai-sh/fish-pocket'), `${name} missing repo link`);
    const codeOnly = src.replace(/^\s*\/\/.*$/gm, '');
    assert.ok(!/@Observable\b/.test(codeOnly), `${name} must not use iOS 17-only @Observable`);
    assert.ok(!/\.onChange\([^)]*initial:\s*true/.test(codeOnly), `${name} must not use iOS 17-only onChange(initial:)`);
    assert.ok(!/ALLOW_EXEC_CORE/.test(codeOnly), `${name} must not reference ALLOW_EXEC_CORE`);
    assert.ok(!/\.fileImporter/.test(codeOnly), `${name} must not use .fileImporter`);
    assert.ok(!/client\.js/.test(codeOnly), `${name} must not port client.js frontend`);
  }

  // Verify /api/bot, group-rows (both {from, anchor} & legacy replies), and 3 team approval endpoints
  assert.ok(model.includes('appendingPathComponent("api/bot")'));
  assert.ok(model.includes('call("group-rows"'));
  assert.ok(model.includes('out["from"] = fromSeq'));
  assert.ok(model.includes('out["anchor"] = anchor'));
  assert.ok(model.includes('legacyReplies'));
  assert.ok(model.includes('secretRequests'));
  assert.ok(model.includes('connectorRequests'));
  assert.ok(model.includes('mailRequests'));
  assert.ok(model.includes('secret-allow') && model.includes('secret-cancel'));
  assert.ok(model.includes('connector-connect') && model.includes('connector-request-cancel'));
  assert.ok(model.includes('mail-send-answer'));
  assert.ok(model.includes('approval-answer'));

  assert.ok(room.includes('loadLatestRoomRows(roomId: room.id)'));
  assert.ok(approvals.includes('DSBotTeamApprovalsView'));
  assert.ok(standalone.includes('DSBotTeamHubView()'));

  // Version lock 2.6.15 / 69 untouched
  const projectYml = fs.readFileSync(path.join(repoRoot, 'ios/project.yml'), 'utf8');
  assert.ok(projectYml.includes('MARKETING_VERSION: "2.6.21"'));
  assert.ok(projectYml.includes('CURRENT_PROJECT_VERSION: "75"'));
});
