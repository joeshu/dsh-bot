/**
 * P2-2b: Multi-Session Parallel Workspace Isolator & Serialized Mutation Lock
 *
 * Enforces three isolation guarantees for concurrent foreground + background sessions:
 *   1. Filesystem path fencing under `/workspace/sessions/<sanitized-sid>`
 *   2. Serialized write lock for `mutateProfile` & APK overlay mutations
 *   3. Foreground-priority concurrency quota (foreground primary vs background)
 */

import path from 'node:path'

function sanitizeSessionSegment(sessionId) {
  const clean = String(sessionId ?? '').replace(/[^a-zA-Z0-9._-]/g, '_')
  if (!clean || clean === '.' || clean === '..') {
    throw new Error(`Invalid sessionId for workspace isolation: ${JSON.stringify(sessionId)}`)
  }
  return clean
}

export class SessionWorkspaceIsolator {
  constructor({ workspaceRoot = '/workspace', maxBackgroundConcurrent = 2 } = {}) {
    this.workspaceRoot = workspaceRoot.replace(/\/+$/, '') || '/workspace'
    this.maxBackgroundConcurrent = maxBackgroundConcurrent
    this.mutationQueue = Promise.resolve()
    this.activeBackgroundSessions = new Set()
    this.foregroundSessionId = null
  }

  sessionRoot(sessionId) {
    return `${this.workspaceRoot}/sessions/${sanitizeSessionSegment(sessionId)}`
  }

  /**
   * Resolves a relative path strictly inside `/workspace/sessions/<sid>`,
   * throwing on any directory traversal escape attempt.
   */
  resolveScopedPath(sessionId, relativePath = '.') {
    const base = this.sessionRoot(sessionId)
    const resolved = path.posix.resolve(base, String(relativePath ?? '.'))
    if (resolved !== base && !resolved.startsWith(`${base}/`)) {
      throw new Error(`Path escape blocked for session "${sessionId}": ${relativePath}`)
    }
    return resolved
  }

  /**
   * Serializes profile/overlay mutations across concurrent sessions so
   * parallel installs/unmounts never tear manifests.
   */
  withMutationLock(fn) {
    const run = this.mutationQueue.then(() => fn())
    this.mutationQueue = run.catch(() => {})
    return run
  }

  admitTurn(sessionId, { isForeground = false } = {}) {
    if (isForeground) {
      this.foregroundSessionId = sessionId
      return { admitted: true, priority: 'foreground' }
    }
    if (this.activeBackgroundSessions.has(sessionId)) {
      return { admitted: true, priority: 'background' }
    }
    if (this.activeBackgroundSessions.size >= this.maxBackgroundConcurrent) {
      return {
        admitted: false,
        reason: `Background session concurrency limit reached (${this.maxBackgroundConcurrent}).`,
      }
    }
    this.activeBackgroundSessions.add(sessionId)
    return { admitted: true, priority: 'background' }
  }

  releaseTurn(sessionId) {
    this.activeBackgroundSessions.delete(sessionId)
    if (this.foregroundSessionId === sessionId) {
      this.foregroundSessionId = null
    }
  }

  stats() {
    return {
      workspaceRoot: this.workspaceRoot,
      foregroundSessionId: this.foregroundSessionId,
      activeBackgroundCount: this.activeBackgroundSessions.size,
      maxBackgroundConcurrent: this.maxBackgroundConcurrent,
    }
  }
}
