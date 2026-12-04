import Foundation
import ServiceCore

let vscreenVersion = "0.1.0"

/// The command list printed by `vscreen help`; docs/usage.md mirrors it.
let commandList: [(usage: String, summary: String)] = [
    ("vscreen help", "Print this command list."),
    ("vscreen doctor", "Report permissions, signature, and display state without prompting."),
    ("vscreen permissions request", "Ask macOS for Accessibility and Screen Recording for vscreen. May show system dialogs; run it yourself."),
    ("vscreen display start [--width N] [--height N] [--no-hidpi] [--origin X,Y]",
     "Create the virtual display in a background daemon. Default 1920x1200 points, HiDPI, touching the main display only at its bottom-right corner. If the pointer moves onto it, the daemon puts the pointer back on the nearest real display."),
    ("vscreen display status", "Show whether the daemon runs and the display is online, with its frame."),
    ("vscreen display stop", "Stop the daemon and remove the virtual display."),
    ("vscreen window list [--pid P] [--app NAME] [--bundle ID] [--display virtual|main|ID] [--all-layers]",
     "List windows front to back: id (CGWindowID), pid, app, bundle id, title, frame, display, layer, on-screen, order. Layer 0 only unless --all-layers."),
    ("vscreen window move --window ID [--to virtual|main|DISPLAYID] [--x X --y Y] [--fit] [--leave-fullscreen]",
     "Move a window by AXPosition to X,Y points from the target display's top-left (default virtual, 40,40; must be inside the display). --fit shrinks it to stay inside the display. A full-screen window refuses the move (ax_failed) unless --leave-fullscreen: then it first leaves full screen (AXFullScreen false; leftFullScreen in the reply) and fails with fullscreen_not_left if it does not within 10 s. Never raises, activates, or unminimizes; fails with window_minimized or not_arrived."),
    ("vscreen tree --pid P [--window ID] [--depth N] [--max-nodes N]",
     "Accessibility tree of the app's windows as JSON: path, role, title, value, description (aria-label), identifier, domIdentifier, frame, actions, children."),
    ("vscreen click --pid P (--path PATH | --match TERMS) [--window ID] [--action NAME | --post --allow-activation-risk]",
     "Perform an AX action on the element: AXPress (default), AXConfirm, AXIncrement, AXDecrement, AXPick, or AXCancel; others (AXRaise, AXShowMenu) fail with action_not_allowed. --post sends mouse down/up at its centre to that pid only without moving the cursor; it may activate the app, so it needs --allow-activation-risk."),
    ("vscreen type --pid P (--path PATH | --match TERMS) [--window ID] --text T [--mode value|keys]",
     "value: set AXValue (replaces the text); fails with value_not_set or ax_failed when it does not take. keys: focus the element inside its app, then post Unicode key events to that pid only; fails with keys_not_routable when the app's focused element is another element, refuses control characters (use key), and fails with keys_no_effect when the value did not change. A window or sheet is never a target."),
    ("vscreen key --pid P --key NAME [--mods cmd,shift,alt,ctrl] [--path PATH | --match TERMS] [--window ID]",
     "Post one key (return, tab, escape, delete, arrows, a-z, 0-9, ...) to that pid only, to its focused element; with an element, focus it first and fail with keys_not_routable if focus stays elsewhere. Without an element it fails with target_frontmost when the app is frontmost."),
    ("vscreen shot (--window ID | --pid P | --title TEXT | --display virtual) -o FILE.png [--scale 1|2]",
     "Save a PNG of one window on the virtual display (preferred) or of the virtual display. A target is required. The main screen is refused (outside_virtual_display)."),
    ("vscreen record (--window ID | --pid P | --title TEXT | --display virtual) -o FILE.mov --duration SECONDS [--fps N]",
     "Record a movie (H.264, no audio) of one window on the virtual display or of the virtual display. Same target rules as shot. Returns when the file is finalized; SIGINT/SIGTERM/SIGHUP stop it early and cleanly."),
]

/// Parsed `--name value` options and `--flag` switches after the command words.
struct Options {
    private var values: [String: String] = [:]
    private var flags: Set<String> = []

    init(_ arguments: [String], syntax: CommandSyntax) throws {
        let valueOptions = syntax.values
        let flagOptions = syntax.flags
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if valueOptions.contains(argument) {
                guard index + 1 < arguments.count else { throw CLIError("bad_arguments", "\(argument) needs a value") }
                values[argument] = arguments[index + 1]
                index += 2
            } else if flagOptions.contains(argument) {
                flags.insert(argument)
                index += 1
            } else {
                throw CLIError("bad_arguments", "unknown argument: \(argument)")
            }
        }
    }

    func string(_ name: String) -> String? { values[name] }

    func int(_ name: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard let raw = values[name] else { return fallback }
        guard let value = Int(raw), range.contains(value) else {
            throw CLIError("bad_arguments", "\(name) must be an integer in \(range.lowerBound)...\(range.upperBound)")
        }
        return value
    }

    func optionalInt(_ name: String, range: ClosedRange<Int>) throws -> Int? {
        guard values[name] != nil else { return nil }
        return try int(name, default: 0, range: range)
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }
}

struct CommandResult {
    var json: JSONObject
    var payload: Payload?

    init(_ json: JSONObject, payload: Payload? = nil) {
        self.json = json
        self.payload = payload
    }
}

func route(_ arguments: [String], policy: Policy) throws -> CommandResult {
    let words = arguments.prefix(2).map { $0 }
    switch words.first {
    case nil, "help", "--help", "-h":
        return CommandResult(["version": vscreenVersion, "commands": commandList.map { ["usage": $0.usage, "summary": $0.summary] }])
    case "doctor":
        _ = try Options(Array(arguments.dropFirst()), syntax: Syntax.doctor)
        return CommandResult(doctor())
    case "permissions" where words.count > 1 && words[1] == "request":
        try policy.refuseInService("permissions request")
        _ = try Options(Array(arguments.dropFirst(2)), syntax: Syntax.permissionsRequest)
        return CommandResult(requestPermissions())
    case "display" where words.count > 1:
        let rest = Array(arguments.dropFirst(2))
        switch words[1] {
        case "start":
            try policy.refuseInService("display start")
            return CommandResult(try displayStart(rest))
        case "status":
            _ = try Options(rest, syntax: Syntax.displayStatus)
            return CommandResult(displayStatus())
        case "stop":
            try policy.refuseInService("display stop")
            _ = try Options(rest, syntax: Syntax.displayStop)
            return CommandResult(try displayStop())
        default: break
        }
    case "shot": return try shot(Array(arguments.dropFirst()), policy: policy)
    case "record": return try record(Array(arguments.dropFirst()), policy: policy)
    case "window" where words.count > 1:
        let rest = Array(arguments.dropFirst(2))
        switch words[1] {
        case "list": return CommandResult(try windowList(rest, policy: policy))
        case "move": return CommandResult(try windowMove(rest, policy: policy))
        default: break
        }
    case "tree": return CommandResult(try tree(Array(arguments.dropFirst()), policy: policy))
    case "click": return CommandResult(try click(Array(arguments.dropFirst()), policy: policy))
    case "type": return CommandResult(try typeText(Array(arguments.dropFirst()), policy: policy))
    case "key": return CommandResult(try key(Array(arguments.dropFirst()), policy: policy))
    default: break
    }
    throw CLIError("unknown_command", "unknown command: \(arguments.joined(separator: " ")); run `vscreen help`")
}

var arguments = Array(CommandLine.arguments.dropFirst())
if let socket = clientSocket(for: arguments) {
    runClient(arguments, socket: socket)
}
if arguments.first == daemonCommand {
    runDisplayDaemon(Array(arguments.dropFirst()))
}
if arguments == [serveCommand] {
    runServe()
}
if arguments.first == listenCommand {
    runListen(Array(arguments.dropFirst()))
}
let reexecuted = arguments.first == reexecMarker
if reexecuted { arguments.removeFirst() }
if !["help", "--help", "-h"].contains(arguments.first ?? "help") {
    runAsOwnResponsibleProcess(arguments, reexecuted: reexecuted)
}
do {
    emitSuccess(try route(arguments, policy: .direct).json)
} catch let error as CLIError {
    emitFailure(error)
} catch {
    emitFailure(CLIError("internal", "\(error)"))
}
