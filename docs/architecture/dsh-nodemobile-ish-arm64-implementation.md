# DSH × NodeMobile × iSH ARM64 implementation

## Current status

The selected terminal engine is iSH ARM64 with an Alpine fakefs root filesystem. The source-pinned build compiles device and Simulator libraries, builds `fakefsify` from the same iSH source revision, converts the SHA-256-pinned Alpine 3.23.8 minirootfs, and records package inventory, licenses, provenance, sizes, and hashes.

The app has an Objective-C iSH bridge, a Swift PTY adapter, and `ISHRootfsStore`. The store verifies the bundled archive and manifest, extracts into a staging directory, validates the fakefs and SQLite metadata, and installs it in app-private Application Support. It refuses to overwrite an existing user rootfs when the bundled base changes. The bridge exposes only the DSH project files at `/workspace`; app metadata and session databases stay outside that mount. Symlink traversal across the host workspace boundary is rejected.

GitHub Actions run [46198419093](https://github.com/joeshu/dsh-bot/actions/runs/46198419093) passed source/rootfs verification, ARM64 Simulator and device links, and the iSH shell integration in 12.428 seconds. The test verified shell execution and exit, background-process cleanup, fakefs data surviving PTY close and revalidation, DSH/Node coexistence, Bot and Web PTY routing, and independent working directories for concurrent sessions. The linked device `.app` measured 256,529,679 expanded bytes, including DSH, NodeMobile, Python, QuickJS, and iSH. The rootfs ZIP was 4,129,738 bytes and expands to 8,747,296 bytes; it contains 16 base packages. These are Simulator/build measurements, not physical-device performance results.

The native IPA build and verifier are being switched to require this iSH runtime. That integrated IPA pipeline still needs its first CI pass. Physical-device runtime, cold app-relaunch recovery, signal behavior, memory pressure, and signed installation remain unverified. The AOT library is a 720-byte placeholder; no AOT speedup is claimed.

## Runtime model

```text
DSH 0.2.3-alpha.2
       │ existing subprocess and RPC adapters
NodeMobile 24.22.3 in the iOS app process
       │ owner-bound execution lease
       ├── iSH ARM64 engine, initialized lazily
       │     ├── persistent fakefs in Application Support
       │     ├── Alpine `ash` and BusyBox
       │     └── owner-scoped PTYs
       └── shared project files used by Bot, Web, and native UI
```

NodeMobile and DSH stay in the host app process. iSH supplies Linux syscall and process behavior inside its fake filesystem. Guest UID 0 grants root only inside that fake filesystem; it does not grant iOS root, jailbreak, Keychain access, or access beyond the app sandbox. The iSH engine shares the app address space and is not a security sandbox for malicious JavaScript plugins. DSH plugin permissions and host RPC checks remain the plugin security boundary.

The runtime binds only the app-owned project files at `/workspace`. It does not mount app metadata or DSH session storage. PTY identity is bound by the host to an owner/session lease; client-supplied session IDs or `fs_context` values are routing metadata, not authorization. The current project directory remains the existing `dsh-home/files` directory without moving files.

## User-visible terminal behavior

| Surface | Behavior |
|---|---|
| Bot `terminal_exec` | iSH ARM64 Alpine PTY; every model-generated command requires its own approval; read-only mode blocks the tool. |
| Web terminal | Interactive Alpine `ash` PTY rendered with SwiftTerm; input, resize, exit status, owner cleanup, and bounded output are handled by the shared PTY route. |
| Native terminal | Uses the same owner-bound PTY route and rootfs. |
| DSH `spawnTerminal` | Restricted to the supported Alpine shell profile. |
| DSH `spawn(argv)` | Still reports `SUBPROCESS_PTY_UNAVAILABLE`; a pipe-backed subprocess contract is not implemented. |

The terminal renderer uses bounded scrollback and render queues, ordered keyboard writes, and common control/cursor keys. OSC 52 clipboard access and terminal-originated link opens are denied. Shell output is passed to the VT parser as bytes.

## Security and recovery constraints

- Startup validates the project tree and rejects symlinks that could expose private app data. The pinned iSH patch rejects guest-created symlinks beneath the host bind mount.
- The Alpine fakefs lives in `Application Support/DSBot/ISH/AlpineRootfs`. First install uses staging plus validation before promotion.
- An existing fakefs whose version or image hash differs from the bundled base is left untouched and startup fails closed. A recoverable backup/migrate/reset flow is not implemented yet.
- The app shares one address space with iSH. Filesystem routing and DSH tool approvals do not isolate native code or malicious plugins.
- The iSH integration currently ignores `SIGPIPE` process-wide. Signal semantics and safe per-session cancellation require further work.
- Guest networking behavior has not been accepted as an isolation guarantee. Do not describe this runtime as network-isolated until the engine path is verified.

## Build and validation

On macOS with Xcode, install `meson`, `ninja`, `llvm`, `lld`, and `libarchive`, then run:

```sh
bash scripts/build-unsigned-ipa.sh
```

The script builds the pinned iSH ARM64 libraries and Alpine fakefs when they are absent, links iSH into the unsigned IPA, embeds rootfs and license metadata, and validates the result. It emits the IPA, `ipa-report.json`, `source.json`, and checksums. Reports include the iSH rootfs size and hash. CI retains the iSH source and build artifact separately from the candidate IPA.

The integrated IPA workflow must pass these checks before a candidate can be staged:

1. Pinned source, build, license, rootfs, ZIP path, CRC, and SQLite checks.
2. ARM64 device and Simulator links with iSH enabled.
3. Simulator shell, Bot/Web routing, fakefs, boundary, process-cleanup, and concurrent-cwd integration.
4. IPA verification requiring the iSH rootfs manifest, hash, license files, and runtime declaration.
5. Existing DSH, NodeMobile, privacy, unsigned-package, and lockfile checks.

Staging also verifies that the source artifact rootfs hash matches the IPA and attaches a checksummed source/build archive with the pinned source tarballs, build scripts, headers, rootfs manifest, and licenses. Promotion verifies that archive before using the signed-device evidence gate.

A CI pass establishes build and Simulator behavior. Stable release promotion still needs signed physical-device evidence for install/upgrade, offline start, shell operation, background/relaunch recovery, and plugin/session restoration, plus device memory and performance measurements.

## Remaining implementation steps

### 1. Finish the release pipeline

The current source changes make the regular iOS candidate build compile iSH, package its persistent fakefs, select iSH as the runtime backend, and validate its IPA contents. Run the integrated workflow and fix any compile, link, packaging, or verifier failures before promoting this build path.

### 2. Recovery and process semantics

Add a versioned rootfs migration/reset flow that backs up existing user state before replacing a base image. Test cold install, warm start, app termination during install, app relaunch, and upgrades across a rootfs version change. Verify foreground signals, Ctrl-C, resize, exit status, timeout, and close without changing NodeMobile process-wide handlers.

### 3. Complete the DSH subprocess contract

Implement pipe-backed `spawn(argv)` separately from PTYs. Preserve argv boundaries, cwd, environment, exit status, cancellation, and resource cleanup. Keep process ownership and file access tied to host-issued DSH leases.

### 4. On-demand tools

The base rootfs has BusyBox utilities. A tool catalog and UI for user-selected packages are not implemented. Any installer should resolve Alpine dependencies, verify repository signatures and package hashes, stage changes transactionally, and avoid silently retrying the original command after installation. Keep package installation unavailable until the signing, rollback, and offline behavior are defined.

### 5. Measure performance on devices

Current build limits allow four PTYs and cap iSH anonymous pages, but have not been tuned on physical devices or coordinated with Node/WebAssembly memory. Measure cold/warm boot, command and PTY latency, peak resident memory, threads, file descriptors, app bundle/IPA growth, and cleanup on supported iPhones. AOT remains disabled until the image ABI and engine build ID can be matched and a representative benchmark shows a repeatable benefit.
