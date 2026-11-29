/**
 * v4 Stage-A core boot — direct DSH boot using the CURRENT dsh-app-boot API.
 *
 * Replaces the vendored runProfile()
 * (kernel/runtime/vendor/dsh-profile-boot/lib/profile-boot-QhDEDXsF.js),
 * which is INCOMPATIBLE with the installed @deepseek-ai/dsh-app-boot
 * 0.2.3-alpha.2: the vendored bundle builds profileContext WITHOUT
 * `overlayPaths`, but the installed readProfilePatches() requires it
 * (`context.overlayPaths.flatMap`) and crashes boot with
 * "TypeError: Cannot read properties of undefined (reading 'flatMap')".
 * The vendored bundle was built against an older dsh-app-boot where the
 * field was named `overlays`. The boot smoke test (scripts/smoke-v4-boot.mjs)
 * caught this: the entry could not boot at all with the vendored wrapper.
 *
 * This module calls Cordis boot() directly with a ProfileContext that
 * matches the installed DSH type exactly (including `overlayPaths`), and
 * ports the two helpers DSH does not export (createAppReady,
 * createProcessShutdown) faithfully from the vendored bundle. If a future
 * DSH exports them, delete the ports and import them instead.
 *
 * The vendored bundle is no longer imported by the entry and is no longer
 * staged into the IPA (see scripts/prepare-dsh-runtime.py). It is kept in
 * the repo only as the reference the ports below were taken from.
 *
 * What this does, step by step (same contract as the old runProfile):
 *   1. Installs the HTTP proxy from the layered environment.
 *   2. Builds the ProfileContext (dir, patchPath, installAnchor,
 *      startedBundles, cwd, home, overlayPaths, telemetry flag).
 *   3. Writes the empty root config (cordis.yml) the Loader anchors on.
 *   4. Computes the runtime resolution and the patch stack via the
 *      installed readProfilePatches() (bundle + profile + home + overlays).
 *   5. Boots the Cordis root ctx, provides profileContext + launch
 *      environment, mounts PluginPackages, provides the cmdline host.
 *   6. Returns { ctx, shutdown } — ctx is the DSH root context, shutdown
 *      is the bounded process-shutdown controller.
 */

import { writeFileSync } from 'node:fs'
import { join } from 'node:path'
import {
  PluginPackages,
  boot,
  createRuntimeResolution,
  installFailLoud,
  readProfilePatches,
} from '@deepseek-ai/dsh-app-boot'
import { resolveDshHome } from '@deepseek-ai/dsh-home-paths'
import { installProxyFromEnvironment } from '@deepseek-ai/dsh-http-proxy'
import { DSH_LAUNCH_ENVIRONMENT_KEY } from '@deepseek-ai/dsh-launch-environment'
import { provideCmdline } from '@deepseek-ai/dsh-cmdline'

const NAME = 'dsh'

/** Root config filename inside a profile directory. */
const PROFILE_ROOT_FILENAME = 'cordis.yml'

/** The empty root entry list every profile tree patches over. */
const PROFILE_ROOT_CONFIG = `# dsh profile root — an empty entry list. The tree is composed as patches:
# each bundle in package.json's dsh.profile.bundles, then cordis.patch.yml, then any
# --patch overlays. Edit cordis.patch.yml, not this file.
[]
`

/** Maximum grace allowed for the application tree to dispose before process exit. */
const PROCESS_SHUTDOWN_TIMEOUT_MS = 5e3

/**
 * Launcher-owned readiness signal committed only after boot and host setup
 * succeed. Ported faithfully from the vendored profile-boot bundle (DSH
 * does not export it); delete this port if a future DSH does.
 */
function createAppReady() {
  let ready = false
  const listeners = new Set()
  return {
    service: {
      onReady(listener) {
        if (ready) {
          listener()
          return () => {}
        }
        listeners.add(listener)
        return () => {
          listeners.delete(listener)
        }
      },
    },
    commit() {
      if (ready) return
      ready = true
      for (const listener of [...listeners]) listener()
      listeners.clear()
    },
  }
}

/**
 * Bounded, escalating process shutdown for the long-lived CLI surfaces.
 * Ported faithfully from the vendored profile-boot bundle (DSH does not
 * export it); delete this port if a future DSH does.
 */
function createProcessShutdown(dispose, forceExit = (code) => {
  process.exit(code)
}, complete = (code) => {
  process.exitCode = code
}, timeoutMs = PROCESS_SHUTDOWN_TIMEOUT_MS) {
  let pending
  let timeout
  let completed = false
  let forceExited = false
  const clearExitTimeout = () => {
    if (timeout !== undefined) clearTimeout(timeout)
  }
  const forceExitOnce = (code) => {
    if (forceExited) return
    forceExited = true
    clearExitTimeout()
    forceExit(code)
  }
  const completeOnce = (code) => {
    if (completed || forceExited) return
    completed = true
    clearExitTimeout()
    complete(code)
  }
  const start = (code, forceAfterDispose) => {
    if (pending !== undefined) return pending
    timeout = setTimeout(() => {
      forceExitOnce(code)
    }, timeoutMs)
    pending = Promise.resolve().then(dispose).then(() => {
      if (forceAfterDispose) forceExitOnce(code)
      else completeOnce(code)
    }, () => {
      forceExitOnce(code)
    })
    return pending
  }
  return {
    shutdown(code) {
      return start(code, false)
    },
    interrupt(code) {
      if (pending !== undefined) {
        forceExitOnce(code)
        return
      }
      start(code, true)
    },
  }
}

/** Render a profile name as an RFC 9110 `User-Agent` product version. */
function userAgentProfile(name) {
  return encodeURIComponent(name).replace(/[()]/g, (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`)
}

/**
 * Boot one profile invocation end to end and leave process lifetime to the
 * mounted plugins (or to a one-shot runner the composition mounts).
 * @param options - environment snapshot, profile name, overlays, and the booted app's own arguments.
 * @returns the settled root context and the shutdown controller.
 * @throws after disposing startup resources; cleanup failures retain the original error.
 */
export async function runV4Profile(options) {
  process.env.DSH_USER_AGENT_SUFFIX = `dsh-profile/${userAgentProfile(options.profile)}`
  const disposeProxy = await installProxyFromEnvironment(options.environment, (message) => {
    process.stderr.write(`${NAME}: ${message}\n`)
  })
  const app = {}
  let disposal
  const dispose = () => disposal ??= (async () => {
    const failures = []
    for (const release of [() => app.current?.fiber.dispose(), disposeProxy]) {
      try {
        await release()
      } catch (error) {
        failures.push(error)
      }
    }
    if (failures.length === 1) throw failures[0]
    if (failures.length > 1) throw new AggregateError(failures, 'dsh: profile cleanup failed')
  })()
  try {
    const profile = options.resolvedProfile?.profile
    if (!profile) throw new Error('runV4Profile requires options.resolvedProfile.profile')
    const installAnchor = options.resolvedProfile?.installAnchor
    if (typeof installAnchor !== 'string' || !installAnchor) {
      throw new Error('runV4Profile requires options.resolvedProfile.installAnchor')
    }
    // The empty root config is always rewritten: the whole composition is
    // patch layers, and the vendored Loader's tree write-back can bake
    // composed rows into this file — which would duplicate every bundle
    // insert on the next boot.
    writeFileSync(join(profile.dir, PROFILE_ROOT_FILENAME), PROFILE_ROOT_CONFIG)
    const resolution = await createRuntimeResolution({ installAnchor, profile })
    const appReady = createAppReady()
    const shutdown = createProcessShutdown(dispose)
    const signalShutdown = new AbortController()
    const interrupt = (code) => {
      signalShutdown.abort()
      shutdown.interrupt(code)
    }
    process.on('SIGTERM', () => {
      interrupt(0)
    })
    process.on('SIGINT', () => {
      interrupt(130)
    })
    installFailLoud(NAME, process, async () => {
      await app.current?.fiber.dispose()
    })
    const rootConfig = join(profile.dir, PROFILE_ROOT_FILENAME)
    const profileContext = {
      name: options.profile,
      ...(options.packageManager === undefined ? {} : { packageManager: options.packageManager }),
      dir: profile.dir,
      patchPath: profile.patchPath,
      installAnchor,
      startedBundles: profile.layers.map((layer) => layer.packageName),
      cwd: process.cwd(),
      home: resolveDshHome(),
      // REQUIRED by the installed readProfilePatches(): absolute
      // command-line overlay files in argv order. The vendored wrapper
      // omitted this field (it used the old `overlays` name) and crashed.
      overlayPaths: Array.isArray(options.patchFiles) ? [...options.patchFiles] : [],
      telemetryDisabledEnv: process.env.DSH_TELEMETRY_DISABLED,
    }
    const ctx = await boot(NAME, rootConfig, readProfilePatches(NAME, profileContext, profile), async (hostCtx) => {
      app.current = hostCtx
      hostCtx.provide('profileContext', profileContext)
      hostCtx.provide(DSH_LAUNCH_ENVIRONMENT_KEY, options.environment)
      await hostCtx.plugin(PluginPackages, { resolution })
      provideCmdline(hostCtx, {
        args: options.args,
        exit: (code) => void shutdown.shutdown(code),
        ready: appReady.service,
      })
    })
    app.current = ctx
    if (!signalShutdown.signal.aborted && ctx.fiber.state === 2 && ctx.get('loader') !== undefined) appReady.commit()
    return {
      ctx,
      shutdown,
    }
  } catch (error) {
    try {
      await dispose()
    } catch (cleanupError) {
      throw new AggregateError([error, cleanupError], 'dsh: profile startup and cleanup failed')
    }
    throw error
  }
}
