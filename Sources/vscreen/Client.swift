import Darwin
import Foundation
import ServiceCore

let serviceSocketVariable = "VSCREEN_SERVICE_SOCKET"

private let internalCommands: Set<String> = [daemonCommand, serveCommand, listenCommand]

func clientSocket(for arguments: [String]) -> String? {
    guard !["help", "--help", "-h"].contains(arguments.first ?? "help") else { return nil }
    let named = ProcessInfo.processInfo.environment[serviceSocketVariable].flatMap { $0.isEmpty ? nil : $0 }
    if Sandbox.rawSandboxed(getpid()) != .no { return named ?? defaultServiceSocket() }
    guard let named, !internalCommands.contains(arguments.first ?? "") else { return nil }
    return named
}

func defaultServiceSocket() -> String {
    guard let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir else { return Paths.serviceSocket.path }
    return String(cString: home) + "/Library/Application Support/vscreen/service.sock"
}

private struct ClientRequest {
    let argv: [String]
    let output: String?
}

private func clientRequest(_ arguments: [String]) throws -> ClientRequest {
    guard let syntax = Syntax.find(arguments), syntax == Syntax.shot || syntax == Syntax.record else {
        return ClientRequest(argv: arguments, output: nil)
    }
    let split = syntax.extract("-o", from: Array(arguments.dropFirst(syntax.words.count)))
    guard let path = split.value, !path.isEmpty else { throw CLIError("bad_arguments", "-o FILE is required") }
    let url = URL(fileURLWithPath: path).standardizedFileURL
    var isDirectory: ObjCBool = false
    let parent = url.deletingLastPathComponent().path
    guard FileManager.default.fileExists(atPath: parent, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw CLIError("output_failed", "directory \(parent) does not exist")
    }
    return ClientRequest(argv: syntax.words + split.rest, output: url.path)
}

private func clientScope() throws -> String {
    guard let raw = ProcessInfo.processInfo.environment["TMPDIR"], !raw.isEmpty else {
        throw CLIError(RefusalCode.scopeRefused.rawValue, "TMPDIR is not set; service mode sends its real path as the scope")
    }
    guard let resolved = realpath(raw, nil) else {
        throw CLIError(RefusalCode.scopeRefused.rawValue, "TMPDIR \(raw) cannot be resolved: \(String(cString: strerror(errno)))")
    }
    defer { free(resolved) }
    return String(cString: resolved)
}

func runClient(_ arguments: [String], socket path: String) -> Never {
    signal(SIGPIPE, SIG_IGN)
    let request: ClientRequest
    let line: Data
    do {
        request = try clientRequest(arguments)
        do {
            line = try ServiceRequest(scope: try clientScope(), argv: request.argv).line()
        } catch let error as WireError {
            throw CLIError(RefusalCode.badRequest.rawValue, "the request cannot be sent: \(error)")
        }
    } catch let error as CLIError {
        emitFailure(error)
    } catch {
        emitFailure(CLIError("internal", "\(error)"))
    }
    let connection: Int32
    do {
        connection = try UnixSocket.connect(path)
    } catch {
        emitFailure(CLIError("service_unreachable", "cannot reach the vscreen service at \(path): \(error)",
                             details: ["socket": path, "errno": Int(error.code)]))
    }
    let stops = Syntax.find(arguments) == Syntax.record ? closeWriteSideOnSignal(connection) : []
    guard UnixSocket.writeAll(connection, line) else {
        emitFailure(CLIError("service_unreachable", "the vscreen service at \(path) closed the connection: \(String(cString: strerror(errno)))",
                             details: ["socket": path, "errno": Int(errno)]))
    }
    withExtendedLifetime(stops) {
        receive(from: connection, socket: path, output: request.output)
    }
}

private func closeWriteSideOnSignal(_ connection: Int32) -> [DispatchSourceSignal] {
    [SIGINT, SIGTERM, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { shutdown(connection, SHUT_WR) }
        source.resume()
        return source
    }
}

private func receive(from connection: Int32, socket path: String, output: String?) -> Never {
    var reader = AnswerReader()
    var head: AnswerHead?
    var file: Int32 = -1
    var buffer = [UInt8](repeating: 0, count: 256 * 1024)
    func fail(_ code: String, _ message: String) -> Never {
        if file >= 0, let output {
            close(file)
            unlink(output)
        }
        emitFailure(CLIError(code, message, details: ["socket": path]))
    }
    while true {
        let count = read(connection, &buffer, buffer.count)
        if count < 0 {
            if errno == EINTR { continue }
            fail("service_failed", "reading the answer failed: \(String(cString: strerror(errno)))")
        }
        do {
            if count == 0 {
                try reader.finish()
                break
            }
            for part in try reader.feed(Data(buffer[0..<count])) {
                switch part {
                case .head(let value):
                    head = value
                    if value.payloadBytes != nil {
                        guard let output else { fail("service_failed", "the service sent a payload for a command without -o") }
                        file = open(output, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
                        guard file >= 0 else { fail("output_failed", "cannot write \(output): \(String(cString: strerror(errno)))") }
                    }
                case .payload(let bytes):
                    guard UnixSocket.writeAll(file, bytes) else {
                        fail("output_failed", "cannot write \(output ?? ""): \(String(cString: strerror(errno)))")
                    }
                }
            }
        } catch {
            fail("service_failed", "the answer of the service is not valid: \(error)")
        }
    }
    if file >= 0 { close(file) }
    guard let head, var object = (try? JSONSerialization.jsonObject(with: head.json)) as? JSONObject else {
        fail("service_failed", "the service sent no answer")
    }
    object["payload"] = nil
    if head.payloadBytes != nil, let output { object["path"] = output }
    FileHandle.standardOutput.write(jsonData(object) + Data("\n".utf8))
    exit(head.ok ? 0 : 1)
}
