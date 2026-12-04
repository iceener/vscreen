import Darwin
import Foundation
import ServiceCore

struct LabError: Error, CustomStringConvertible {
    let description: String
}

struct TempFolder: ~Copyable {
    let path: String

    init() throws {
        let template = NSTemporaryDirectory() + "vscreen-service-test-XXXXXX"
        var bytes = Array(template.utf8CString)
        guard let made = mkdtemp(&bytes) else { throw LabError(description: "mkdtemp failed: errno \(errno)") }
        guard let resolved = realpath(made, nil) else { throw LabError(description: "realpath failed: errno \(errno)") }
        defer { free(resolved) }
        path = String(cString: resolved)
    }

    func folder(_ name: String) throws -> String {
        let child = path + "/" + name
        guard mkdir(child, 0o700) == 0 else { throw LabError(description: "mkdir \(child): errno \(errno)") }
        return child
    }

    func file(_ name: String, _ text: String) throws -> String {
        let child = path + "/" + name
        try text.write(toFile: child, atomically: true, encoding: .utf8)
        return child
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

final class Child {
    let pid: pid_t
    private var reaped = false

    init(_ executable: String, _ arguments: [String]) throws {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var spawned: pid_t = 0
        let result = posix_spawn(&spawned, executable, &actions, nil, argv, envp)
        guard result == 0 else { throw LabError(description: "posix_spawn \(executable): \(result)") }
        pid = spawned
    }

    @discardableResult
    func waitForExit() -> Int32 {
        guard !reaped else { return 0 }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        reaped = true
        return status
    }

    func stop() {
        guard !reaped else { return }
        kill(pid, SIGKILL)
        waitForExit()
    }

    deinit { stop() }
}

enum SandboxLab {
    static let sandboxExec = "/usr/bin/sandbox-exec"

    static var unavailableReason: String? {
        guard FileManager.default.isExecutableFile(atPath: sandboxExec) else { return "\(sandboxExec) is missing" }
        if Sandbox.rawSandboxed(getpid()) == .yes { return "the test process already runs in a sandbox" }
        guard let child = try? Child(sandboxExec, ["-p", "(version 1)(allow default)", "/usr/bin/true"]) else {
            return "sandbox-exec cannot be started"
        }
        let status = child.waitForExit()
        return status == 0 ? nil : "sandbox-exec cannot start a sandboxed child (wait status \(status))"
    }

    static var available: Bool {
        if let reason = unavailableReason {
            FileHandle.standardError.write(Data("sandbox tests skipped: \(reason)\n".utf8))
            return false
        }
        return true
    }

    static func profile(writable folder: String) -> String {
        """
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write* (subpath "\(folder)"))
        """
    }

    static func sandboxed(_ command: [String], writable folder: String, in temp: borrowing TempFolder) throws -> Child {
        let profile = try temp.file("profile-\(UUID().uuidString).sb", profile(writable: folder))
        return try Child(sandboxExec, ["-f", profile] + command)
    }

    static func sandboxedSleep(writable folder: String, in temp: borrowing TempFolder) throws -> Child {
        let child = try sandboxed(["/bin/sleep", "30"], writable: folder, in: temp)
        try waitUntil("pid \(child.pid) runs sleep in its sandbox") {
            processName(child.pid) == "sleep" && Sandbox.rawSandboxed(child.pid) == .yes
        }
        return child
    }

    static func plainSleep() throws -> Child {
        let child = try Child("/bin/sleep", ["30"])
        try waitUntil("pid \(child.pid) runs sleep") { processName(child.pid) == "sleep" }
        return child
    }

    static func processName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func childPids(of pid: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 64)
        let found = proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
        guard found > 0 else { return [] }
        return Array(buffer.prefix(min(Int(found), buffer.count))).filter { $0 > 0 }
    }

    static func isZombie(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return kill(pid, 0) == 0 }
        return info.pbi_status == UInt32(SZOMB)
    }

    static func waitUntil(_ what: String, seconds: Double = 5, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw LabError(description: "timed out: \(what)") }
            usleep(20_000)
        }
    }
}
