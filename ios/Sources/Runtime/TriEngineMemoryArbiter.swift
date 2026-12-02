import Foundation

/// Execution engine participating in the shared single-process iOS Jetsam pool.
public enum EngineKind: String, Sendable, CaseIterable {
    case nodeSupervisor
    case nodeWorker
    case pyodideWasm
    case nativePython
    case jsSandboxWorker
    case ishArm64
}

/// Admission priority; foreground primary session receives a 60% protected budget share.
public enum LeasePriority: Int, Sendable, Comparable {
    case prefetch = 0
    case backgroundSession = 1
    case activeTool = 2
    case foregroundPrimary = 3

    public static func < (lhs: LeasePriority, rhs: LeasePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct MemoryLease: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let engine: EngineKind
    public let sessionId: String
    public let grantedMB: Int
    public let priority: LeasePriority
    public let grantedAt: Date

    public init(
        id: UUID = UUID(),
        engine: EngineKind,
        sessionId: String,
        grantedMB: Int,
        priority: LeasePriority,
        grantedAt: Date = Date()
    ) {
        self.id = id
        self.engine = engine
        self.sessionId = sessionId
        self.grantedMB = grantedMB
        self.priority = priority
        self.grantedAt = grantedAt
    }
}

public enum EvictionAction: Sendable, Equatable {
    case recycleIdlePyodide
    case gcNativePython(clearSessions: Bool)
    case terminateJsSandboxWorkers
    case hibernateIdleSessionFibers(preserveForegroundOnly: Bool)
    case flushIshCaches
    case triggerNodeIncrementalGC
    case abortNonPrimaryTurns
    case rejectHeavyAdmission(reason: String)
}

/// P0-3: Active single-process tri-engine memory arbiter coordinating
/// NodeMobile V8 (DSH + JS Sandbox), Route C Native Python, and iSH ARM64 against iOS Jetsam limits.
@MainActor
public final class TriEngineMemoryArbiter: ObservableObject {
    public static let shared = TriEngineMemoryArbiter()

    @Published public private(set) var activeLeases: [UUID: MemoryLease] = [:]
    @Published public private(set) var lastEvictionActions: [EvictionAction] = []

    /// Callback bridged to Node RPC (`runtime.memory.evict`) & iSH / Native Python runtimes.
    public var onEvictionActions: (([EvictionAction]) async -> Void)?

    private let budget: MemoryGovernor.TriEngineMemoryBudget

    public init(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        self.budget = MemoryGovernor.recommendedTriEngineBudget(physicalMemoryBytes: physicalMemoryBytes)
    }

    public var totalGrantedMB: Int {
        activeLeases.values.reduce(0) { $0 + $1.grantedMB }
    }

    public func grantedMB(for engine: EngineKind) -> Int {
        activeLeases.values.filter { $0.engine == engine }.reduce(0) { $0 + $1.grantedMB }
    }

    /// Requests an active memory lease before launching Native Python, JS Sandbox Worker,
    /// opening an iSH PTY/Pipe, or loading heavy session plugins.
    public func requestLease(
        engine: EngineKind,
        sessionId: String,
        requestedMB: Int,
        priority: LeasePriority,
        snapshot: MemoryTelemetrySnapshot? = nil
    ) -> MemoryLease? {
        guard requestedMB > 0 else { return nil }
        let snap = snapshot ?? MemoryGovernor.shared.refreshSnapshot()

        // Hard admission gate under Critical or Urgent pressure for non-primary work.
        if snap.tier == .critical {
            return nil
        }
        if snap.tier == .urgent && priority < .foregroundPrimary {
            return nil
        }

        let engineCeilingMB = ceilingMB(for: engine)
        let currentEngineMB = grantedMB(for: engine)

        // Reserve 60% of engine ceiling for foregroundPrimary work when background tasks compete.
        let allowedForPriority: Int
        if priority <= .backgroundSession {
            allowedForPriority = Int(Double(engineCeilingMB) * 0.40)
        } else {
            allowedForPriority = engineCeilingMB
        }

        if currentEngineMB + requestedMB > allowedForPriority {
            return nil
        }
        if snap.availableMB > 0 && Double(requestedMB) > snap.availableMB - 120.0 {
            return nil
        }

        let lease = MemoryLease(
            engine: engine,
            sessionId: sessionId,
            grantedMB: requestedMB,
            priority: priority
        )
        activeLeases[lease.id] = lease
        return lease
    }

    public func releaseLease(_ leaseId: UUID) {
        activeLeases.removeValue(forKey: leaseId)
    }

    public func releaseAllLeases(forSession sessionId: String) {
        activeLeases = activeLeases.filter { $0.value.sessionId != sessionId }
    }

    /// Deterministic 4-tier Jetsam shedding ladder (zero-data-loss first).
    @discardableResult
    public func enforcePressureLadder(
        tier: MemoryPressureTier,
        availableMB: Double
    ) async -> [EvictionAction] {
        var actions: [EvictionAction] = []
        switch tier {
        case .normal:
            break
        case .warning:
            actions = [
                .recycleIdlePyodide,
                .gcNativePython(clearSessions: false),
                .hibernateIdleSessionFibers(preserveForegroundOnly: false)
            ]
        case .urgent:
            actions = [
                .recycleIdlePyodide,
                .gcNativePython(clearSessions: true),
                .terminateJsSandboxWorkers,
                .hibernateIdleSessionFibers(preserveForegroundOnly: true),
                .flushIshCaches,
                .triggerNodeIncrementalGC,
                .rejectHeavyAdmission(reason: String(format: "Jetsam 余量紧张 (%.0f MB)", availableMB))
            ]
        case .critical:
            actions = [
                .recycleIdlePyodide,
                .gcNativePython(clearSessions: true),
                .terminateJsSandboxWorkers,
                .hibernateIdleSessionFibers(preserveForegroundOnly: true),
                .flushIshCaches,
                .triggerNodeIncrementalGC,
                .abortNonPrimaryTurns,
                .rejectHeavyAdmission(reason: String(format: "Jetsam 临界 (%.0f MB)", availableMB))
            ]
        }
        lastEvictionActions = actions
        if !actions.isEmpty, let handler = onEvictionActions {
            await handler(actions)
        }
        return actions
    }

    private func ceilingMB(for engine: EngineKind) -> Int {
        switch engine {
        case .nodeSupervisor: return budget.supervisorOldSpaceMB
        case .nodeWorker: return budget.workerHeapMB
        case .pyodideWasm, .nativePython: return budget.pyodideMaxMB
        case .jsSandboxWorker: return 64
        case .ishArm64: return min(budget.ishMaxSessions * 32, 256)
        }
    }
}
