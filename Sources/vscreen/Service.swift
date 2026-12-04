import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ServiceCore

struct Policy {
    let core: any CommandPolicy
    let peerSocket: Int32?

    static var direct: Policy { Policy(core: DirectPolicy(), peerSocket: nil) }

    var inService: Bool { core.inService }

    func refuseInService(_ command: String) throws {
        guard !inService else {
            throw CLIError(RefusalCode.notAllowedInService.rawValue, "`\(command)` does not run in service mode")
        }
    }

    func element(_ element: AXUIElement) throws {
        guard inService else { return }
        var pid: pid_t = 0
        let owner: pid_t? = AXUIElementGetPid(element, &pid) == .success ? pid : nil
        try refusing { () throws(Refusal) in try core.admitElement(ownerPID: owner) }
    }

    func elements(_ list: [AXUIElement]) throws -> [AXUIElement] {
        for item in list { try element(item) }
        return list
    }

    func window(_ id: CGWindowID?) throws {
        try refusing { () throws(Refusal) in try core.admitWindow(id) }
    }

    func shows(_ id: CGWindowID?) -> Bool { core.showsWindow(id) }

    func lists(_ pid: pid_t) -> Bool { core.listsWindow(ownerPID: pid) }

    func recheck() throws {
        try refusing { () throws(Refusal) in try core.recheck() }
    }

    private func refusing(_ body: () throws(Refusal) -> Void) throws {
        do {
            try body()
        } catch {
            throw CLIError(error.code.rawValue, error.message)
        }
    }
}

func serviceOutcome<F: Facts>(_ authorization: Authorization, policy: ServicePolicy<F>, peerSocket: Int32) -> ServiceOutcome {
    let job = JobPolicy(policy: policy, authorization: authorization)
    var outcome: ServiceOutcome
    do {
        let result = try route(authorization.request.argv, policy: Policy(core: job, peerSocket: peerSocket))
        var answer = result.json
        answer["ok"] = true
        outcome = ServiceOutcome(answer: answer, payload: result.payload)
    } catch let error as CLIError {
        outcome = ServiceOutcome(answer: failureObject(error))
    } catch {
        outcome = ServiceOutcome(answer: failureObject(CLIError("internal", "\(error)")))
    }
    do {
        try job.recheck()
    } catch {
        discard(outcome.payload)
        return .refused(error)
    }
    outcome.answer = Redaction.apply(outcome.answer)
    return outcome
}

func discard(_ payload: Payload?) {
    guard case .file(let path) = payload else { return }
    try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
}

let serveCommand = "__serve"

func serviceDisplayBounds() -> CGRect? {
    let status = displayStatus()
    guard status["running"] as? Bool == true, let id = status["displayID"] as? Int else { return nil }
    return CGDisplayBounds(CGDirectDisplayID(id))
}

func serviceFacts() -> SystemFacts {
    SystemFacts(canary: Paths.support.path, virtualDisplay: { serviceDisplayBounds() })
}

func runServe() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let socket = fcntl(0, F_DUPFD_CLOEXEC, 3)
    let null = open("/dev/null", O_RDWR)
    if null >= 0 {
        dup2(null, 0)
        dup2(null, 1)
        if null > 2 { close(null) }
    }
    guard socket >= 0 else { exit(1) }
    let policy = ServicePolicy(facts: serviceFacts())
    let outcome = ServiceSession.serve(socket: socket, policy: policy) { authorization in
        serviceOutcome(authorization, policy: policy, peerSocket: socket)
    }
    discard(outcome.payload)
    close(socket)
    exit(0)
}

let listenCommand = "__listen"

func serviceStatus() -> JSONObject {
    let path = Paths.serviceSocket.path
    return ["socket": path, "listening": ServiceListener.isListening(at: path)]
}

func makeServiceListener(path: String) -> ServiceListener {
    let owner = getuid()
    return ServiceListener(path: path, admit: { uid, active in
        ServicePolicy(facts: AdmissionFacts(userID: owner)).admit(peerUID: uid, activeChildren: active)
    }, spawn: { connection in
        try spawnSelf([serveCommand], io: .connection(connection))
    })
}

struct AdmissionFacts: Facts {
    let userID: uid_t

    func isSandboxed(_ peer: PeerToken) -> Bool { false }
    func isMember(_ peer: PeerToken, of scope: String) -> Bool { false }
    func isMember(_ pid: pid_t, of scope: String) -> Bool { false }
    func directory(at path: String) -> DirectoryFacts? { nil }
    func virtualDisplayBounds() -> CGRect? { nil }
    func window(_ id: CGWindowID) -> WindowFacts? { nil }
    func processStart(_ pid: pid_t) -> Int? { nil }
}

func runListen(_ arguments: [String]) -> Never {
    let path: String
    do {
        let options = try Options(arguments, syntax: CommandSyntax([listenCommand], values: ["--socket"]))
        guard let socket = options.string("--socket"), socket.hasPrefix("/") else {
            throw CLIError("bad_arguments", "__listen needs --socket ABSOLUTE_PATH")
        }
        path = socket
    } catch let error as CLIError {
        emitFailure(error)
    } catch {
        emitFailure(CLIError("internal", "\(error)"))
    }
    signal(SIGPIPE, SIG_IGN)
    try? FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
    let listener = makeServiceListener(path: path)
    do {
        try listener.start()
    } catch {
        emitFailure(CLIError(error.code, "\(error)"))
    }
    let stops = [SIGTERM, SIGINT, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler {
            listener.stop()
            exit(0)
        }
        source.resume()
        return source
    }
    FileHandle.standardOutput.write(jsonData(["ok": true, "socket": path, "pid": Int(getpid())]) + Data("\n".utf8))
    withExtendedLifetime(stops) { dispatchMain() }
}
