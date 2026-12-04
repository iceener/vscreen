import CoreGraphics
import Darwin
import Foundation
import ServiceCore
import Testing

private let user: uid_t = 501
private let scope = "/private/tmp/runs/job-a/tmp"
private let otherScope = "/private/tmp/runs/job-b/tmp"
private let peer: pid_t = 100
private let app: pid_t = 200
private let otherJobApp: pid_t = 300
private let ownersApp: pid_t = 400
private let appWindow: CGWindowID = 20
private let otherJobWindow: CGWindowID = 30
private let ownersWindow: CGWindowID = 40
private let straddlingWindow: CGWindowID = 21
private let virtualDisplay = CGRect(x: 3008, y: 1692, width: 1920, height: 1200)

private struct FakeFacts: Facts {
    var userID: uid_t = user
    var sandboxed: Set<pid_t> = [peer, app, otherJobApp]
    var members: [String: Set<pid_t>] = [scope: [peer, app], otherScope: [otherJobApp]]
    var directories: [String: DirectoryFacts] = [
        scope: DirectoryFacts(realPath: scope, isDirectory: true, ownerUID: user, mode: 0o700),
        otherScope: DirectoryFacts(realPath: otherScope, isDirectory: true, ownerUID: user, mode: 0o700),
    ]
    var display: CGRect? = virtualDisplay
    var windows: [CGWindowID: WindowFacts] = [
        appWindow: WindowFacts(ownerPID: app, windowServerBounds: CGRect(x: 3048, y: 1732, width: 800, height: 600)),
        straddlingWindow: WindowFacts(ownerPID: app, windowServerBounds: CGRect(x: 2900, y: 1732, width: 800, height: 600)),
        otherJobWindow: WindowFacts(ownerPID: otherJobApp, windowServerBounds: CGRect(x: 3100, y: 1800, width: 400, height: 300)),
        ownersWindow: WindowFacts(ownerPID: ownersApp, windowServerBounds: CGRect(x: 3100, y: 1800, width: 400, height: 300)),
    ]
    var starts: [pid_t: Int] = [peer: 1, app: 2, otherJobApp: 3, ownersApp: 4]

    func isSandboxed(_ pid: pid_t) -> Bool { sandboxed.contains(pid) }
    func isMember(_ pid: pid_t, of scope: String) -> Bool { members[scope]?.contains(pid) ?? false }
    func directory(at path: String) -> DirectoryFacts? { directories[path] }
    func virtualDisplayBounds() -> CGRect? { display }
    func window(_ id: CGWindowID) -> WindowFacts? { windows[id] }
    func processStart(_ pid: pid_t) -> Int? { starts[pid] }
}

private func policy(_ change: (inout FakeFacts) -> Void = { _ in }) -> ServicePolicy<FakeFacts> {
    var facts = FakeFacts()
    change(&facts)
    return ServicePolicy(facts: facts)
}

private func refusal(_ body: () throws(Refusal) -> Void) -> Refusal? {
    do {
        try body()
        return nil
    } catch {
        return error
    }
}

private func ask(_ argv: [String], scope: String = scope, peer: pid_t = peer,
                 _ change: (inout FakeFacts) -> Void = { _ in }) -> Refusal? {
    refusal { () throws(Refusal) in
        _ = try policy(change).authorize(ServiceRequest(scope: scope, argv: argv), peer: peer)
    }
}

private func authorized(_ argv: [String]) throws -> Authorization {
    try policy().authorize(ServiceRequest(scope: scope, argv: argv), peer: peer)
}

struct RefusalCodeTests {
    @Test func codesAreTheTenOfTheDesign() {
        #expect(RefusalCode.allCases.map(\.rawValue) == [
            "bad_request", "peer_not_sandboxed", "scope_refused", "not_allowed_in_service", "display_not_running",
            "not_owned", "outside_virtual_display", "element_outside_job", "target_changed", "service_busy",
        ])
    }
}

struct AdmissionTests {
    @Test func ninthConcurrentRequestIsServiceBusy() {
        #expect(policy().admit(peerUID: user, activeChildren: ServicePolicy<FakeFacts>.maxChildren - 1) == .accept)
        guard case .refuse(let refused) = policy().admit(peerUID: user, activeChildren: ServicePolicy<FakeFacts>.maxChildren) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(refused.code == .serviceBusy)
    }

    @Test func peerOfAnotherUserIsClosedWithoutAnswer() {
        #expect(policy().admit(peerUID: 0, activeChildren: 0) == .close)
        #expect(policy().admit(peerUID: user + 1, activeChildren: ServicePolicy<FakeFacts>.maxChildren) == .close)
    }
}

struct RequestOrderTests {
    @Test func malformedLineIsBadRequest() {
        let refused = refusal { () throws(Refusal) in _ = try policy().authorize(line: Data("{\"v\":2}".utf8), peer: peer) }
        #expect(refused?.code == .badRequest)
        let garbage = refusal { () throws(Refusal) in _ = try policy().authorize(line: Data("tree --pid 1".utf8), peer: peer) }
        #expect(garbage?.code == .badRequest)
    }

    @Test func wellFormedLineIsAuthorized() throws {
        let line = try ServiceRequest(scope: scope, argv: ["tree", "--pid", "\(app)"]).line().dropLast()
        let authorization = try policy().authorize(line: Data(line), peer: peer)
        #expect(authorization.command.name == .tree)
        #expect(authorization.command.pid == app)
        #expect(authorization.command.window == nil)
    }

    @Test func peerOutsideASandboxIsRefused() {
        #expect(ask(["doctor"], peer: ownersApp)?.code == .peerNotSandboxed)
        #expect(ask(["doctor"]) { $0.sandboxed.remove(peer) }?.code == .peerNotSandboxed)
    }

    @Test func badRequestComesBeforeEverything() {
        let refused = refusal { () throws(Refusal) in
            _ = try policy { $0.sandboxed = []; $0.display = nil }.authorize(line: Data("[]".utf8), peer: peer)
        }
        #expect(refused?.code == .badRequest)
    }

    @Test func checksRunInTheOrderOfTheDesign() {
        #expect(ask(["display", "stop"], scope: "relative", peer: ownersApp)?.code == .peerNotSandboxed)
        #expect(ask(["display", "stop"], scope: "relative")?.code == .scopeRefused)
        #expect(ask(["display", "stop"]) { $0.display = nil }?.code == .notAllowedInService)
        #expect(ask(["tree", "--pid", "\(ownersApp)"]) { $0.display = nil }?.code == .displayNotRunning)
        #expect(ask(["shot", "--window", "\(otherJobWindow)"])?.code == .notOwned)
    }
}

struct ScopeTests {
    @Test(arguments: [
        ("relative/tmp", "must be an absolute path"),
        ("", "must be an absolute path"),
        ("/private/tmp/a\u{0}b", "must be an absolute path"),
        ("/dev", "must not be under /dev"),
        ("/dev/fd/3", "must not be under /dev"),
        ("/private/tmp/runs/missing", "does not exist"),
    ])
    func scopePathIsRefused(path: String, why: String) {
        let refused = ask(["doctor"], scope: path)
        #expect(refused?.code == .scopeRefused)
        #expect(refused?.message.hasSuffix(why) == true, "\(refused?.message ?? "")")
    }

    @Test func scopeThatIsNotItsRealPathIsRefused() {
        let link = "/tmp/runs/job-a/tmp"
        let refused = ask(["doctor"], scope: link) {
            $0.directories[link] = DirectoryFacts(realPath: scope, isDirectory: true, ownerUID: user, mode: 0o700)
            $0.members[link] = [peer]
        }
        #expect(refused?.code == .scopeRefused)
    }

    @Test func scopeThatResolvesUnderDevIsRefused() {
        let path = "/private/tmp/fd"
        let refused = ask(["doctor"], scope: path) {
            $0.directories[path] = DirectoryFacts(realPath: "/dev/fd", isDirectory: true, ownerUID: user, mode: 0o700)
        }
        #expect(refused?.code == .scopeRefused)
    }

    @Test func scopeThatIsAFileIsRefused() {
        let refused = ask(["doctor"]) {
            $0.directories[scope] = DirectoryFacts(realPath: scope, isDirectory: false, ownerUID: user, mode: 0o600)
        }
        #expect(refused?.message.hasSuffix("is not a directory") == true)
    }

    @Test func scopeOfAnotherUserIsRefused() {
        let refused = ask(["doctor"]) {
            $0.directories[scope] = DirectoryFacts(realPath: scope, isDirectory: true, ownerUID: 0, mode: 0o700)
        }
        #expect(refused?.message.hasSuffix("is not owned by this user") == true)
    }

    @Test func worldWritableScopeIsRefused() {
        let refused = ask(["doctor"]) {
            $0.directories[scope] = DirectoryFacts(realPath: scope, isDirectory: true, ownerUID: user, mode: 0o1777)
        }
        #expect(refused?.message.hasSuffix("is writable by every user") == true)
    }

    @Test func scopeOfAnotherJobIsRefused() {
        let refused = ask(["doctor"], scope: otherScope)
        #expect(refused?.code == .scopeRefused)
        #expect(refused?.message.hasSuffix("may also write outside its job") == true)
    }

    @Test func scopeThatPassesEveryRuleIsAccepted() {
        #expect(ask(["doctor"]) == nil)
    }
}

struct CommandGateTests {
    @Test(arguments: [
        ["doctor"],
        ["display", "status"],
        ["window", "list"],
        ["window", "list", "--pid", "200", "--app", "Fixture", "--bundle", "b", "--all-layers"],
        ["tree", "--pid", "200", "--window", "20", "--depth", "3", "--max-nodes", "10"],
        ["click", "--pid", "200", "--match", "id=fixture.button"],
        ["click", "--pid", "200", "--path", "w20/0", "--action", "AXConfirm"],
        ["click", "--pid", "200", "--match", "--post"],
        ["type", "--pid", "200", "--match", "id=fixture.text", "--text", "--allow-main", "--mode", "value"],
        ["key", "--pid", "200", "--key", "return", "--mods", "cmd"],
        ["shot", "--window", "20", "--scale", "1"],
        ["shot", "--pid", "200"],
        ["record", "--window", "20", "--duration", "3", "--fps", "10"],
    ])
    func allowedCommandPasses(argv: [String]) {
        #expect(refusal { () throws(Refusal) in _ = try CommandGate.check(argv) } == nil)
    }

    @Test(arguments: [
        ["display", "start"],
        ["display", "stop"],
        ["permissions", "request"],
        ["window", "move", "--window", "20", "--to", "virtual"],
        ["help"],
        ["__display-daemon"],
        ["display"],
        ["window"],
        ["--pid", "200"],
        ["click", "--pid", "200", "--match", "id=x", "--post", "--allow-activation-risk"],
        ["click", "--pid", "200", "--match", "id=x", "--post"],
        ["click", "--pid", "200", "--match", "id=x", "--allow-activation-risk"],
        ["shot", "--window", "20", "--allow-main"],
        ["shot", "--display", "virtual"],
        ["record", "--display", "main", "--duration", "1"],
        ["window", "list", "--display", "virtual"],
        ["shot", "--title", "Fixture"],
        ["shot", "--window", "20", "-o", "/Users/someone/.zshrc"],
        ["record", "--pid", "200", "-o", "movie.mov", "--duration", "1"],
        ["tree"],
        ["click", "--match", "id=x"],
        ["shot"],
        ["shot", "--window", "20", "--pid", "200"],
        ["tree", "--pid", "200", "--pid", "300"],
        ["window", "list", "--all-layers", "--all-layers"],
        ["tree", "--pid"],
        ["tree", "--pid", "0"],
        ["tree", "--pid", "-5"],
        ["tree", "--pid", "abc"],
        ["tree", "--pid", "2147483648"],
        ["tree", "--pid", "200", "--window", "0"],
        ["tree", "--pid", "200", "--window", "4294967296"],
        ["tree", "--pid", "200", "--verbose"],
        ["doctor", "--json"],
        ["display", "status", "now"],
    ])
    func refusedCommandIsNotAllowedInService(argv: [String]) {
        let refused = refusal { () throws(Refusal) in _ = try CommandGate.check(argv) }
        #expect(refused?.code == .notAllowedInService)
    }

    @Test func gateReadsValuesAsTheCommandParserDoes() throws {
        let click = try CommandGate.check(["click", "--match", "--pid", "--pid", "200"])
        #expect(click.name == .click && click.pid == 200 && click.window == nil)
        #expect(try CommandGate.check(["tree", "--pid", "+200"]).pid == 200)
        let shot = try CommandGate.check(["shot", "--window", "20"])
        #expect(shot.name == .shot && shot.pid == nil && shot.window == 20)
    }

    @Test func refusalNamesTheTwoWordCommand() {
        let refused = refusal { () throws(Refusal) in _ = try CommandGate.check(["display", "stop"]) }
        #expect(refused?.message.contains("display stop") == true)
    }

    @Test func refusedCommandIsRefusedByThePolicyToo() {
        #expect(ask(["window", "move", "--window", "\(appWindow)", "--to", "virtual"])?.code == .notAllowedInService)
    }
}

struct DisplayTests {
    @Test func everyAllowedCommandNeedsTheVirtualDisplay() {
        for argv in [["doctor"], ["display", "status"], ["window", "list"], ["tree", "--pid", "\(app)"]] {
            #expect(ask(argv) { $0.display = nil }?.code == .displayNotRunning, "\(argv)")
        }
    }

    @Test func runtimeWindowCheckNeedsTheVirtualDisplay() throws {
        let authorization = try authorized(["tree", "--pid", "\(app)"])
        let refused = refusal { () throws(Refusal) in
            _ = try policy { $0.display = nil }.checkWindow(appWindow, for: authorization)
        }
        #expect(refused?.code == .displayNotRunning)
    }
}

struct OwnershipTests {
    @Test func pidOfTheJobIsOwned() throws {
        let authorization = try authorized(["click", "--pid", "\(app)", "--match", "id=fixture.button"])
        #expect(authorization.processes.map(\.pid) == [app])
        #expect(authorization.processes.map(\.start) == [2])
    }

    @Test func pidOfAnotherJobOrOfTheOwnerIsNotOwned() {
        for pid in [otherJobApp, ownersApp] {
            let refused = ask(["click", "--pid", "\(pid)", "--match", "id=x"])
            #expect(refused == Refusal(.notOwned, "pid \(pid) is not a process of the job that asks"))
        }
    }

    @Test func missingPidGetsTheSameAnswerAsAForeignPid() {
        let missing = ask(["tree", "--pid", "999"])
        #expect(missing == Refusal(.notOwned, "pid 999 is not a process of the job that asks"))
        let goneMember = ask(["tree", "--pid", "\(app)"]) { $0.starts[app] = nil }
        #expect(goneMember == Refusal(.notOwned, "pid \(app) is not a process of the job that asks"))
    }

    @Test func windowListWithAForeignPidIsNotOwned() {
        #expect(ask(["window", "list", "--pid", "\(ownersApp)"])?.code == .notOwned)
    }

    @Test func windowOfTheJobIsOwned() throws {
        let authorization = try authorized(["shot", "--window", "\(appWindow)"])
        #expect(authorization.windows.map(\.window) == [appWindow])
        #expect(authorization.windows.map(\.owner.pid) == [app])
        #expect(authorization.windows.map(\.owner.start) == [2])
    }

    @Test func windowOfAnotherJobOrOfTheOwnerIsNotOwned() {
        for window in [otherJobWindow, ownersWindow] {
            #expect(ask(["shot", "--window", "\(window)"]) == Refusal(.notOwned, "window \(window) is not a window of the job that asks"))
        }
    }

    @Test func missingWindowGetsTheSameAnswerAsAForeignWindow() {
        #expect(ask(["shot", "--window", "77"]) == Refusal(.notOwned, "window 77 is not a window of the job that asks"))
    }

    @Test func windowAndPidMustBothBeOwned() {
        #expect(ask(["tree", "--pid", "\(app)", "--window", "\(ownersWindow)"])?.code == .notOwned)
        #expect(ask(["tree", "--pid", "\(ownersApp)", "--window", "\(appWindow)"])?.code == .notOwned)
    }

    @Test func runtimeWindowOfTheOwnerIsNotOwned() throws {
        let authorization = try authorized(["key", "--pid", "\(app)", "--key", "return"])
        let refused = refusal { () throws(Refusal) in _ = try policy().checkWindow(ownersWindow, for: authorization) }
        #expect(refused?.code == .notOwned)
    }
}

struct PlacementTests {
    @Test func windowThatStraddlesTheDisplayEdgeIsOutside() {
        #expect(ask(["shot", "--window", "\(straddlingWindow)"])?.code == .outsideVirtualDisplay)
        #expect(ask(["tree", "--pid", "\(app)", "--window", "\(straddlingWindow)"])?.code == .outsideVirtualDisplay)
    }

    @Test func windowOnTheMainDisplayIsOutside() {
        let refused = ask(["record", "--window", "\(appWindow)", "--duration", "1"]) {
            $0.windows[appWindow] = WindowFacts(ownerPID: app, windowServerBounds: CGRect(x: 100, y: 100, width: 400, height: 300))
        }
        #expect(refused?.code == .outsideVirtualDisplay)
    }

    @Test func runtimeWindowOutsideTheDisplayIsRefused() throws {
        let authorization = try authorized(["tree", "--pid", "\(app)"])
        let refused = refusal { () throws(Refusal) in _ = try policy().checkWindow(straddlingWindow, for: authorization) }
        #expect(refused?.code == .outsideVirtualDisplay)
        let snapshot = try policy().checkWindow(appWindow, for: authorization)
        #expect(snapshot.owner.pid == app)
    }
}

struct ElementGateTests {
    @Test func elementOfTheCheckedPidPasses() throws {
        let authorization = try authorized(["click", "--pid", "\(app)", "--match", "id=x"])
        #expect(refusal { () throws(Refusal) in try policy().checkElement(ownerPID: app, for: authorization) } == nil)
    }

    @Test func elementOfAnotherProcessIsOutsideTheJob() throws {
        let authorization = try authorized(["click", "--pid", "\(app)", "--match", "id=x"])
        for owner: pid_t? in [ownersApp, otherJobApp, peer, nil] {
            let refused = refusal { () throws(Refusal) in try policy().checkElement(ownerPID: owner, for: authorization) }
            #expect(refused?.code == .elementOutsideJob, "\(String(describing: owner))")
        }
    }

    @Test func elementWithoutACheckedPidIsOutsideTheJob() throws {
        let authorization = try authorized(["shot", "--window", "\(appWindow)"])
        let refused = refusal { () throws(Refusal) in try policy().checkElement(ownerPID: app, for: authorization) }
        #expect(refused?.code == .elementOutsideJob)
    }
}

struct RecheckTests {
    @Test func unchangedTargetPassesTheRecheck() throws {
        let authorization = try authorized(["tree", "--pid", "\(app)", "--window", "\(appWindow)"])
        #expect(refusal { () throws(Refusal) in try policy().recheck(authorization) } == nil)
    }

    @Test func reusedPidIsTargetChanged() throws {
        let authorization = try authorized(["click", "--pid", "\(app)", "--match", "id=x"])
        let refused = refusal { () throws(Refusal) in try policy { $0.starts[app] = 99 }.recheck(authorization) }
        #expect(refused?.code == .targetChanged)
        let gone = refusal { () throws(Refusal) in try policy { $0.starts[app] = nil }.recheck(authorization) }
        #expect(gone?.code == .targetChanged)
    }

    @Test func windowWithANewOwnerIsTargetChanged() throws {
        let authorization = try authorized(["shot", "--window", "\(appWindow)"])
        let refused = refusal { () throws(Refusal) in
            try policy {
                $0.windows[appWindow] = WindowFacts(ownerPID: ownersApp, windowServerBounds: CGRect(x: 3100, y: 1800, width: 10, height: 10))
            }.recheck(authorization)
        }
        #expect(refused?.code == .targetChanged)
        let closed = refusal { () throws(Refusal) in try policy { $0.windows[appWindow] = nil }.recheck(authorization) }
        #expect(closed?.code == .targetChanged)
    }

    @Test func windowThatLeftTheDisplayIsTargetChanged() throws {
        let authorization = try authorized(["shot", "--window", "\(appWindow)"])
        let moved = refusal { () throws(Refusal) in
            try policy {
                $0.windows[appWindow] = WindowFacts(ownerPID: app, windowServerBounds: CGRect(x: 100, y: 100, width: 10, height: 10))
            }.recheck(authorization)
        }
        #expect(moved?.code == .targetChanged)
        let displayGone = refusal { () throws(Refusal) in try policy { $0.display = nil }.recheck(authorization) }
        #expect(displayGone?.code == .targetChanged)
    }

    @Test func windowFoundAtRunTimeIsRecheckedToo() throws {
        let authorization = try authorized(["tree", "--pid", "\(app)"])
        let snapshot = try policy().checkWindow(appWindow, for: authorization)
        let refused = refusal { () throws(Refusal) in
            try policy { $0.windows[appWindow] = nil }.recheck(authorization, windows: [snapshot])
        }
        #expect(refused?.code == .targetChanged)
    }
}
