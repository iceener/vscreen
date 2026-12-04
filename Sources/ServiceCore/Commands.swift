public struct CommandSyntax: Equatable, Sendable {
    public let words: [String]
    public let values: Set<String>
    public let flags: Set<String>

    public init(_ words: [String], values: Set<String> = [], flags: Set<String> = []) {
        self.words = words
        self.values = values
        self.flags = flags
    }

    public func extract(_ option: String, from arguments: [String]) -> (rest: [String], value: String?) {
        var rest: [String] = []
        var value: String?
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if values.contains(argument), index + 1 < arguments.count {
                if argument == option {
                    value = arguments[index + 1]
                } else {
                    rest += [argument, arguments[index + 1]]
                }
                index += 2
            } else {
                rest.append(argument)
                index += 1
            }
        }
        return (rest, value)
    }
}

public enum Syntax {
    public static let elementValues: Set<String> = ["--pid", "--path", "--match", "--window"]

    public static let doctor = CommandSyntax(["doctor"])
    public static let permissionsRequest = CommandSyntax(["permissions", "request"])
    public static let displayStart = CommandSyntax(["display", "start"], values: ["--width", "--height", "--origin"],
                                                   flags: ["--no-hidpi"])
    public static let displayStatus = CommandSyntax(["display", "status"])
    public static let displayStop = CommandSyntax(["display", "stop"])
    public static let windowList = CommandSyntax(["window", "list"], values: ["--pid", "--app", "--bundle", "--display"],
                                                 flags: ["--all-layers"])
    public static let windowMove = CommandSyntax(["window", "move"], values: ["--window", "--to", "--x", "--y"],
                                                 flags: ["--fit", "--leave-fullscreen"])
    public static let tree = CommandSyntax(["tree"], values: ["--pid", "--window", "--depth", "--max-nodes"])
    public static let click = CommandSyntax(["click"], values: elementValues.union(["--action"]),
                                            flags: ["--post", "--allow-activation-risk"])
    public static let typeText = CommandSyntax(["type"], values: elementValues.union(["--text", "--mode"]))
    public static let key = CommandSyntax(["key"], values: elementValues.union(["--key", "--mods"]))
    public static let shot = CommandSyntax(["shot"], values: ["--display", "--window", "--pid", "--title", "-o", "--scale"],
                                           flags: ["--allow-main"])
    public static let record = CommandSyntax(["record"],
                                             values: ["--display", "--window", "--pid", "--title", "-o", "--duration", "--fps"],
                                             flags: ["--allow-main"])

    public static let all: [CommandSyntax] = [
        doctor, permissionsRequest, displayStart, displayStatus, displayStop, windowList, windowMove, tree, click, typeText,
        key, shot, record,
    ]

    public static func find(_ arguments: [String]) -> CommandSyntax? {
        all.first { $0.words.count == 2 && Array(arguments.prefix(2)) == $0.words }
            ?? all.first { $0.words.count == 1 && arguments.first == $0.words[0] }
    }
}
