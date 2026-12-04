import CoreGraphics
import Darwin
import Foundation

public protocol CommandPolicy: AnyObject {
    var inService: Bool { get }
    func admitElement(ownerPID: pid_t?) throws(Refusal)
    func admitWindow(_ id: CGWindowID?) throws(Refusal)
    func showsWindow(_ id: CGWindowID?) -> Bool
    func listsWindow(ownerPID: pid_t) -> Bool
    func recheck() throws(Refusal)
}

public final class DirectPolicy: CommandPolicy {
    public init() {}

    public var inService: Bool { false }
    public func admitElement(ownerPID: pid_t?) throws(Refusal) {}
    public func admitWindow(_ id: CGWindowID?) throws(Refusal) {}
    public func showsWindow(_ id: CGWindowID?) -> Bool { true }
    public func listsWindow(ownerPID: pid_t) -> Bool { true }
    public func recheck() throws(Refusal) {}
}

public final class JobPolicy<F: Facts>: CommandPolicy {
    public let policy: ServicePolicy<F>
    public let authorization: Authorization
    public private(set) var checkedWindows: [WindowSnapshot] = []
    private var membership: [pid_t: Bool] = [:]

    public init(policy: ServicePolicy<F>, authorization: Authorization) {
        self.policy = policy
        self.authorization = authorization
    }

    public var inService: Bool { true }

    public func admitElement(ownerPID: pid_t?) throws(Refusal) {
        try policy.checkElement(ownerPID: ownerPID, for: authorization)
    }

    public func admitWindow(_ id: CGWindowID?) throws(Refusal) {
        guard let id else {
            throw Refusal(.outsideVirtualDisplay, "a window without a window id cannot be checked against the virtual display")
        }
        let snapshot = try policy.checkWindow(id, for: authorization)
        if let pid = authorization.command.pid, snapshot.owner.pid != pid {
            throw Refusal(.notOwned, "window \(id) is not a window of pid \(pid)")
        }
        if !checkedWindows.contains(snapshot) { checkedWindows.append(snapshot) }
    }

    public func showsWindow(_ id: CGWindowID?) -> Bool {
        do {
            try admitWindow(id)
            return true
        } catch {
            return false
        }
    }

    public func listsWindow(ownerPID: pid_t) -> Bool {
        if let known = membership[ownerPID] { return known }
        let member = policy.facts.isMember(ownerPID, of: authorization.request.scope)
        membership[ownerPID] = member
        return member
    }

    public func recheck() throws(Refusal) {
        try policy.recheck(authorization, windows: checkedWindows)
    }
}

public enum Payload: Equatable, Sendable {
    case data(Data)
    case file(TemporaryOutput)
}

public struct ServiceOutcome: @unchecked Sendable {
    public var answer: [String: Any]
    public var payload: Payload?

    public init(answer: [String: Any], payload: Payload? = nil) {
        self.answer = answer
        self.payload = payload
    }

    public static func refused(_ refusal: Refusal) -> ServiceOutcome {
        ServiceOutcome(answer: refusal.answer)
    }
}

extension Refusal {
    public var answer: [String: Any] {
        ["ok": false, "error": ["code": code.rawValue, "message": message]]
    }
}

public enum Redaction {
    public static let hiddenKeys: Set<String> = ["frontmostApp", "frontmostBefore", "frontmostDuring", "frontmostAfter"]

    public static func apply(_ object: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in object where !hiddenKeys.contains(key) {
            result[key] = apply(value)
        }
        return result
    }

    private static func apply(_ value: Any) -> Any {
        switch value {
        case let object as [String: Any]: apply(object)
        case let list as [Any]: list.map(apply)
        default: value
        }
    }
}
