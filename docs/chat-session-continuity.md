# Chat continuity acceptance checks

Base: `6ecd3201` (DS Bot 2.6.30, build 84). This patch does not change the release version.

## Device checks

1. In normal approval mode, choose a chat and request two separate harmless writes to scratch files. While reading earlier messages, the first confirmation should stay accessible above the composer, without scrolling the transcript to the end. Accept one and deny the other. Verify only the accepted file exists. If the approval transport fails while the turn is still active, the card should remain with a retryable feedback message.
2. In sandbox quiet mode, a step not requiring confirmation must not create an empty approval area, scroll trigger, or pending phase. An action that still requires an explicit decision must show its card. The app must not loosen the underlying enforcement to change layout.
3. Reopen a chat with more than one page of history after navigating away, then after force quitting and relaunching. The latest message should be visible on initial display. Load older history and verify ordering, no duplicates, and no jump back to the newest message while reading. Verify jumping to an explicit search result takes precedence and pressing Send re-enables following the current output. Repeat on iOS 16/17 and 18+ because their initial-scroll implementations differ.
4. Use a controllable model stream that returns a fragment and then a transient error. During the two-minute retry window, tap “重试本步” twice. The same live turn should retry its model step once for that request, without repeating a tool action or inserting a duplicate user message. Close and reopen to verify the incomplete fragment is retained. Stop/expiry/app restart ends the live retry window; after that, “准备草稿” only stages an editable message without sending it. This is not provider-level token-offset resume.

## Verification commands

Run these against the pinned runtime with Node 24.22.3 after installing the runtime dependencies with `npm ci --prefix kernel/runtime`:

```sh
python3 scripts/prepare-dsh-runtime.py
python3 scripts/smoke-dsh-runtime.py
npm --prefix kernel test
python3 -m unittest discover -s scripts/tests
git diff --check
```

The runtime smoke test uses the app's private socket RPC with a local fixture, not an external provider. It checks two real approval requests, invalid and repeated actions, model retry, absence of write side effects when retrying, pagination without overlap, cancellation, and history after restarting the runtime. Source checks do not replace SwiftUI compilation or device testing.
