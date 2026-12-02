import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  CANVAS_CONTEXT,
  CANVAS_CLOSED,
  IMAGE_CONTEXT,
  SETTINGS_CONTEXT,
  SETTINGS_NOTE,
  dropClosedCanvas,
  addSettingsNote,
  installImageGenNotes,
} from '../runtime/ios-host-package/image-gen-notes.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '../..');

test('F5: image-gen-notes drops closed canvas note and injects DS-Bot native settings note', async () => {
  const assembly = {
    contexts: [
      { name: CANVAS_CONTEXT, text: `${CANVAS_CLOSED} Ask user to open web workbench.` },
      { name: IMAGE_CONTEXT, text: 'Default provider: openai' },
    ],
  };

  dropClosedCanvas(assembly);
  assert.equal(assembly.contexts.some((c) => c.name === CANVAS_CONTEXT), false);

  addSettingsNote(assembly);
  const injected = assembly.contexts.find((c) => c.name === SETTINGS_CONTEXT);
  assert.ok(injected, 'DS-Bot settings note must be injected');
  assert.equal(injected.interpolate, false);
  assert.ok(injected.text.includes('智能体生图'));
  assert.ok(!/Fish Pocket/i.test(SETTINGS_NOTE), 'Must not contain Fish Pocket branding');

  // Calling addSettingsNote twice must be idempotent
  addSettingsNote(assembly);
  assert.equal(assembly.contexts.filter((c) => c.name === SETTINGS_CONTEXT).length, 1);

  // Open canvas note must NOT be dropped
  const openAssembly = {
    contexts: [{ name: CANVAS_CONTEXT, text: 'Image-gen workbench canvas: connected (1024x1024).' }],
  };
  dropClosedCanvas(openAssembly);
  assert.equal(openAssembly.contexts.length, 1);

  // installImageGenNotes registers system-prompt/assemble hook
  let registeredEvent = null;
  let handler = null;
  installImageGenNotes({
    on(event, fn) {
      registeredEvent = event;
      handler = fn;
    },
  });
  assert.equal(registeredEvent, 'system-prompt/assemble');
  const out = await handler(null, null, async () => ({
    contexts: [
      { name: CANVAS_CONTEXT, text: `${CANVAS_CLOSED} details` },
      { name: IMAGE_CONTEXT, text: 'defaults' },
    ],
  }));
  assert.equal(out.contexts.some((c) => c.name === CANVAS_CONTEXT), false);
  assert.equal(out.contexts.some((c) => c.name === SETTINGS_CONTEXT), true);
});

test('F5: v4-profile-boot.mjs wires installImageGenNotes and prepare-dsh-runtime.py stages it', () => {
  const bootSrc = fs.readFileSync(path.join(repoRoot, 'kernel/runtime/v4-profile-boot.mjs'), 'utf8');
  const prepSrc = fs.readFileSync(path.join(repoRoot, 'scripts/prepare-dsh-runtime.py'), 'utf8');
  assert.ok(bootSrc.includes("./ios-host-package/image-gen-notes.mjs"));
  assert.ok(bootSrc.includes('installImageGenNotes(hostCtx)'));
  assert.ok(prepSrc.includes('"ios-host-package/image-gen-notes.mjs"'));
});

test('F1-F5: All ported Fish Pocket files preserve MIT attribution (Copyright (c) 2026 imsai-sh)', () => {
  const portedFiles = [
    'ios/Sources/UI/FilePreviewSupport.swift',
    'ios/Sources/Runtime/SubmissionQueue.swift',
    'ios/Sources/App/ShortcutIntents.swift',
    'ios/Sources/App/AppShortcuts.swift',
    'ios/Sources/UI/MarkupCanvas.swift',
    'ios/Sources/Runtime/ImageGen.swift',
    'ios/Sources/UI/ImageGenSettingsView.swift',
    'kernel/runtime/ios-host-package/image-gen-notes.mjs',
  ];
  for (const rel of portedFiles) {
    const content = fs.readFileSync(path.join(repoRoot, rel), 'utf8');
    assert.ok(content.includes('Copyright (c) 2026 imsai-sh'), `${rel} missing MIT copyright`);
    assert.ok(content.includes('https://github.com/imsai-sh/fish-pocket'), `${rel} missing repo link`);
    assert.ok(content.includes('Original file: fish-pocket/'), `${rel} missing original source path`);
  }
});

test('F1-F5: iOS 16.4 compatibility, privacy rules, and hard constraints hold', () => {
  // 1. Version lock 2.6.15 / 69 & no ALLOW_EXEC_CORE
  const projectYml = fs.readFileSync(path.join(repoRoot, 'ios/project.yml'), 'utf8');
  assert.ok(projectYml.includes('MARKETING_VERSION: "2.6.30"'));
  assert.ok(projectYml.includes('CURRENT_PROJECT_VERSION: "84"'));

  // 2. No iOS 17-only @Observable or two-parameter .onChange(of:initial:) in new/ported Swift files
  const swiftFiles = [
    'ios/Sources/UI/FilePreviewSupport.swift',
    'ios/Sources/UI/CodeEditorPreviewSheet.swift',
    'ios/Sources/Runtime/SubmissionQueue.swift',
    'ios/Sources/App/ShortcutIntents.swift',
    'ios/Sources/App/AppShortcuts.swift',
    'ios/Sources/UI/MarkupCanvas.swift',
    'ios/Sources/Runtime/ImageGen.swift',
    'ios/Sources/UI/ImageGenSettingsView.swift',
  ];
  for (const rel of swiftFiles) {
    const raw = fs.readFileSync(path.join(repoRoot, rel), 'utf8');
    const codeOnly = raw.replace(/^\s*\/\/.*$/gm, '');
    assert.ok(!/@Observable\b/.test(codeOnly), `${rel} uses iOS 17-only @Observable`);
    assert.ok(!/\.onChange\([^)]*initial:\s*true/.test(codeOnly), `${rel} uses iOS 17-only onChange(initial:)`);
    assert.ok(!/ALLOW_EXEC_CORE/.test(codeOnly), `${rel} must not reference ALLOW_EXEC_CORE`);
  }

  // 3. F3 ShortcutIntents excludes private bots & degrades cleanly when App Group is unavailable
  const hostSrc = fs.readFileSync(path.join(repoRoot, 'ios/Sources/Runtime/LocalAgentHost.swift'), 'utf8');
  assert.ok(hostSrc.includes('.filter { !$0.isPrivate }'), 'F3 must exclude private bots from ShortcutTargets');
  assert.ok(hostSrc.includes('ShortcutTargets.write(bots: publicShortcutBots)'));
  assert.ok(hostSrc.includes('queuedSubmissionsBySession'));
  assert.ok(hostSrc.includes('func enqueueMessage('));
  assert.ok(hostSrc.includes('func importMarkedImage('));

  const intentsSrc = fs.readFileSync(path.join(repoRoot, 'ios/Sources/App/ShortcutIntents.swift'), 'utf8');
  assert.ok(intentsSrc.includes('containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)'));
  assert.ok(intentsSrc.includes('.applicationSupportDirectory'));

  // 4. F5 ImageGen uses KeychainBridge and never hardcodes API keys
  const imageGenSrc = fs.readFileSync(path.join(repoRoot, 'ios/Sources/Runtime/ImageGen.swift'), 'utf8');
  assert.ok(imageGenSrc.includes('KeychainBridge'));
  assert.ok(!/sk-[A-Za-z0-9]{20,}/.test(imageGenSrc), 'Must never contain hardcoded API keys');
});
