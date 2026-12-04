import CoreGraphics
import Darwin
import Foundation

public struct SystemFacts: Facts {
    public let canary: String
    private let display: @Sendable () -> CGRect?

    public init(canary: String, virtualDisplay: @escaping @Sendable () -> CGRect?) {
        self.canary = SystemFacts.realPath(canary) ?? canary
        self.display = virtualDisplay
    }

    public var userID: uid_t { getuid() }

    public func isSandboxed(_ peer: PeerToken) -> Bool { Sandbox.isSandboxed(peer) }

    public func isMember(_ peer: PeerToken, of scope: String) -> Bool {
        Sandbox.membership(of: peer, in: scope, canary: canary).isMember
    }

    public func isMember(_ pid: pid_t, of scope: String) -> Bool {
        Sandbox.membership(of: pid, in: scope, canary: canary).isMember
    }

    public func directory(at path: String) -> DirectoryFacts? {
        guard path.hasPrefix("/"), let real = SystemFacts.realPath(path) else { return nil }
        var status = stat()
        guard lstat(real, &status) == 0 else { return nil }
        return DirectoryFacts(realPath: real, isDirectory: status.st_mode & S_IFMT == S_IFDIR, ownerUID: status.st_uid,
                              mode: status.st_mode)
    }

    public func virtualDisplayBounds() -> CGRect? { display() }

    public func window(_ id: CGWindowID) -> WindowFacts? {
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let entry = list.first(where: { ($0[kCGWindowNumber as String] as? Int) == Int(id) }),
              let owner = entry[kCGWindowOwnerPID as String] as? Int, let pid = pid_t(exactly: owner),
              let raw = entry[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: raw) else { return nil }
        return WindowFacts(ownerPID: pid, windowServerBounds: bounds)
    }

    public func processStart(_ pid: pid_t) -> Int? { ProcessIdentity.live(pid)?.startMicroseconds }

    static func realPath(_ path: String) -> String? {
        guard !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
