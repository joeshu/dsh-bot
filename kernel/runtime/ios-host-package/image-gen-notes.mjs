// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/engine/plugins/ios-host/image-gen-notes.mjs
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: drops closed-canvas note when running in DS-Bot iOS app and injects
// DS-Bot's native `设置 → 智能体生图` guidance instead of Fish Pocket's brand/navigation path.

/** The plugin's canvas context, and how its text starts while no canvas is open. */
export const CANVAS_CONTEXT = 'dsh-image-gen:canvas';
export const CANVAS_CLOSED = 'Image-gen workbench canvas: not connected.';

/**
 * In the DS-Bot iOS app, image generation is configured in `设置 → 智能体生图`
 * rather than the Web workbench's `Settings > Plugins > Image generation`.
 */
export const IMAGE_CONTEXT = 'dsh-image-gen:image-defaults';
export const WEB_SETTINGS_PATH = 'Settings > Plugins > Image generation';
export const SETTINGS_CONTEXT = 'dsbot:image-settings';
export const SETTINGS_NOTE = [
  'In the DS-Bot iOS app, image generation is configured in Settings → 智能体生图: the default provider, Keychain-stored API keys (OpenAI, OpenAI-compatible, Seedream, DashScope, Zhipu GLM, Google, xAI), local ComfyUI endpoint, and on-device subscription sign-in.',
  `Image tool errors that say "${WEB_SETTINGS_PATH}" mean that page.`,
].join(' ');

/**
 * Drop the plugin's closed-canvas note from an assembly so the model does not tell
 * iOS users to open a desktop workbench canvas when they send a PencilKit markup image.
 * @param {{ contexts: { name: string, text: string, interpolate?: boolean }[] }} assembly
 * @returns the same assembly, changed in place.
 */
export function dropClosedCanvas(assembly) {
  if (!assembly || !Array.isArray(assembly.contexts)) return assembly;
  const index = assembly.contexts.findIndex((entry) => entry && entry.name === CANVAS_CONTEXT);
  if (index !== -1 && typeof assembly.contexts[index].text === 'string' && assembly.contexts[index].text.startsWith(CANVAS_CLOSED)) {
    assembly.contexts.splice(index, 1);
  }
  return assembly;
}

/**
 * Add DS-Bot's native image-settings guidance after the plugin's image context, when present.
 * @param {{ contexts: { name: string, text: string, interpolate?: boolean }[] }} assembly
 * @returns the same assembly, changed in place.
 */
export function addSettingsNote(assembly) {
  if (!assembly || !Array.isArray(assembly.contexts)) return assembly;
  const index = assembly.contexts.findIndex((entry) => entry && entry.name === IMAGE_CONTEXT);
  if (index !== -1 && !assembly.contexts.some((entry) => entry && entry.name === SETTINGS_CONTEXT)) {
    assembly.contexts.splice(index + 1, 0, { name: SETTINGS_CONTEXT, text: SETTINGS_NOTE, interpolate: false });
  }
  return assembly;
}

/** Apply both transformations to every system-prompt assembly on a Cordis context. */
export function installImageGenNotes(ctx) {
  if (!ctx || typeof ctx.on !== 'function') return;
  ctx.on('system-prompt/assemble', async (_assembly, _context, next) => addSettingsNote(dropClosedCanvas(await next())));
}
