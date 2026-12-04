import CoreGraphics
import Darwin
import ServiceCore

enum Fixture {
    static let user: uid_t = 501
    static let scope = "/private/tmp/runs/job-a/tmp"
    static let otherScope = "/private/tmp/runs/job-b/tmp"
    static let peer: pid_t = 100
    static let app: pid_t = 200
    static let helper: pid_t = 250
    static let otherJobApp: pid_t = 300
    static let ownersApp: pid_t = 400
    static let appWindow: CGWindowID = 20
    static let straddlingWindow: CGWindowID = 21
    static let secondAppWindow: CGWindowID = 22
    static let helperWindow: CGWindowID = 25
    static let otherJobWindow: CGWindowID = 30
    static let ownersWindow: CGWindowID = 40
    static let virtualDisplay = CGRect(x: 3008, y: 1692, width: 1920, height: 1200)

    static func token(_ pid: pid_t, version: UInt32 = 0) -> PeerToken {
        PeerToken(values: [0, 0, 0, 0, 0, UInt32(bitPattern: pid), 0, version])!
    }
}

struct FakeFacts: Facts {
    var userID: uid_t = Fixture.user
    var sandboxed: Set<pid_t> = [Fixture.peer, Fixture.app, Fixture.helper, Fixture.otherJobApp]
    var members: [String: Set<pid_t>] = [
        Fixture.scope: [Fixture.peer, Fixture.app, Fixture.helper],
        Fixture.otherScope: [Fixture.otherJobApp],
    ]
    var directories: [String: DirectoryFacts] = [
        Fixture.scope: DirectoryFacts(realPath: Fixture.scope, isDirectory: true, ownerUID: Fixture.user, mode: 0o700),
        Fixture.otherScope: DirectoryFacts(realPath: Fixture.otherScope, isDirectory: true, ownerUID: Fixture.user, mode: 0o700),
    ]
    var display: CGRect? = Fixture.virtualDisplay
    var windows: [CGWindowID: WindowFacts] = [
        Fixture.appWindow: WindowFacts(ownerPID: Fixture.app, windowServerBounds: CGRect(x: 3048, y: 1732, width: 800, height: 600)),
        Fixture.straddlingWindow: WindowFacts(ownerPID: Fixture.app,
                                              windowServerBounds: CGRect(x: 2900, y: 1732, width: 800, height: 600)),
        Fixture.secondAppWindow: WindowFacts(ownerPID: Fixture.app,
                                             windowServerBounds: CGRect(x: 3200, y: 2000, width: 300, height: 200)),
        Fixture.helperWindow: WindowFacts(ownerPID: Fixture.helper,
                                          windowServerBounds: CGRect(x: 3100, y: 1800, width: 400, height: 300)),
        Fixture.otherJobWindow: WindowFacts(ownerPID: Fixture.otherJobApp,
                                            windowServerBounds: CGRect(x: 3100, y: 1800, width: 400, height: 300)),
        Fixture.ownersWindow: WindowFacts(ownerPID: Fixture.ownersApp,
                                          windowServerBounds: CGRect(x: 3100, y: 1800, width: 400, height: 300)),
    ]
    var starts: [pid_t: Int] = [Fixture.peer: 1, Fixture.app: 2, Fixture.helper: 5, Fixture.otherJobApp: 3, Fixture.ownersApp: 4]

    func isSandboxed(_ peer: PeerToken) -> Bool { sandboxed.contains(peer.pid) }
    func isMember(_ peer: PeerToken, of scope: String) -> Bool { isMember(peer.pid, of: scope) }
    func isMember(_ pid: pid_t, of scope: String) -> Bool { members[scope]?.contains(pid) ?? false }
    func directory(at path: String) -> DirectoryFacts? { directories[path] }
    func virtualDisplayBounds() -> CGRect? { display }
    func window(_ id: CGWindowID) -> WindowFacts? { windows[id] }
    func processStart(_ pid: pid_t) -> Int? { starts[pid] }
}
