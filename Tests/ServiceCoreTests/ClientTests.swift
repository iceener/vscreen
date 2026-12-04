import Darwin
import Foundation
import ServiceCore
import Testing

private struct ClientRun {
    let status: Int32
    let object: [String: Any]

    var ok: Bool { object["ok"] as? Bool == true }
    var code: String? { (object["error"] as? [String: Any])?["code"] as? String }
    var details: [String: Any]? { (object["error"] as? [String: Any])?["details"] as? [String: Any] }
    var exitCode: Int32 { (status >> 8) & 0xff }
}

private final class RunningClient {
    let child: Child
    private let output: Int32

    init(_ arguments: [String], tmpdir: String, socket: String?, sandbox writable: String?, in temp: borrowing TempFolder) throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw LabError(description: "pipe: errno \(errno)") }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        var environment = ["PATH=/usr/bin:/bin", "TMPDIR=\(tmpdir)"]
        if let socket { environment.append("VSCREEN_SERVICE_SOCKET=\(socket)") }
        if let writable {
            let profile = try temp.file("profile-\(UUID().uuidString).sb", SandboxLab.profile(writable: writable))
            child = try Child(SandboxLab.sandboxExec, ["-f", profile, Built.vscreen] + arguments, stdout: fds[1], environment: environment)
        } else {
            child = try Child(Built.vscreen, arguments, stdout: fds[1], environment: environment)
        }
        close(fds[1])
        output = fds[0]
    }

    func finish() throws -> ClientRun {
        let data = try Sockets.readToEnd(output, within: 20)
        let status = child.waitForExit()
        guard data.last == UInt8(ascii: "\n"), data.filter({ $0 == UInt8(ascii: "\n") }).count == 1,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LabError(description: "the client printed not one JSON line: \(String(decoding: data, as: UTF8.self))")
        }
        return ClientRun(status: status, object: object)
    }

    deinit {
        child.stop()
        close(output)
    }
}

private func run(_ arguments: [String], tmpdir: String, socket: String?, sandbox writable: String?,
                 in temp: borrowing TempFolder) throws -> ClientRun {
    try RunningClient(arguments, tmpdir: tmpdir, socket: socket, sandbox: writable, in: temp).finish()
}

private var binaryAndSandbox: Bool {
    FileManager.default.isExecutableFile(atPath: Built.vscreen) && SandboxLab.available
}

@Suite(.enabled(if: binaryAndSandbox, "needs the vscreen binary of swift build and sandbox-exec"))
struct ClientAgainstListenTests {
    @Test func sandboxedClientIsServedAndReachesTheCommandGate() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let path = temp.path + "/s"
        let listen = try ListenProcess(socket: path)
        #expect(listen.ok)
        let viaSymlink = "/tmp" + job.dropFirst("/private/tmp".count)
        let result = try run(["display", "stop"], tmpdir: viaSymlink, socket: path, sandbox: job, in: temp)
        #expect(result.code == "not_allowed_in_service")
        #expect(result.exitCode == 1)
        let unknown = try run(["window", "move", "--window", "1"], tmpdir: job, socket: path, sandbox: job, in: temp)
        #expect(unknown.code == "not_allowed_in_service")
    }

    @Test func sandboxedClientWithTheFolderOfAnotherJobIsRefused() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let other = try temp.folder("other")
        let path = temp.path + "/s"
        let listen = try ListenProcess(socket: path)
        #expect(listen.ok)
        let result = try run(["doctor"], tmpdir: other, socket: path, sandbox: job, in: temp)
        #expect(result.code == "scope_refused")
    }

    @Test func clientOutsideASandboxIsForcedIntoClientModeAndRefused() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let path = temp.path + "/s"
        let listen = try ListenProcess(socket: path)
        #expect(listen.ok)
        let result = try run(["doctor"], tmpdir: temp.path, socket: path, sandbox: nil, in: temp)
        #expect(result.code == "peer_not_sandboxed")
        #expect(result.exitCode == 1)
    }

    @Test func failedConnectIsServiceUnreachableAndNeverDirectMode() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let missing = temp.path + "/missing"
        for writable: String? in [job, nil] {
            let result = try run(["doctor"], tmpdir: job, socket: missing, sandbox: writable, in: temp)
            #expect(result.code == "service_unreachable")
            #expect(result.details?["socket"] as? String == missing)
            #expect(result.details?["errno"] as? Int == Int(ENOENT))
            #expect(result.object["identity"] == nil)
        }
        let notListening = try temp.file("plain", "x")
        let refused = try run(["tree", "--pid", "1"], tmpdir: job, socket: notListening, sandbox: job, in: temp)
        #expect(refused.code == "service_unreachable")
        #expect(refused.details?["errno"] as? Int == Int(ENOTSOCK))
    }

    @Test func helpStaysLocal() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let result = try run(["help"], tmpdir: job, socket: temp.path + "/missing", sandbox: job, in: temp)
        #expect(result.ok)
        #expect(result.object["commands"] != nil)
    }
}

private struct FakeService: ~Copyable {
    let listener: Int32

    init(_ path: String) throws {
        listener = try UnixSocket.listen(path, mode: 0o600)
    }

    func accept() throws -> (connection: Int32, request: ServiceRequest) {
        let connection = try Sockets.accept(listener, within: 10)
        do {
            return (connection, try ServiceSession.readRequest(from: connection, deadline: 10))
        } catch {
            close(connection)
            throw error
        }
    }

    deinit { close(listener) }
}

@Suite(.enabled(if: binaryAndSandbox, "needs the vscreen binary of swift build and sandbox-exec"))
struct ClientPayloadTests {
    @Test func shotPayloadIsWrittenByTheClientToItsOwnPath() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let path = temp.path + "/f"
        let service = try FakeService(path)
        let client = try RunningClient(["shot", "-o", job + "/out.png", "--window", "5", "--scale", "1"], tmpdir: job,
                                       socket: path, sandbox: job, in: temp)
        let (connection, request) = try service.accept()
        #expect(request.argv == ["shot", "--window", "5", "--scale", "1"])
        #expect(request.scope == job)
        let png = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0) })
        DispatchQueue.global().async {
            ServiceSession.send(ServiceOutcome(answer: ["ok": true, "scale": 1, "pixels": ["width": 2, "height": 2]],
                                               payload: .data(png)), to: connection)
            close(connection)
        }
        let result = try client.finish()
        #expect(result.ok)
        #expect(result.exitCode == 0)
        #expect(result.object["path"] as? String == job + "/out.png")
        #expect(result.object["payload"] == nil)
        #expect(FileManager.default.contents(atPath: job + "/out.png") == png)
    }

    @Test func failedShotWritesNoFile() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let path = temp.path + "/f"
        let service = try FakeService(path)
        let client = try RunningClient(["shot", "--window", "5", "-o", job + "/out.png"], tmpdir: job, socket: path, sandbox: job,
                                       in: temp)
        let (connection, _) = try service.accept()
        #expect(ServiceSession.send(.refused(Refusal(.notOwned, "window 5 is not a window of the job that asks")), to: connection))
        close(connection)
        let result = try client.finish()
        #expect(result.code == "not_owned")
        #expect(!FileManager.default.fileExists(atPath: job + "/out.png"))
    }

    @Test func shotWithoutOutputFailsBeforeAnyConnection() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let missing = try run(["shot", "--window", "5"], tmpdir: job, socket: temp.path + "/none", sandbox: job, in: temp)
        #expect(missing.code == "bad_arguments")
        let noFolder = try run(["shot", "--window", "5", "-o", job + "/no/out.png"], tmpdir: job, socket: temp.path + "/none",
                               sandbox: job, in: temp)
        #expect(noFolder.code == "output_failed")
    }

    @Test func signalToARecordingClientClosesItsWriteSideAndTheMovieStillArrives() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let path = temp.path + "/f"
        let service = try FakeService(path)
        let client = try RunningClient(["record", "--window", "5", "--duration", "60", "-o", job + "/out.mov"], tmpdir: job,
                                       socket: path, sandbox: job, in: temp)
        let (connection, request) = try service.accept()
        #expect(request.argv == ["record", "--window", "5", "--duration", "60"])
        kill(client.child.pid, SIGINT)
        var byte: UInt8 = 0
        var poller = pollfd(fd: connection, events: Int16(POLLIN), revents: 0)
        #expect(poll(&poller, 1, 5000) == 1)
        #expect(read(connection, &byte, 1) == 0)
        let movie = Data(repeating: 7, count: 1_000_000)
        DispatchQueue.global().async {
            ServiceSession.send(ServiceOutcome(answer: ["ok": true, "stoppedBy": "client"], payload: .data(movie)), to: connection)
            close(connection)
        }
        let result = try client.finish()
        #expect(result.ok)
        #expect(result.object["stoppedBy"] as? String == "client")
        #expect(FileManager.default.contents(atPath: job + "/out.mov") == movie)
    }

    @Test func cutPayloadRemovesThePartialFile() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let path = temp.path + "/f"
        let service = try FakeService(path)
        let client = try RunningClient(["shot", "--window", "5", "-o", job + "/out.png"], tmpdir: job, socket: path, sandbox: job,
                                       in: temp)
        let (connection, _) = try service.accept()
        #expect(UnixSocket.writeAll(connection, try Answer.line(["ok": true], payloadBytes: 1000)))
        #expect(UnixSocket.writeAll(connection, Data(repeating: 1, count: 10)))
        close(connection)
        let result = try client.finish()
        #expect(result.code == "service_failed")
        #expect(!FileManager.default.fileExists(atPath: job + "/out.png"))
    }
}
