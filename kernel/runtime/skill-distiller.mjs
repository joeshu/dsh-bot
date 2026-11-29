/**
 * P2-2a: Trajectory-to-Skill Distiller
 *
 * Scans DSH append-only session trajectory events to distill recurring
 * high-success tool chains into reusable parameterized `@dsbot/skill-*`
 * macros while strictly skipping private sessions and redacting secrets.
 */

const SECRET_RE = /(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|Bearer\s+[A-Za-z0-9._-]{16,})/g

function redactString(value) {
  return String(value ?? '').replace(SECRET_RE, '[REDACTED]')
}

export class SkillDistiller {
  constructor({ minChainLength = 2, minOccurrences = 2 } = {}) {
    this.minChainLength = minChainLength
    this.minOccurrences = minOccurrences
  }

  /**
   * Distills candidate declarative skills from completed session trajectories.
   * Private sessions (`isPrivate === true`) are strictly excluded to prevent
   * cross-session leakage.
   */
  distill(trajectories = []) {
    const chainStats = new Map() // signature -> { steps, count, sampleSessions }

    for (const traj of trajectories) {
      if (!traj || traj.isPrivate === true) continue
      const events = Array.isArray(traj.events) ? traj.events : []
      const successfulTools = []
      const failedCallIds = new Set()

      for (const ev of events) {
        if (ev?.type === 'tool/result' && (ev.data?.isError === true || ev.data?.error)) {
          if (ev.data?.callId) failedCallIds.add(ev.data.callId)
        }
      }

      for (const ev of events) {
        if (ev?.type !== 'tool/call') continue
        const callId = ev.data?.callId
        if (callId && failedCallIds.has(callId)) continue
        const toolName = String(ev.data?.name ?? '').trim()
        if (!toolName) continue
        successfulTools.push({
          tool: toolName,
          argKeys: ev.data?.arguments && typeof ev.data.arguments === 'object'
            ? Object.keys(ev.data.arguments).sort()
            : [],
        })
      }

      if (successfulTools.length < this.minChainLength) continue
      const signature = successfulTools.map((s) => s.tool).join(' -> ')
      let stat = chainStats.get(signature)
      if (!stat) {
        stat = { steps: successfulTools, count: 0, sampleSessions: new Set() }
        chainStats.set(signature, stat)
      }
      stat.count += 1
      if (traj.sessionId) stat.sampleSessions.add(redactString(traj.sessionId))
    }

    const candidates = []
    let idx = 1
    for (const [signature, stat] of chainStats.entries()) {
      if (stat.count < this.minOccurrences) continue
      const slug = stat.steps.map((s) => s.tool.replace(/[^a-z0-9]+/gi, '-').toLowerCase()).join('-')
      candidates.push({
        skillId: `@dsbot/skill-${slug}-${idx++}`,
        signature,
        occurrences: stat.count,
        steps: stat.steps.map((s) => ({ tool: s.tool, paramKeys: s.argKeys })),
        sourceSessionCount: stat.sampleSessions.size,
        requiresUserConfirmation: true,
      })
    }

    return candidates.sort((a, b) => b.occurrences - a.occurrences)
  }
}
