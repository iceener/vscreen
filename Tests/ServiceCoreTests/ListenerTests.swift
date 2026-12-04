import Darwin
import Foundation
import ServiceCore
import Testing

private final class Spawned: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [pid_t] = []

    var pids: [pid_t] { lock.withLock { stored } }

    func add(_ pid: pid_t) { lock.withLock { stored.append(pid) } }

    func killAll() {
        for pid in pids { kill(pid, SIGKILL) }
    }
}

private func sleeper() throws -> pid_t {
    var pid: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
    defer { argv.forEach { free($0) } }
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    let result = posix_spawn(&pid, "/bin/sleep", nil, &attributes, argv, nil)
    guard result == 0 else { throw LabError(description: "posix_spawn sleep: \(result)") }
    return pid
}

private func admission(userID: uid_t) -> @Sendable (uid_t, Int) -> Admission {
    { uid, active in
        var facts = FakeFacts()
        facts.userID = userID
        return ServicePolicy(facts: facts).admit(peerUID: uid, activeChildren: active)
    }
}

struct ListenerInProcessTests {
    @Test func peerOfAnotherUserIsClosedWithoutAnswerAndStartsNoChild() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let spawned = Spawned()
        defer { spawned.killAll() }
        let listener = ServiceListener(path: temp.path + "/s", admit: admission(userID: getuid() &+ 1)) { _ in
            let pid = try sleeper()
            spawned.add(pid)
            return pid
        }
        try listener.start()
        defer { listener.stop() }
        let client = try UnixSocket.connect(listener.path)
        defer { close(client) }
        #expect(try Sockets.readToEnd(client).isEmpty)
        #expect(spawned.pids.isEmpty)
    }

    @Test func peerOfTheOwnerStartsOneChildWithTheConnection() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let spawned = Spawned()
        defer { spawned.killAll() }
        let listener = ServiceListener(path: temp.path + "/s", admit: admission(userID: getuid())) { connection in
            #expect(UnixSocket.writeAll(connection, Data("{\"ok\":true}\n".utf8)))
            let pid = try sleeper()
            spawned.add(pid)
            return pid
        }
        try listener.start()
        defer { listener.stop() }
        let client = try UnixSocket.connect(listener.path)
        defer { close(client) }
        let answer = try Sockets.answer(try Sockets.readToEnd(client))
        #expect(answer.head.ok)
        #expect(spawned.pids.count == 1)
        try SandboxLab.waitUntil("one active child") { listener.activeChildren == 1 }
    }

    @Test func ninthConcurrentConnectionGetsServiceBusy() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let spawned = Spawned()
        defer { spawned.killAll() }
        let listener = ServiceListener(path: temp.path + "/s", admit: admission(userID: getuid())) { _ in
            let pid = try sleeper()
            spawned.add(pid)
            return pid
        }
        try listener.start()
        defer { listener.stop() }
        var clients: [Int32] = []
        defer { clients.forEach { close($0) } }
        for _ in 0..<8 { clients.append(try UnixSocket.connect(listener.path)) }
        try SandboxLab.waitUntil("8 active children") { listener.activeChildren == 8 }
        let ninth = try UnixSocket.connect(listener.path)
        defer { close(ninth) }
        let busy = try Sockets.answer(try Sockets.readToEnd(ninth))
        #expect(try Sockets.code(busy.head) == "service_busy")
        #expect(spawned.pids.count == 8)
        kill(spawned.pids[0], SIGKILL)
        try SandboxLab.waitUntil("a finished child is reaped") { listener.activeChildren == 7 }
        clients.append(try UnixSocket.connect(listener.path))
        try SandboxLab.waitUntil("a new child starts") { spawned.pids.count == 9 && listener.activeChildren == 8 }
    }

    @Test func socketIsOnlyForTheOwnerAndIsRemovedOnStop() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let listener = ServiceListener(path: temp.path + "/s", admit: admission(userID: getuid())) { _ in try sleeper() }
        try listener.start()
        var status = stat()
        #expect(lstat(listener.path, &status) == 0)
        #expect(status.st_mode & S_IFMT == S_IFSOCK)
        #expect(status.st_mode & 0o777 == 0o600)
        #expect(ServiceListener.isListening(at: listener.path))
        listener.stop()
        #expect(lstat(listener.path, &status) != 0)
        #expect(!ServiceListener.isListening(at: listener.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path).sorted() == ["s.lock"])
    }

    @Test func fileThatIsNotASocketIsLeftAlone() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let path = try temp.file("s", "keep")
        let listener = ServiceListener(path: path, admit: admission(userID: getuid())) { _ in try sleeper() }
        #expect(throws: ListenerError.notASocket(path)) { try listener.start() }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "keep")
        let second = ServiceListener(path: path, admit: admission(userID: getuid())) { _ in try sleeper() }
        #expect(throws: ListenerError.notASocket(path)) { try second.start() }
    }

    @Test func secondListenerOnALiveSocketFails() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let first = ServiceListener(path: temp.path + "/s", admit: admission(userID: getuid())) { _ in try sleeper() }
        try first.start()
        defer { first.stop() }
        let second = ServiceListener(path: first.path, admit: admission(userID: getuid())) { _ in try sleeper() }
        #expect(throws: ListenerError.alreadyRunning(first.path)) { try second.start(lockWait: 0.2) }
        #expect(ServiceListener.isListening(at: first.path))
    }
}

final class ListenProcess {
    let child: Child
    let output: Int32
    let line: [String: Any]

    init(socket path: String) throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw LabError(description: "pipe: errno \(errno)") }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        child = try Child(Built.vscreen, ["__listen", "--socket", path], stdout: fds[1])
        close(fds[1])
        output = fds[0]
        let data = try ListenProcess.firstLine(fds[0])
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LabError(description: "__listen printed no JSON object")
        }
        line = object
    }

    var ok: Bool { line["ok"] as? Bool == true }

    var code: String? { (line["error"] as? [String: Any])?["code"] as? String }

    static func firstLine(_ fd: Int32, within seconds: Double = 10) throws -> Data {
        let end = Date().addingTimeInterval(seconds)
        var data = Data()
        var byte: UInt8 = 0
        while !data.contains(UInt8(ascii: "\n")) {
            let left = end.timeIntervalSinceNow
            guard left > 0 else { throw LabError(description: "__listen printed no line within \(seconds) s") }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, Int32(left * 1000) + 1) > 0 else { continue }
            guard read(fd, &byte, 1) == 1 else { break }
            data.append(byte)
        }
        return data
    }

    deinit {
        child.stop()
        close(output)
    }
}

private func askOverSocket(_ path: String, scope: String) throws -> String? {
    let client = try UnixSocket.connect(path)
    defer { close(client) }
    #expect(UnixSocket.writeAll(client, try ServiceRequest(scope: scope, argv: ["doctor"]).line()))
    return try Sockets.code(Sockets.answer(Sockets.readToEnd(client)).head)
}

@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: Built.vscreen), "needs the vscreen binary of swift build"))
struct ListenBinaryTests {
    @Test func listenServesEachConnectionWithAServeChild() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let path = temp.path + "/s"
        let listen = try ListenProcess(socket: path)
        #expect(listen.ok)
        #expect(listen.line["socket"] as? String == path)
        var status = stat()
        #expect(lstat(path, &status) == 0)
        #expect(status.st_mode & S_IFMT == S_IFSOCK)
        #expect(status.st_mode & 0o777 == 0o600)
        #expect(try askOverSocket(path, scope: temp.path) == "peer_not_sandboxed")
    }

    @Test func staleSocketOfADeadListenerIsReplaced() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let path = temp.path + "/s"
        let dead = try ListenProcess(socket: path)
        #expect(dead.ok)
        dead.child.stop()
        var status = stat()
        #expect(lstat(path, &status) == 0)
        #expect(throws: SocketError("connect", ECONNREFUSED)) { _ = try UnixSocket.connect(path) }
        let next = try ListenProcess(socket: path)
        #expect(next.ok)
        #expect(try askOverSocket(path, scope: temp.path) == "peer_not_sandboxed")
    }

    @Test func liveSocketIsNotReplaced() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let path = temp.path + "/s"
        let live = try ListenProcess(socket: path)
        #expect(live.ok)
        var before = stat()
        #expect(lstat(path, &before) == 0)
        let second = try ListenProcess(socket: path)
        #expect(!second.ok)
        #expect(second.code == "service_running")
        try SandboxLab.waitUntil("the second listener exits") { second.child.hasExited }
        var after = stat()
        #expect(lstat(path, &after) == 0)
        #expect(after.st_ino == before.st_ino)
        #expect(try askOverSocket(path, scope: temp.path) == "peer_not_sandboxed")
    }

    @Test func listenStopsOnSigtermAndRemovesItsSocket() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let path = temp.path + "/s"
        let listen = try ListenProcess(socket: path)
        #expect(listen.ok)
        kill(listen.child.pid, SIGTERM)
        try SandboxLab.waitUntil("__listen exits") { listen.child.hasExited }
        var status = stat()
        #expect(lstat(path, &status) != 0)
    }
}
