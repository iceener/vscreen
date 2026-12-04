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
