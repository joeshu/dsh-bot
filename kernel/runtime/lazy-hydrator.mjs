/**
 * P0-2a: Two-Stage Cold Boot & Single-Flight Lazy Hydrator
 *
 * Splits runtime startup into:
 *   Stage A (Boot-Core): minimal IPC, SQLite index, auth state, and core
 *     non-deferred anchor tools so Swift UI receives `runtime.ready` fast.
 *   Stage B (Lazy Hydrator): on-demand, single-flight initialization for
 *     heavy presets (creator / ptc-python / redteam), third-party plugins,
 *     and iSH ARM64 rootfs mounting.
 */

export class LazyHydrator {
  constructor() {
    this.loaders = new Map()
    this.hydrated = new Map()
    this.inFlight = new Map()
    this.stageATimingMs = null
    this.coreReady = false
  }

  /**
   * Registers a lazy Stage-B initializer for a named capability key
   * (e.g. "preset:ptc-python", "plugin:@dsbot/foo", "engine:ish-rootfs").
   */
  register(key, loader) {
    if (typeof key !== 'string' || !key.trim()) {
      throw new TypeError('LazyHydrator.register requires a non-empty key')
    }
    if (typeof loader !== 'function') {
      throw new TypeError(`LazyHydrator loader for "${key}" must be a function`)
    }
    this.loaders.set(key, loader)
  }

  /**
   * Runs Stage A (Boot-Core) and records cold-start latency.
   */
  async bootCore(coreTasks = []) {
    const t0 = performance.now()
    for (const task of coreTasks) {
      if (typeof task === 'function') {
        await task()
      }
    }
    this.stageATimingMs = Math.round((performance.now() - t0) * 100) / 100
    this.coreReady = true
    return { ready: true, stageATimingMs: this.stageATimingMs }
  }

  /**
   * Single-flight Stage-B hydration: concurrent callers requesting the same
   * key share one Promise and never double-initialize.
   */
  async ensure(key, context = undefined) {
    if (this.hydrated.has(key)) {
      return this.hydrated.get(key)
    }
    if (this.inFlight.has(key)) {
      return this.inFlight.get(key)
    }
    const loader = this.loaders.get(key)
    if (!loader) {
      throw new Error(`No lazy hydrator registered for "${key}"`)
    }
    const promise = Promise.resolve()
      .then(() => loader(context))
      .then((result) => {
        this.hydrated.set(key, result)
        this.inFlight.delete(key)
        return result
      })
      .catch((err) => {
        this.inFlight.delete(key)
        throw err
      })
    this.inFlight.set(key, promise)
    return promise
  }

  isHydrated(key) {
    return this.hydrated.has(key)
  }

  evict(key) {
    return this.hydrated.delete(key)
  }

  status() {
    return {
      coreReady: this.coreReady,
      stageATimingMs: this.stageATimingMs,
      registeredKeys: Array.from(this.loaders.keys()),
      hydratedKeys: Array.from(this.hydrated.keys()),
    }
  }
}
