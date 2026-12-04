import CoreGraphics
import Darwin
import Foundation

public enum RefusalCode: String, CaseIterable, Sendable {
    case badRequest = "bad_request"
    case peerNotSandboxed = "peer_not_sandboxed"
    case scopeRefused = "scope_refused"
    case notAllowedInService = "not_allowed_in_service"
    case displayNotRunning = "display_not_running"
    case notOwned = "not_owned"
    case outsideVirtualDisplay = "outside_virtual_display"
    case elementOutsideJob = "element_outside_job"
    case targetChanged = "target_changed"
    case serviceBusy = "service_busy"
}

public struct Refusal: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: RefusalCode
    public let message: String

    public init(_ code: RefusalCode, _ message: String) {
        self.code = code
        self.message = message
    }

    public static func badRequest(_ error: WireError) -> Refusal {
        Refusal(.badRequest, "the request is not valid: \(error)")
    }

    public var description: String { "\(code.rawValue): \(message)" }
}

public struct DirectoryFacts: Equatable, Sendable {
    public let realPath: String
    public let isDirectory: Bool
    public let ownerUID: uid_t
    public let mode: mode_t

    public init(realPath: String, isDirectory: Bool, ownerUID: uid_t, mode: mode_t) {
        self.realPath = realPath
        self.isDirectory = isDirectory
        self.ownerUID = ownerUID
        self.mode = mode
    }
}

public struct WindowFacts: Equatable, Sendable {
    public let ownerPID: pid_t
    public let windowServerBounds: CGRect

    public init(ownerPID: pid_t, windowServerBounds: CGRect) {
        self.ownerPID = ownerPID
        self.windowServerBounds = windowServerBounds
    }
}

public protocol Facts: Sendable {
    var userID: uid_t { get }
    func isSandboxed(_ pid: pid_t) -> Bool
    func isMember(_ pid: pid_t, of scope: String) -> Bool
    func directory(at path: String) -> DirectoryFacts?
    func virtualDisplayBounds() -> CGRect?
    func window(_ id: CGWindowID) -> WindowFacts?
    func processStart(_ pid: pid_t) -> Int?
}

public enum ServiceCommandName: String, CaseIterable, Sendable {
    case doctor
    case displayStatus = "display status"
    case windowList = "window list"
    case tree
    case click
    case type
    case key
    case shot
    case record
}

public struct GatedCommand: Equatable, Sendable {
    public let name: ServiceCommandName
    public let pid: pid_t?
    public let window: CGWindowID?
}

public struct ProcessSnapshot: Equatable, Sendable {
    public let pid: pid_t
    public let start: Int
}

public struct WindowSnapshot: Equatable, Sendable {
    public let window: CGWindowID
    public let owner: ProcessSnapshot
}

public struct Authorization: Equatable, Sendable {
    public let request: ServiceRequest
    public let peer: pid_t
    public let command: GatedCommand
    public let processes: [ProcessSnapshot]
    public let windows: [WindowSnapshot]
}

public enum Admission: Equatable, Sendable {
    case accept
    case close
    case refuse(Refusal)
}

private enum TargetRule: Sendable {
    case none
    case pidRequired
    case windowOrPid
}

private struct Grammar: Sendable {
    let name: ServiceCommandName
    let values: Set<String>
    let flags: Set<String>
    let refused: Set<String>
    let target: TargetRule
}

private let elementValues: Set<String> = ["--pid", "--path", "--match", "--window"]
private let captureRefused: Set<String> = ["--display", "--title", "-o", "--allow-main"]

private let grammars: [[String]: Grammar] = [
    ["doctor"]: Grammar(name: .doctor, values: [], flags: [], refused: [], target: .none),
    ["display", "status"]: Grammar(name: .displayStatus, values: [], flags: [], refused: [], target: .none),
    ["window", "list"]: Grammar(name: .windowList, values: ["--pid", "--app", "--bundle"], flags: ["--all-layers"],
                                refused: ["--display"], target: .none),
    ["tree"]: Grammar(name: .tree, values: ["--pid", "--window", "--depth", "--max-nodes"], flags: [], refused: [],
                      target: .pidRequired),
    ["click"]: Grammar(name: .click, values: elementValues.union(["--action"]), flags: [],
                       refused: ["--post", "--allow-activation-risk"], target: .pidRequired),
    ["type"]: Grammar(name: .type, values: elementValues.union(["--text", "--mode"]), flags: [], refused: [],
                      target: .pidRequired),
    ["key"]: Grammar(name: .key, values: elementValues.union(["--key", "--mods"]), flags: [], refused: [],
                     target: .pidRequired),
    ["shot"]: Grammar(name: .shot, values: ["--window", "--pid", "--scale"], flags: [], refused: captureRefused,
                      target: .windowOrPid),
    ["record"]: Grammar(name: .record, values: ["--window", "--pid", "--duration", "--fps"], flags: [],
                        refused: captureRefused, target: .windowOrPid),
]

public enum CommandGate {
    public static func check(_ argv: [String]) throws(Refusal) -> GatedCommand {
        let wordCount = argv.count >= 2 && grammars[Array(argv.prefix(2))] != nil ? 2 : 1
        guard let grammar = grammars[Array(argv.prefix(wordCount))] else {
            throw Refusal(.notAllowedInService, "`\(argv.prefix(2).joined(separator: " "))` does not run in service mode")
        }
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var index = wordCount
        while index < argv.count {
            let argument = argv[index]
            if grammar.refused.contains(argument) {
                throw Refusal(.notAllowedInService, "\(argument) is not allowed in service mode")
            }
            guard values[argument] == nil, !flags.contains(argument) else {
                throw Refusal(.notAllowedInService, "\(argument) is given twice")
            }
            if grammar.values.contains(argument) {
                guard index + 1 < argv.count else { throw Refusal(.notAllowedInService, "\(argument) needs a value") }
                values[argument] = argv[index + 1]
                index += 2
            } else if grammar.flags.contains(argument) {
                flags.insert(argument)
                index += 1
            } else {
                throw Refusal(.notAllowedInService, "unknown argument in service mode: \(argument)")
            }
        }
        let pid = try values["--pid"].map(parsePid)
        let window = try values["--window"].map(parseWindow)
        switch grammar.target {
        case .none:
            break
        case .pidRequired:
            guard pid != nil else { throw Refusal(.notAllowedInService, "`\(grammar.name.rawValue)` needs --pid P in service mode") }
        case .windowOrPid:
            guard (pid == nil) != (window == nil) else {
                throw Refusal(.notAllowedInService, "`\(grammar.name.rawValue)` needs exactly one of --window ID or --pid P in service mode")
            }
        }
        return GatedCommand(name: grammar.name, pid: pid, window: window)
    }

    private static func parsePid(_ raw: String) throws(Refusal) -> pid_t {
        guard let value = Int(raw), (1...Int(Int32.max)).contains(value) else {
            throw Refusal(.notAllowedInService, "--pid must be a process id")
        }
        return pid_t(value)
    }

    private static func parseWindow(_ raw: String) throws(Refusal) -> CGWindowID {
        guard let value = CGWindowID(raw), value > 0 else {
            throw Refusal(.notAllowedInService, "--window must be a CGWindowID")
        }
        return value
    }
}

public struct ServicePolicy<F: Facts>: Sendable {
    public static var maxChildren: Int { 8 }

    public let facts: F

    public init(facts: F) {
        self.facts = facts
    }

    public func admit(peerUID: uid_t, activeChildren: Int) -> Admission {
        guard peerUID == facts.userID else { return .close }
        guard activeChildren < Self.maxChildren else {
            return .refuse(Refusal(.serviceBusy, "the service already runs \(Self.maxChildren) requests; try again"))
        }
        return .accept
    }

    public func authorize(line: Data, peer: pid_t) throws(Refusal) -> Authorization {
        let request: ServiceRequest
        do {
            request = try ServiceRequest.parse(line)
        } catch {
            throw Refusal.badRequest(error)
        }
        return try authorize(request, peer: peer)
    }

    public func authorize(_ request: ServiceRequest, peer: pid_t) throws(Refusal) -> Authorization {
        guard facts.isSandboxed(peer) else {
            throw Refusal(.peerNotSandboxed, "the asking process is not in a sandbox; run vscreen directly")
        }
        try checkScope(request.scope, peer: peer)
        let command = try CommandGate.check(request.argv)
        guard let display = facts.virtualDisplayBounds() else {
            throw Refusal(.displayNotRunning, "the virtual display is not running")
        }
        var processes: [ProcessSnapshot] = []
        if let pid = command.pid {
            processes.append(try ownedProcess(pid, scope: request.scope))
        }
        var windows: [WindowSnapshot] = []
        if let id = command.window {
            windows.append(try ownedWindow(id, scope: request.scope, display: display))
        }
        return Authorization(request: request, peer: peer, command: command, processes: processes, windows: windows)
    }

    public func checkWindow(_ id: CGWindowID, for authorization: Authorization) throws(Refusal) -> WindowSnapshot {
        guard let display = facts.virtualDisplayBounds() else {
            throw Refusal(.displayNotRunning, "the virtual display is not running")
        }
        return try ownedWindow(id, scope: authorization.request.scope, display: display)
    }

    public func checkElement(ownerPID: pid_t?, for authorization: Authorization) throws(Refusal) {
        guard let checked = authorization.command.pid, let ownerPID, ownerPID == checked else {
            throw Refusal(.elementOutsideJob, "an element does not belong to the checked process")
        }
    }

    public func recheck(_ authorization: Authorization, windows extra: [WindowSnapshot] = []) throws(Refusal) {
        for process in authorization.processes {
            guard facts.processStart(process.pid) == process.start else {
                throw Refusal(.targetChanged, "pid \(process.pid) is not the process that was checked")
            }
        }
        let display = facts.virtualDisplayBounds()
        for snapshot in authorization.windows + extra {
            guard let window = facts.window(snapshot.window),
                  window.ownerPID == snapshot.owner.pid,
                  facts.processStart(snapshot.owner.pid) == snapshot.owner.start else {
                throw Refusal(.targetChanged, "window \(snapshot.window) is not the window that was checked")
            }
            guard let display, display.contains(window.windowServerBounds) else {
                throw Refusal(.targetChanged, "window \(snapshot.window) left the virtual display")
            }
        }
    }

    private func checkScope(_ scope: String, peer: pid_t) throws(Refusal) {
        func refuse(_ why: String) -> Refusal { Refusal(.scopeRefused, "scope \(scope): \(why)") }
        guard scope.hasPrefix("/"), !scope.utf8.contains(0) else { throw refuse("must be an absolute path") }
        guard !Self.isUnderDev(scope) else { throw refuse("must not be under /dev") }
        guard let directory = facts.directory(at: scope) else { throw refuse("does not exist") }
        guard directory.realPath == scope else { throw refuse("must equal its real path \(directory.realPath)") }
        guard directory.isDirectory else { throw refuse("is not a directory") }
        guard directory.ownerUID == facts.userID else { throw refuse("is not owned by this user") }
        guard directory.mode & S_IWOTH == 0 else { throw refuse("is writable by every user") }
        guard facts.isMember(peer, of: scope) else {
            throw refuse("the asking process may not write it, or may also write outside its job")
        }
    }

    private func ownedProcess(_ pid: pid_t, scope: String) throws(Refusal) -> ProcessSnapshot {
        guard let start = facts.processStart(pid), facts.isMember(pid, of: scope) else {
            throw Refusal(.notOwned, "pid \(pid) is not a process of the job that asks")
        }
        return ProcessSnapshot(pid: pid, start: start)
    }

    private func ownedWindow(_ id: CGWindowID, scope: String, display: CGRect) throws(Refusal) -> WindowSnapshot {
        let notOwned = Refusal(.notOwned, "window \(id) is not a window of the job that asks")
        guard let window = facts.window(id) else { throw notOwned }
        guard let start = facts.processStart(window.ownerPID), facts.isMember(window.ownerPID, of: scope) else {
            throw notOwned
        }
        guard display.contains(window.windowServerBounds) else {
            throw Refusal(.outsideVirtualDisplay, "window \(id) is not inside the virtual display")
        }
        return WindowSnapshot(window: id, owner: ProcessSnapshot(pid: window.ownerPID, start: start))
    }

    private static func isUnderDev(_ path: String) -> Bool {
        path == "/dev" || path.hasPrefix("/dev/")
    }
}
