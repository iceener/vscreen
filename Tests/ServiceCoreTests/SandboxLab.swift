import Darwin
import Foundation
import ServiceCore

struct LabError: Error, CustomStringConvertible {
    let description: String
}

struct TempFolder: ~Copyable {
    static let socketPrefix = "/private/tmp/vss-"

    let path: String

    init(prefix: String = NSTemporaryDirectory() + "vscreen-service-test-") throws {
        let template = prefix + "XXXXXX"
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

    init(_ executable: String, _ arguments: [String], stdin: Int32? = nil, stdout: Int32? = nil,
         environment: [String] = ["PATH=/usr/bin:/bin"]) throws {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        if let stdin {
            posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        if let stdout {
            posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        } else {
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        }
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var spawned: pid_t = 0
        let result = posix_spawn(&spawned, executable, &actions, &attributes, argv, envp)
        guard result == 0 else { throw LabError(description: "posix_spawn \(executable): \(result)") }
        pid = spawned
    }

    var hasExited: Bool {
        guard !reaped else { return true }
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
            reaped = true
            return true
        }
        return false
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

    static func sandboxedPeer(socket path: String, writable folder: String, in temp: borrowing TempFolder) throws -> (child: Child, input: Int32) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw LabError(description: "pipe: errno \(errno)") }
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        let profile = try temp.file("profile-\(UUID().uuidString).sb", profile(writable: folder))
        let child = try Child(sandboxExec, ["-f", profile, "/usr/bin/nc", "-U", path], stdin: fds[0])
        close(fds[0])
        return (child, fds[1])
    }

    static func waitUntil(_ what: String, seconds: Double = 5, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw LabError(description: "timed out: \(what)") }
            usleep(20_000)
        }
    }
}

enum Sockets {
    static func pair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw LabError(description: "socketpair: errno \(errno)") }
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return (fds[0], fds[1])
    }

    static func accept(_ listener: Int32, within seconds: Double = 5) throws -> Int32 {
        var poller = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, Int32(seconds * 1000)) == 1 else { throw LabError(description: "no connection within \(seconds) s") }
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { throw LabError(description: "accept: errno \(errno)") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    static func readToEnd(_ fd: Int32, within seconds: Double = 10) throws -> Data {
        let end = Date().addingTimeInterval(seconds)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let left = end.timeIntervalSinceNow
            guard left > 0 else { throw LabError(description: "no end of stream within \(seconds) s; got \(data.count) bytes") }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(left * 1000) + 1)
            if ready <= 0 { continue }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }

    static func answer(_ data: Data) throws -> (head: AnswerHead, payload: Data) {
        var reader = AnswerReader()
        var head: AnswerHead?
        var payload = Data()
        for part in try reader.feed(data) {
            switch part {
            case .head(let value): head = value
            case .payload(let bytes): payload.append(bytes)
            }
        }
        try reader.finish()
        guard let head else { throw LabError(description: "no answer") }
        return (head, payload)
    }

    static func object(_ head: AnswerHead) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: head.json) as? [String: Any] else {
            throw LabError(description: "answer is not an object")
        }
        return object
    }

    static func code(_ head: AnswerHead) throws -> String? {
        (try object(head)["error"] as? [String: Any])?["code"] as? String
    }
}

enum Built {
    static let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path

    static var vscreen: String { packageRoot + "/.build/debug/vscreen" }
}
