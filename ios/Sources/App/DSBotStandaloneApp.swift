import SwiftUI
import UIKit

@main
public struct DSBotStandaloneApp: App {
    @StateObject private var host = LocalAgentHost.shared
    @Environment(\.scenePhase) private var scenePhase

    public init() {}

    public var body: some Scene {
        WindowGroup {
            MainTabView(host: host)
                .tint(DSTheme.brand)
                .overlay {
                    if scenePhase != .active {
                        Color(uiColor: .systemBackground).ignoresSafeArea().accessibilityHidden(true)
                    }
                }
                .alert(item: Binding(
                    get: { host.pendingProvisionApproval },
                    set: { next in
                        if next == nil, let pending = host.pendingProvisionApproval {
                            host.resolveProvisionApproval(id: pending.id, approved: false)
                        }
                    }
                )) { req in
                    let digestNote = req.digest.map { "\nSHA-256: \($0.prefix(16))…" } ?? ""
                    let signerNote = req.signer.map { "\n签名键: \($0)" } ?? ""
                    return Alert(
                        title: Text("高风险 \(req.riskTier) 装配审批"),
                        message: Text("\(req.summary)\(digestNote)\(signerNote)"),
                        primaryButton: .destructive(Text("批准装配")) {
                            host.resolveProvisionApproval(id: req.id, approved: true)
                        },
                        secondaryButton: .cancel(Text("拒绝")) {
                            host.resolveProvisionApproval(id: req.id, approved: false)
                        }
                    )
                }
                .task {
                    MemoryGovernor.shared.startMonitoring()
                    if host.state == .idle {
                        await host.boot()
                    }
                }
                .onChange(of: scenePhase) { newPhase in
                    switch newPhase {
                    case .background:
                        performGuardedBackgroundSuspend()
                    case .active:
                        Task { await host.resumeFromBackground() }
                    default:
                        break
                    }
                }
        }
    }

    @MainActor
    private func performGuardedBackgroundSuspend() {
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "DSBotSQLiteWALFlush") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }
        Task { @MainActor in
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            await host.suspendForBackground()
        }
    }
}
