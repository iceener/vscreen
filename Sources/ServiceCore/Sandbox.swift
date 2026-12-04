import CPrivate
import Darwin

public struct ProcessIdentity: Equatable, Sendable {
    public let pid: pid_t
    public let name: String
    public let startMicroseconds: Int

    public static func live(_ pid: pid_t) -> ProcessIdentity? {
        read(pid, zombie: false)
    }

    public static func any(_ pid: pid_t) -> ProcessIdentity? {
        read(pid, zombie: true)
    }

    private static func read(_ pid: pid_t, zombie: Bool) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid),
              zombie || info.pbi_status != UInt32(SZOMB) else { return nil }
        let name = withUnsafeBytes(of: info.pbi_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let start = Int(info.pbi_start_tvsec) * 1_000_000 + Int(info.pbi_start_tvusec)
        return ProcessIdentity(pid: pid, name: name, startMicroseconds: start)
    }
}

public enum SandboxAnswer: Equatable, Sendable {
    case yes
    case no
    case unknown(Int32)
}

public enum Membership: Equatable, Sendable {
    case member
    case notMember(NotMemberReason)

    public var isMember: Bool { self == .member }
}

public enum NotMemberReason: Equatable, Sendable {
    case invalidPid
    case folderNotCanonical
    case canaryNotCanonical
    case folderIsCanary
    case processGone
    case processChanged
    case notSandboxed
    case mayNotWriteFolder
    case mayWriteCanary
}

public enum Sandbox {
    public static let writeOperation = "file-write-data"

    public static func rawSandboxed(_ pid: pid_t) -> SandboxAnswer {
        switch vscreen_sandbox_check_any(pid) {
        case 1: .yes
        case 0: .no
        case let other: .unknown(other)
        }
    }

    public static func rawMayWrite(_ pid: pid_t, _ path: String) -> SandboxAnswer {
        guard !path.utf8.contains(0) else { return .unknown(-1) }
        let result = path.withCString { vscreen_sandbox_check_path(pid, writeOperation, $0) }
        switch result {
        case 0: return .yes
        case 1: return .no
        default: return .unknown(result)
        }
    }

    public static func isSandboxed(_ pid: pid_t) -> Bool {
        guard let before = ProcessIdentity.live(pid) else { return false }
        guard rawSandboxed(pid) == .yes else { return false }
        return ProcessIdentity.live(pid) == before
    }

    public static func isCanonicalDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
        guard let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        guard String(cString: resolved) == path else { return false }
        var status = stat()
        guard lstat(path, &status) == 0 else { return false }
        return status.st_mode & S_IFMT == S_IFDIR
    }

    public static func membership(of pid: pid_t, in folder: String, canary: String) -> Membership {
        guard pid > 0 else { return .notMember(.invalidPid) }
        guard isCanonicalDirectory(folder) else { return .notMember(.folderNotCanonical) }
        guard isCanonicalDirectory(canary) else { return .notMember(.canaryNotCanonical) }
        guard folder != canary else { return .notMember(.folderIsCanary) }
        guard let before = ProcessIdentity.live(pid) else { return .notMember(.processGone) }
        guard rawSandboxed(pid) == .yes else { return .notMember(.notSandboxed) }
        guard rawMayWrite(pid, folder) == .yes else { return .notMember(.mayNotWriteFolder) }
        guard rawMayWrite(pid, canary) == .no else { return .notMember(.mayWriteCanary) }
        guard let after = ProcessIdentity.live(pid) else { return .notMember(.processGone) }
        guard after == before else { return .notMember(.processChanged) }
        return .member
    }
}
