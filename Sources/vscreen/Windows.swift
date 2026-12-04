import AppKit
import ApplicationServices
import CPrivate
import CoreGraphics
import Foundation
import ServiceCore

// MARK: - Window list

/// One CGWindowList entry with the fields agents filter and address by.
struct WindowInfo {
    let id: CGWindowID
    let pid: pid_t
    let app: String
    let bundleId: String
    let title: String
    let frame: CGRect
    let layer: Int
    let onScreen: Bool
    /// Front-to-back index among on-screen windows; nil when off screen.
    let order: Int?
    let displayID: CGDirectDisplayID?
}

/// The online display that holds most of `rect`, or nil when it is on no display.
func displayHolding(_ rect: CGRect) -> CGDirectDisplayID? {
    var best: (id: CGDirectDisplayID, area: CGFloat)?
    for id in onlineDisplays() {
        let overlap = CGDisplayBounds(id).intersection(rect)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
        let area = overlap.width * overlap.height
        if best == nil || area > best!.area { best = (id, area) }
    }
    return best?.id
}

/// The virtual display id from the daemon state, when that display is online.
func virtualDisplayID() -> CGDirectDisplayID? {
    guard let id = readState()?["displayID"] as? Int else { return nil }
    let displayID = CGDirectDisplayID(id)
    return onlineDisplays().contains(displayID) ? displayID : nil
}

/// Resolves `virtual`, `main`, or a numeric CGDirectDisplayID to an online display.
func resolveDisplay(_ name: String) throws -> CGDirectDisplayID {
    switch name {
    case "virtual":
        guard let id = virtualDisplayID() else {
            throw CLIError("display_not_running", "the virtual display is not online; run `vscreen display start`")
        }
        return id
    case "main":
        return CGMainDisplayID()
    default:
        guard let raw = UInt32(name), onlineDisplays().contains(raw) else {
            throw CLIError("display_not_found", "--display/--to must be virtual, main, or an online display id")
        }
        return raw
    }
}

/// All windows known to the window server, front to back.
func windowInfos() -> [WindowInfo] {
    let all = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    let onScreen = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    var order: [CGWindowID: Int] = [:]
    for (index, entry) in onScreen.enumerated() {
        if let id = entry[kCGWindowNumber as String] as? Int { order[CGWindowID(id)] = index }
    }
    var bundles: [pid_t: String] = [:]
    return all.compactMap { entry in
        guard let rawID = entry[kCGWindowNumber as String] as? Int,
              let rawPid = entry[kCGWindowOwnerPID as String] as? Int else { return nil }
        let id = CGWindowID(rawID)
        let pid = pid_t(rawPid)
        var frame = CGRect.null
        if let bounds = entry[kCGWindowBounds as String] as? NSDictionary {
            frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) ?? .null
        }
        if bundles[pid] == nil {
            bundles[pid] = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        }
        return WindowInfo(
            id: id, pid: pid,
            app: entry[kCGWindowOwnerName as String] as? String ?? "",
            bundleId: bundles[pid] ?? "",
            title: entry[kCGWindowName as String] as? String ?? "",
            frame: frame,
            layer: entry[kCGWindowLayer as String] as? Int ?? 0,
            onScreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false,
            order: order[id],
            displayID: frame.isNull ? nil : displayHolding(frame))
    }
}

func windowJSON(_ window: WindowInfo, virtualID: CGDirectDisplayID?) -> JSONObject {
    var object: JSONObject = [
        "id": Int(window.id), "pid": Int(window.pid), "app": window.app, "bundleId": window.bundleId,
        "title": window.title, "layer": window.layer, "onScreen": window.onScreen,
        "frame": window.frame.isNull ? NSNull() : rectJSON(window.frame),
        "display": window.displayID.map { Int($0) } ?? NSNull(),
        "onVirtualDisplay": window.displayID != nil && window.displayID == virtualID,
    ]
    if let order = window.order { object["order"] = order }
    return object
}

func windowList(_ arguments: [String], policy: Policy) throws -> JSONObject {
    let options = try Options(arguments, syntax: Syntax.windowList)
    let pid = try options.optionalInt("--pid", range: 1...Int(Int32.max))
    let display = try options.string("--display").map(resolveDisplay)
    let app = options.string("--app")?.lowercased()
    let bundle = options.string("--bundle")
    let virtualID = virtualDisplayID()
    let windows = windowInfos().filter { window in
        (options.has("--all-layers") || window.layer == 0)
            && (pid == nil || window.pid == pid_t(pid!))
            && (app == nil || window.app.lowercased() == app)
            && (bundle == nil || window.bundleId == bundle)
            && (display == nil || window.displayID == display)
            && policy.lists(window.pid)
    }
    return [
        "windows": windows.map { windowJSON($0, virtualID: virtualID) },
        "virtualDisplay": virtualID.map { Int($0) } ?? NSNull(),
        "mainDisplay": Int(CGMainDisplayID()),
    ]
}

// MARK: - AX window lookup

/// Fails with `permission_missing` before any AX call when vscreen lacks Accessibility.
func requireAccessibility() throws {
    guard AXIsProcessTrusted() else {
        throw CLIError("permission_missing", "vscreen lacks Accessibility; run `vscreen permissions request` and allow vscreen")
    }
}

func axApplication(_ pid: pid_t) -> AXUIElement {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 3)
    return app
}

func axWindowID(_ element: AXUIElement) -> CGWindowID? {
    var id: CGWindowID = 0
    return _AXUIElementGetWindow(element, &id) == .success && id != 0 ? id : nil
}

func axWindows(_ app: AXUIElement, policy: Policy) throws -> [AXUIElement] {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success else { return [] }
    return try policy.elements((value as? [AXUIElement]) ?? [])
}

func axPoint(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
          CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
}

func axSize(_ element: AXUIElement, _ attribute: String) -> CGSize? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
          CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
}

func axFrame(_ element: AXUIElement) -> CGRect? {
    guard let origin = axPoint(element, kAXPositionAttribute), let size = axSize(element, kAXSizeAttribute) else { return nil }
    return CGRect(origin: origin, size: size)
}

/// How the AX window for a CGWindowID was found.
enum WindowMatch: String {
    case windowID
    case frame
}

/// The AX window element for `window`: by `_AXUIElementGetWindow`, else by identical frame among
/// the AX windows whose id is unknown. A window with a known, different id is never a candidate:
/// another window of the same app with the same frame must not move instead.
func axWindow(for window: WindowInfo, policy: Policy) throws -> (element: AXUIElement, match: WindowMatch)? {
    let candidates = try axWindows(axApplication(window.pid), policy: policy).map { (element: $0, id: axWindowID($0)) }
    if let candidate = candidates.first(where: { $0.id == window.id }) { return (candidate.element, .windowID) }
    let byFrame = candidates.filter { $0.id == nil && axFrame($0.element) == window.frame }
    return byFrame.count == 1 ? (byFrame[0].element, .frame) : nil
}

func findWindow(_ id: Int) throws -> WindowInfo {
    guard let window = windowInfos().first(where: { Int($0.id) == id }) else {
        throw CLIError("window_not_found", "no window with id \(id); see `vscreen window list`")
    }
    return window
}

// MARK: - Window move

/// Top-left origin of a window placed at `offset` inside `display`; with `fit`, the size
/// shrinks so the window stays inside the display. Pure geometry.
func placement(window size: CGSize, display: CGRect, offset: CGPoint, fit: Bool) -> (origin: CGPoint, size: CGSize?) {
    let origin = CGPoint(x: display.minX + offset.x, y: display.minY + offset.y)
    guard fit else { return (origin, nil) }
    let fitted = CGSize(width: min(size.width, display.maxX - origin.x), height: min(size.height, display.maxY - origin.y))
    return (origin, fitted == size ? nil : fitted)
}

func setAX(_ element: AXUIElement, _ attribute: String, point: CGPoint) -> AXError {
    var value = point
    guard let axValue = AXValueCreate(.cgPoint, &value) else { return .failure }
    return AXUIElementSetAttributeValue(element, attribute as CFString, axValue)
}

func setAX(_ element: AXUIElement, _ attribute: String, size: CGSize) -> AXError {
    var value = size
    guard let axValue = AXValueCreate(.cgSize, &value) else { return .failure }
    return AXUIElementSetAttributeValue(element, attribute as CFString, axValue)
}

func axBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value as? Bool
}

/// Takes window `id` out of full screen by writing AXFullScreen false, then waits until the app
/// reports it left full screen and its frame has stopped changing (the exit animation takes about
/// a second). Returns the window as it rests then. The window keeps its CGWindowID.
func leaveFullScreen(_ element: AXUIElement, id: Int) throws -> WindowInfo {
    let error = AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, kCFBooleanFalse)
    guard error == .success else {
        throw CLIError("ax_failed", "leaving full screen failed with AXError \(error.rawValue)")
    }
    let deadline = Date(timeIntervalSinceNow: 10)
    var last: CGRect?
    var steady = 0
    while Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        guard axBool(element, "AXFullScreen") == false, let window = try? findWindow(id), window.onScreen else {
            last = nil
            steady = 0
            continue
        }
        steady = window.frame == last ? steady + 1 : 0
        last = window.frame
        if steady >= 3 { return window }
    }
    throw CLIError("fullscreen_not_left", "window \(id) did not leave full screen within 10 s")
}

func windowMove(_ arguments: [String], policy: Policy) throws -> JSONObject {
    try policy.refuseInService("window move")
    let options = try Options(arguments, syntax: Syntax.windowMove)
    guard let id = try options.optionalInt("--window", range: 1...Int(UInt32.max)) else {
        throw CLIError("bad_arguments", "window move needs --window ID")
    }
    let offset = CGPoint(x: try options.int("--x", default: 40, range: 0...20000),
                         y: try options.int("--y", default: 40, range: 0...20000))
    try requireAccessibility()
    let target = try resolveDisplay(options.string("--to") ?? "virtual")
    let original = try findWindow(id)
    var window = original
    let before = focusSnapshot(pid: window.pid)
    guard var (element, match) = try axWindow(for: window, policy: policy) else {
        throw CLIError("ax_window_not_found",
                       "no AX window of pid \(window.pid) matches window \(id) (by id or frame); a window on another Space may be missing from AXWindows (onScreen: \(window.onScreen))")
    }
    var minimized: CFTypeRef?
    if AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &minimized) == .success,
       (minimized as? Bool) == true {
        throw CLIError("window_minimized",
                       "window \(id) is minimized; vscreen does not unminimize it, because that can bring it to the front")
    }
    // A full-screen window refuses AXPosition (ax_failed below) unless the caller asks to leave full screen.
    var leftFullScreen = false
    if options.has("--leave-fullscreen"), axBool(element, "AXFullScreen") == true {
        window = try leaveFullScreen(element, id: id)
        leftFullScreen = true
        guard let found = try axWindow(for: window, policy: policy) else {
            throw CLIError("ax_window_not_found", "window \(id) left full screen, but no AX window of pid \(window.pid) matches it")
        }
        (element, match) = found
    }
    let displayFrame = CGDisplayBounds(target)
    guard offset.x < displayFrame.width, offset.y < displayFrame.height else {
        throw CLIError("bad_arguments",
                       "--x and --y must be inside the target display (\(Int(displayFrame.width))x\(Int(displayFrame.height)) points)")
    }
    let plan = placement(window: window.frame.size, display: displayFrame, offset: offset, fit: options.has("--fit"))

    // Move first, then shrink on the target display; a resize can shift the origin, so move again.
    var positionError = setAX(element, kAXPositionAttribute, point: plan.origin)
    var sizeError: AXError?
    if let size = plan.size {
        sizeError = setAX(element, kAXSizeAttribute, size: size)
        positionError = setAX(element, kAXPositionAttribute, point: plan.origin)
    }
    let during = focusSnapshot(pid: window.pid)

    // The window server reports the new frame a moment after the AX call returns.
    var moved = window
    for _ in 0..<20 {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        moved = try findWindow(id)
        if moved.frame.origin == plan.origin { break }
    }
    guard positionError == .success else {
        throw CLIError("ax_failed", "setting AXPosition failed with AXError \(positionError.rawValue)")
    }
    let after = focusSnapshot(pid: window.pid)
    let virtualID = virtualDisplayID()
    var result: JSONObject = [
        "window": windowJSON(moved, virtualID: virtualID),
        "before": windowJSON(original, virtualID: virtualID),
        "leftFullScreen": leftFullScreen,
        "to": ["display": Int(target), "frame": rectJSON(displayFrame)],
        "requested": ["x": Double(plan.origin.x), "y": Double(plan.origin.y)],
        "axWindowMatch": match.rawValue,
        "arrived": moved.displayID == target,
        "focus": focusReport(before: before, during: during, after: after),
    ]
    if let size = plan.size {
        result["resized"] = ["width": Double(size.width), "height": Double(size.height),
                             "ok": sizeError == .success]
    }
    // The AX writes returned, but the window did not end up as asked: that is a failure.
    if let sizeError, sizeError != .success {
        throw CLIError("ax_failed", "window \(id) moved, but setting AXSize failed with AXError \(sizeError.rawValue)", details: result)
    }
    guard moved.displayID == target else {
        throw CLIError("not_arrived", "window \(id) did not arrive on display \(target); see details.window", details: result)
    }
    return result
}

// MARK: - Focus evidence

/// Frontmost app and whether the target pid is active, read fresh.
struct FocusSnapshot {
    let frontmost: JSONObject
    let targetActive: Bool
}

/// NSWorkspace caches the frontmost app and updates it from run-loop notifications;
/// a short run-loop turn makes the value current for this process.
func focusSnapshot(pid: pid_t) -> FocusSnapshot {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
    let front = frontmostAppJSON()
    return FocusSnapshot(frontmost: front, targetActive: front["pid"] as? Int == Int(pid))
}

func focusReport(before: FocusSnapshot, during: FocusSnapshot, after: FocusSnapshot) -> JSONObject {
    let unchanged = NSDictionary(dictionary: before.frontmost).isEqual(to: during.frontmost)
        && NSDictionary(dictionary: during.frontmost).isEqual(to: after.frontmost)
    return [
        "frontmostBefore": before.frontmost,
        "frontmostDuring": during.frontmost,
        "frontmostAfter": after.frontmost,
        "frontmostUnchanged": unchanged,
        "targetActiveBefore": before.targetActive,
        "targetBecameFrontmost": !before.targetActive && (during.targetActive || after.targetActive),
    ]
}
