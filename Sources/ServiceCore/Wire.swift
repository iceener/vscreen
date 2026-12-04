import CoreFoundation
import Foundation

public enum Wire {
    public static let version = 1
    public static let maxRequestLineBytes = 64 * 1024
    public static let requestDeadlineSeconds: Double = 5
    public static let maxAnswerLineBytes = 64 * 1024 * 1024
    public static let maxPayloadBytes = 4 * 1024 * 1024 * 1024
    static let newline = UInt8(ascii: "\n")
    static let requestFields: Set<String> = ["v", "scope", "argv"]
}

public enum WireError: Error, Equatable, Sendable, CustomStringConvertible {
    case lineTooLong(limit: Int)
    case emptyStream
    case truncatedLine
    case emptyLine
    case nulByte
    case notUTF8
    case notJSON
    case notObject
    case missingField(String)
    case unknownField(String)
    case wrongType(String)
    case unsupportedVersion
    case nulInString(String)
    case emptyArgv
    case trailingBytes
    case payloadOnFailure
    case payloadTooLarge(limit: Int)
    case truncatedPayload(expected: Int, received: Int)
    case reservedPayloadField

    public var description: String {
        switch self {
        case .lineTooLong(let limit): "the line is longer than \(limit) bytes"
        case .emptyStream: "the stream ended before any byte"
        case .truncatedLine: "the stream ended before the newline"
        case .emptyLine: "the line is empty"
        case .nulByte: "the line holds a NUL byte"
        case .notUTF8: "the line is not UTF-8"
        case .notJSON: "the line is not JSON"
        case .notObject: "the line is not a JSON object"
        case .missingField(let name): "the field \(name) is missing"
        case .unknownField(let name): "the field \(name) is not known"
        case .wrongType(let name): "the field \(name) has the wrong type"
        case .unsupportedVersion: "v must be \(Wire.version)"
        case .nulInString(let name): "the field \(name) holds a NUL character"
        case .emptyArgv: "argv is empty"
        case .trailingBytes: "bytes follow the end of the message"
        case .payloadOnFailure: "a failed answer carries a payload"
        case .payloadTooLarge(let limit): "the payload is larger than \(limit) bytes"
        case .truncatedPayload(let expected, let received): "the payload ended after \(received) of \(expected) bytes"
        case .reservedPayloadField: "the answer already has a payload field"
        }
    }
}

public struct ServiceRequest: Equatable, Sendable {
    public let scope: String
    public let argv: [String]

    public init(scope: String, argv: [String]) {
        self.scope = scope
        self.argv = argv
    }

    public func line() throws(WireError) -> Data {
        guard !argv.isEmpty else { throw .emptyArgv }
        guard !scope.utf8.contains(0) else { throw .nulInString("scope") }
        guard !argv.contains(where: { $0.utf8.contains(0) }) else { throw .nulInString("argv") }
        let object: [String: Any] = ["v": Wire.version, "scope": scope, "argv": argv]
        let data = try Wire.encode(object)
        guard data.count + 1 <= Wire.maxRequestLineBytes else { throw .lineTooLong(limit: Wire.maxRequestLineBytes) }
        return data + [Wire.newline]
    }

    public static func parse(_ line: Data) throws(WireError) -> ServiceRequest {
        let object = try Wire.decodeObject(line)
        if let unknown = object.keys.sorted().first(where: { !Wire.requestFields.contains($0) }) {
            throw .unknownField(unknown)
        }
        guard let version = object["v"] else { throw .missingField("v") }
        guard let number = version as? NSNumber, Wire.isInteger(number) else { throw .wrongType("v") }
        guard Int(exactly: number) == Wire.version else { throw .unsupportedVersion }
        guard let rawScope = object["scope"] else { throw .missingField("scope") }
        guard let scope = rawScope as? String else { throw .wrongType("scope") }
        guard !scope.utf8.contains(0) else { throw .nulInString("scope") }
        guard let rawArgv = object["argv"] else { throw .missingField("argv") }
        guard let list = rawArgv as? [Any] else { throw .wrongType("argv") }
        var argv: [String] = []
        for item in list {
            guard let word = item as? String else { throw .wrongType("argv") }
            guard !word.utf8.contains(0) else { throw .nulInString("argv") }
            argv.append(word)
        }
        guard !argv.isEmpty else { throw .emptyArgv }
        return ServiceRequest(scope: scope, argv: argv)
    }
}

public struct RequestReader: Sendable {
    private var buffer = Data()
    private var finished = false

    public init() {}

    public mutating func feed(_ bytes: Data) throws(WireError) -> ServiceRequest? {
        guard !finished else {
            if bytes.isEmpty { return nil }
            throw .trailingBytes
        }
        buffer.append(bytes)
        guard let end = buffer.firstIndex(of: Wire.newline) else {
            guard buffer.count < Wire.maxRequestLineBytes else { throw .lineTooLong(limit: Wire.maxRequestLineBytes) }
            return nil
        }
        guard end - buffer.startIndex + 1 <= Wire.maxRequestLineBytes else {
            throw .lineTooLong(limit: Wire.maxRequestLineBytes)
        }
        guard buffer.index(after: end) == buffer.endIndex else { throw .trailingBytes }
        let line = buffer[buffer.startIndex..<end]
        finished = true
        buffer = Data()
        return try ServiceRequest.parse(Data(line))
    }

    public func finish() throws(WireError) {
        guard !finished else { return }
        throw buffer.isEmpty ? .emptyStream : .truncatedLine
    }
}

public struct AnswerHead: Equatable, Sendable {
    public let ok: Bool
    public let payloadBytes: Int?
    public let json: Data
}

public enum AnswerPart: Equatable, Sendable {
    case head(AnswerHead)
    case payload(Data)
}

public enum Answer {
    public static func line(_ object: [String: Any], payloadBytes: Int? = nil) throws(WireError) -> Data {
        guard object["payload"] == nil else { throw .reservedPayloadField }
        var fields = object
        if let payloadBytes {
            guard object["ok"] as? Bool == true else { throw .payloadOnFailure }
            guard payloadBytes >= 0, payloadBytes <= Wire.maxPayloadBytes else {
                throw .payloadTooLarge(limit: Wire.maxPayloadBytes)
            }
            fields["payload"] = ["bytes": payloadBytes]
        }
        let data = try Wire.encode(fields)
        guard data.count + 1 <= Wire.maxAnswerLineBytes else { throw .lineTooLong(limit: Wire.maxAnswerLineBytes) }
        return data + [Wire.newline]
    }

    public static func head(_ line: Data, maxPayloadBytes: Int = Wire.maxPayloadBytes) throws(WireError) -> AnswerHead {
        let object = try Wire.decodeObject(line)
        guard let rawOK = object["ok"] else { throw .missingField("ok") }
        guard let number = rawOK as? NSNumber, Wire.isBoolean(number) else { throw .wrongType("ok") }
        let ok = number.boolValue
        if !ok {
            guard let error = object["error"] as? [String: Any] else { throw .missingField("error") }
            guard error["code"] is String else { throw .wrongType("error.code") }
        }
        guard let rawPayload = object["payload"] else { return AnswerHead(ok: ok, payloadBytes: nil, json: line) }
        guard ok else { throw .payloadOnFailure }
        guard let payload = rawPayload as? [String: Any], payload.count == 1 else { throw .wrongType("payload") }
        guard let number = payload["bytes"] as? NSNumber, Wire.isInteger(number), let bytes = Int(exactly: number), bytes >= 0 else {
            throw .wrongType("payload.bytes")
        }
        guard bytes <= maxPayloadBytes else { throw .payloadTooLarge(limit: maxPayloadBytes) }
        return AnswerHead(ok: ok, payloadBytes: bytes, json: line)
    }
}

public struct AnswerReader: Sendable {
    private enum State: Sendable {
        case line(Data)
        case payload(expected: Int, received: Int)
        case done
    }

    private let maxLineBytes: Int
    private let maxPayloadBytes: Int
    private var state = State.line(Data())
    private var sawBytes = false

    public init(maxLineBytes: Int = Wire.maxAnswerLineBytes, maxPayloadBytes: Int = Wire.maxPayloadBytes) {
        self.maxLineBytes = maxLineBytes
        self.maxPayloadBytes = maxPayloadBytes
    }

    public mutating func feed(_ bytes: Data) throws(WireError) -> [AnswerPart] {
        if !bytes.isEmpty { sawBytes = true }
        var parts: [AnswerPart] = []
        var rest = bytes[...]
        while !rest.isEmpty {
            switch state {
            case .line(var buffer):
                guard let end = rest.firstIndex(of: Wire.newline) else {
                    buffer.append(rest)
                    guard buffer.count < maxLineBytes else { throw .lineTooLong(limit: maxLineBytes) }
                    state = .line(buffer)
                    return parts
                }
                buffer.append(rest[rest.startIndex..<end])
                guard buffer.count + 1 <= maxLineBytes else { throw .lineTooLong(limit: maxLineBytes) }
                rest = rest[rest.index(after: end)...]
                let head = try Answer.head(buffer, maxPayloadBytes: maxPayloadBytes)
                parts.append(.head(head))
                state = head.payloadBytes.map { $0 > 0 ? .payload(expected: $0, received: 0) : .done } ?? .done
            case .payload(let expected, let received):
                let take = min(expected - received, rest.count)
                parts.append(.payload(Data(rest.prefix(take))))
                rest = rest.dropFirst(take)
                state = received + take == expected ? .done : .payload(expected: expected, received: received + take)
            case .done:
                throw .trailingBytes
            }
        }
        return parts
    }

    public func finish() throws(WireError) {
        switch state {
        case .done: return
        case .line(let buffer): throw buffer.isEmpty && !sawBytes ? .emptyStream : .truncatedLine
        case .payload(let expected, let received): throw .truncatedPayload(expected: expected, received: received)
        }
    }
}

extension Wire {
    static func encode(_ object: [String: Any]) throws(WireError) -> Data {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { throw .notJSON }
        return data
    }

    static func decodeObject(_ line: Data) throws(WireError) -> [String: Any] {
        guard !line.isEmpty else { throw .emptyLine }
        guard !line.contains(0) else { throw .nulByte }
        guard String(data: line, encoding: .utf8) != nil else { throw .notUTF8 }
        guard let value = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) else {
            throw .notJSON
        }
        guard let object = value as? [String: Any] else { throw .notObject }
        return object
    }

    static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func isInteger(_ number: NSNumber) -> Bool {
        !isBoolean(number) && !CFNumberIsFloatType(number as CFNumber)
    }
}
