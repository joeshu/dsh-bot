import Foundation

/// Backend-neutral operations used by DSH tools and both terminal surfaces.
public protocol LinuxPTYRuntime: Sendable {
    func validateBundledResources() async throws
    func openPTY(
        owner: ARM64GuestPTYOwner,
        rows: UInt16,
        columns: UInt16,
        timeoutSeconds: UInt64
    ) async throws -> AsyncThrowingStream<ARM64GuestPTYEvent, Error>
    func sendInput(_ data: Data, owner: ARM64GuestPTYOwner) async throws
    func resize(owner: ARM64GuestPTYOwner, rows: UInt16, columns: UInt16) async throws
    func closePTY(owner: ARM64GuestPTYOwner) async
    func stop() async
}

/// Single selection point for process and terminal callers. iSH is the only
/// supported Linux backend; builds without its pinned libraries fail closed.
public enum LinuxPTYRuntimeRegistry {
#if DSBOT_ISH_RUNTIME_ENABLED
    public static let shared: any LinuxPTYRuntime = ISHLinuxPTYRuntime.shared
#else
    public static let shared: any LinuxPTYRuntime = UnavailableLinuxPTYRuntime()
#endif
}

private struct UnavailableLinuxPTYRuntime: LinuxPTYRuntime {
    private var unavailable: NSError {
        NSError(
            domain: "io.github.dsbot.linux-pty",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "This build does not include the pinned iSH ARM64 runtime."]
        )
    }

    func validateBundledResources() async throws { throw unavailable }

    func openPTY(
        owner: ARM64GuestPTYOwner,
        rows: UInt16,
        columns: UInt16,
        timeoutSeconds: UInt64
    ) async throws -> AsyncThrowingStream<ARM64GuestPTYEvent, Error> {
        throw unavailable
    }

    func sendInput(_ data: Data, owner: ARM64GuestPTYOwner) async throws { throw unavailable }
    func resize(owner: ARM64GuestPTYOwner, rows: UInt16, columns: UInt16) async throws { throw unavailable }
    func closePTY(owner: ARM64GuestPTYOwner) async {}
    func stop() async {}
}
