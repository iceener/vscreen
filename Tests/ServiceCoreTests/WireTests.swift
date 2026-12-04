import Foundation
import ServiceCore
import Testing

private let scope = "/private/tmp/job-a"

private func line(_ text: String) -> Data { Data(text.utf8) + Data("\n".utf8) }

private func readRequest(_ bytes: Data) throws(WireError) -> ServiceRequest? {
    var reader = RequestReader()
    return try reader.feed(bytes)
}

private func requestError(_ bytes: Data) -> WireError? {
    do {
        _ = try readRequest(bytes)
        return nil
    } catch {
        return error
    }
}

private func paddedRequestLine(totalBytes: Int) throws -> Data {
    let empty = try ServiceRequest(scope: scope, argv: ["tree", ""]).line()
    let pad = String(repeating: "x", count: totalBytes - empty.count)
    let data = try ServiceRequest(scope: scope, argv: ["tree", pad]).line()
    #expect(data.count == totalBytes)
    return data
}

struct RequestWireTests {
    @Test func requestIsOneLineAndReadsBack() throws {
        let request = ServiceRequest(scope: scope, argv: ["type", "--pid", "42", "--text", "a\nb\"c/d"])
        let data = try request.line()
        #expect(data.last == UInt8(ascii: "\n"))
        #expect(data.filter { $0 == UInt8(ascii: "\n") }.count == 1)
        #expect(try readRequest(data) == request)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["v"] as? Int == 1)
    }

    @Test func requestReadsBackByteByByte() throws {
        let request = ServiceRequest(scope: scope, argv: ["doctor"])
        var reader = RequestReader()
        var result: ServiceRequest?
        for byte in try request.line() {
            #expect(result == nil)
            result = try reader.feed(Data([byte]))
        }
        #expect(result == request)
        try reader.finish()
    }

    @Test func requestOfExactly64KiBWithItsNewlineIsAccepted() throws {
        let data = try paddedRequestLine(totalBytes: Wire.maxRequestLineBytes)
        #expect(try readRequest(data)?.argv.count == 2)
    }

    @Test func requestOneByteOver64KiBIsRefusedByTheEncoder() throws {
        let empty = try ServiceRequest(scope: scope, argv: ["tree", ""]).line()
        let pad = String(repeating: "x", count: Wire.maxRequestLineBytes + 1 - empty.count)
        #expect(throws: WireError.lineTooLong(limit: Wire.maxRequestLineBytes)) {
            try ServiceRequest(scope: scope, argv: ["tree", pad]).line()
        }
    }

    @Test func requestOneByteOver64KiBIsRefusedByTheReader() throws {
        let fits = try paddedRequestLine(totalBytes: Wire.maxRequestLineBytes)
        var over = fits.dropLast()
        over.append(contentsOf: Data(" \n".utf8))
        #expect(over.count == Wire.maxRequestLineBytes + 1)
        #expect(requestError(Data(over)) == .lineTooLong(limit: Wire.maxRequestLineBytes))
    }

    @Test func requestWithoutNewlineIsRefusedAsSoonAsItReaches64KiB() {
        var reader = RequestReader()
        let almost = Data(repeating: UInt8(ascii: " "), count: Wire.maxRequestLineBytes - 1)
        #expect((try? reader.feed(almost)) == .some(nil))
        #expect(throws: WireError.lineTooLong(limit: Wire.maxRequestLineBytes)) {
            try reader.feed(Data(" ".utf8))
        }
    }

    @Test func bytesAfterTheRequestLineAreRefused() throws {
        let data = try ServiceRequest(scope: scope, argv: ["doctor"]).line()
        #expect(requestError(data + Data("x".utf8)) == .trailingBytes)
        var reader = RequestReader()
        #expect(try reader.feed(data) != nil)
        #expect(try reader.feed(Data()) == nil)
        #expect(throws: WireError.trailingBytes) { try reader.feed(Data("\n".utf8)) }
    }

    @Test func streamThatEndsEarlyIsRefused() throws {
        let empty = RequestReader()
        #expect(throws: WireError.emptyStream) { try empty.finish() }
        var partial = RequestReader()
        #expect(try partial.feed(Data("{\"v\":1".utf8)) == nil)
        #expect(throws: WireError.truncatedLine) { try partial.finish() }
    }

    @Test(arguments: [
        ("", WireError.emptyLine),
        ("{\"v\":1,\u{0}\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .nulByte),
        ("not json", .notJSON),
        ("{\"v\":1,\"scope\":\"/a\",\"argv\":[\"doctor\"]} {}", .notJSON),
        ("[1]", .notObject),
        ("\"text\"", .notObject),
        ("{\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .missingField("v")),
        ("{\"v\":\"1\",\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .wrongType("v")),
        ("{\"v\":true,\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .wrongType("v")),
        ("{\"v\":1.0,\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .wrongType("v")),
        ("{\"v\":null,\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .wrongType("v")),
        ("{\"v\":2,\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .unsupportedVersion),
        ("{\"v\":0,\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .unsupportedVersion),
        ("{\"v\":4294967297,\"scope\":\"/a\",\"argv\":[\"doctor\"]}", .unsupportedVersion),
        ("{\"v\":1,\"scope\":\"/a\",\"argv\":[\"doctor\"],\"token\":\"x\"}", .unknownField("token")),
        ("{\"v\":1,\"argv\":[\"doctor\"]}", .missingField("scope")),
        ("{\"v\":1,\"scope\":7,\"argv\":[\"doctor\"]}", .wrongType("scope")),
        ("{\"v\":1,\"scope\":[\"/a\"],\"argv\":[\"doctor\"]}", .wrongType("scope")),
        ("{\"v\":1,\"scope\":\"/a\\u0000b\",\"argv\":[\"doctor\"]}", .nulInString("scope")),
        ("{\"v\":1,\"scope\":\"/a\"}", .missingField("argv")),
        ("{\"v\":1,\"scope\":\"/a\",\"argv\":\"doctor\"}", .wrongType("argv")),
        ("{\"v\":1,\"scope\":\"/a\",\"argv\":[\"tree\",4242]}", .wrongType("argv")),
        ("{\"v\":1,\"scope\":\"/a\",\"argv\":[\"tree\",null]}", .wrongType("argv")),
        ("{\"v\":1,\"scope\":\"/a\",\"argv\":[]}", .emptyArgv),
        ("{\"v\":1,\"scope\":\"/a\",\"argv\":[\"tree\",\"--pid\\u0000\"]}", .nulInString("argv")),
    ])
    func malformedRequestIsRefused(text: String, expected: WireError) {
        #expect(requestError(line(text)) == expected)
    }

    @Test func requestThatIsNotUTF8IsRefused() {
        var bytes = Data("{\"v\":1,\"scope\":\"/a\",\"argv\":[\"".utf8)
        bytes.append(contentsOf: [0xFF, 0xFE])
        bytes.append(contentsOf: Data("\"]}\n".utf8))
        #expect(requestError(bytes) == .notUTF8)
    }

    @Test func requestInUTF16IsRefused() {
        let text = "{\"v\":1,\"scope\":\"/a\",\"argv\":[\"doctor\"]}"
        let bytes = text.data(using: .utf16LittleEndian)! + Data("\n".utf8)
        #expect(requestError(bytes) == .nulByte)
    }

    @Test func encoderRefusesWhatTheReaderWouldRefuse() {
        #expect(throws: WireError.emptyArgv) { try ServiceRequest(scope: scope, argv: []).line() }
        #expect(throws: WireError.nulInString("scope")) { try ServiceRequest(scope: "/a\u{0}", argv: ["doctor"]).line() }
        #expect(throws: WireError.nulInString("argv")) { try ServiceRequest(scope: scope, argv: ["doctor\u{0}"]).line() }
    }
}

private func readAnswer(_ chunks: [Data], maxLineBytes: Int = Wire.maxAnswerLineBytes,
                        maxPayloadBytes: Int = Wire.maxPayloadBytes) throws(WireError) -> (head: AnswerHead?, payload: Data) {
    var reader = AnswerReader(maxLineBytes: maxLineBytes, maxPayloadBytes: maxPayloadBytes)
    var head: AnswerHead?
    var payload = Data()
    for chunk in chunks {
        for part in try reader.feed(chunk) {
            switch part {
            case .head(let value):
                #expect(head == nil)
                head = value
            case .payload(let bytes):
                payload.append(bytes)
            }
        }
    }
    try reader.finish()
    return (head, payload)
}

private func answerError(_ chunks: [Data], maxLineBytes: Int = Wire.maxAnswerLineBytes,
                         maxPayloadBytes: Int = Wire.maxPayloadBytes) -> WireError? {
    do {
        _ = try readAnswer(chunks, maxLineBytes: maxLineBytes, maxPayloadBytes: maxPayloadBytes)
        return nil
    } catch {
        return error
    }
}

struct AnswerWireTests {
    @Test func answerWithoutPayloadIsOneLine() throws {
        let data = try Answer.line(["ok": true, "pid": 4242, "note": "a\nb"])
        #expect(data.filter { $0 == UInt8(ascii: "\n") }.count == 1)
        let read = try readAnswer([data])
        #expect(read.head?.ok == true)
        #expect(read.head?.payloadBytes == nil)
        #expect(read.payload.isEmpty)
        let object = try JSONSerialization.jsonObject(with: read.head!.json) as? [String: Any]
        #expect(object?["pid"] as? Int == 4242)
    }

    @Test func failedAnswerReadsBack() throws {
        let data = try Answer.line(["ok": false, "error": ["code": "not_owned", "message": "pid 815 is not a process of the job that asks"]])
        let read = try readAnswer([data])
        #expect(read.head?.ok == false)
    }

    @Test func payloadFollowsTheLineAndReadsBackInAnyChunks() throws {
        let bytes = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }) + Data("\n\n".utf8)
        let stream = try Answer.line(["ok": true, "kind": "png"], payloadBytes: bytes.count) + bytes
        for size in [1, 7, 4096, stream.count] {
            let chunks = stride(from: 0, to: stream.count, by: size).map { stream[$0..<min($0 + size, stream.count)] }.map { Data($0) }
            let read = try readAnswer(chunks)
            #expect(read.head?.payloadBytes == bytes.count)
            #expect(read.payload == bytes)
        }
    }

    @Test func emptyPayloadEndsTheAnswer() throws {
        let read = try readAnswer([try Answer.line(["ok": true], payloadBytes: 0)])
        #expect(read.head?.payloadBytes == 0)
        #expect(read.payload.isEmpty)
    }

    @Test func shortPayloadIsRefused() throws {
        let stream = try Answer.line(["ok": true], payloadBytes: 10) + Data("12345".utf8)
        #expect(answerError([stream]) == .truncatedPayload(expected: 10, received: 5))
    }

    @Test func bytesAfterTheAnswerAreRefused() throws {
        #expect(answerError([try Answer.line(["ok": true]) + Data("x".utf8)]) == .trailingBytes)
        #expect(answerError([try Answer.line(["ok": true], payloadBytes: 2) + Data("abc".utf8)]) == .trailingBytes)
    }

    @Test func answerStreamThatEndsEarlyIsRefused() {
        #expect(answerError([]) == .emptyStream)
        #expect(answerError([Data("{\"ok\":true}".utf8)]) == .truncatedLine)
    }

    @Test func encoderRefusesAPayloadOnAFailureAndAReservedField() {
        #expect(throws: WireError.payloadOnFailure) {
            try Answer.line(["ok": false, "error": ["code": "x", "message": "y"]], payloadBytes: 1)
        }
        #expect(throws: WireError.reservedPayloadField) { try Answer.line(["ok": true, "payload": 1]) }
        #expect(throws: WireError.payloadTooLarge(limit: Wire.maxPayloadBytes)) {
            try Answer.line(["ok": true], payloadBytes: Wire.maxPayloadBytes + 1)
        }
        #expect(throws: WireError.payloadTooLarge(limit: Wire.maxPayloadBytes)) { try Answer.line(["ok": true], payloadBytes: -1) }
    }

    @Test func payloadOverTheReadersLimitIsRefused() throws {
        let stream = try Answer.line(["ok": true], payloadBytes: 101)
        #expect(answerError([stream], maxPayloadBytes: 100) == .payloadTooLarge(limit: 100))
        #expect(answerError([try Answer.line(["ok": true], payloadBytes: 100) + Data(count: 100)], maxPayloadBytes: 100) == nil)
    }

    @Test func answerLineOverTheReadersLimitIsRefused() throws {
        let data = try Answer.line(["ok": true, "pad": String(repeating: "x", count: 100)])
        #expect(answerError([data], maxLineBytes: data.count) == nil)
        #expect(answerError([data], maxLineBytes: data.count - 1) == .lineTooLong(limit: data.count - 1))
        #expect(answerError([data.dropLast()], maxLineBytes: data.count - 1) == .lineTooLong(limit: data.count - 1))
    }

    @Test(arguments: [
        ("", WireError.emptyLine),
        ("[true]", .notObject),
        ("{\"pid\":1}", .missingField("ok")),
        ("{\"ok\":1}", .wrongType("ok")),
        ("{\"ok\":\"true\"}", .wrongType("ok")),
        ("{\"ok\":false}", .missingField("error")),
        ("{\"ok\":false,\"error\":{\"code\":7}}", .wrongType("error.code")),
        ("{\"ok\":false,\"error\":{\"code\":\"x\"},\"payload\":{\"bytes\":1}}", .payloadOnFailure),
        ("{\"ok\":true,\"payload\":7}", .wrongType("payload")),
        ("{\"ok\":true,\"payload\":{\"bytes\":1,\"path\":\"/etc/passwd\"}}", .wrongType("payload")),
        ("{\"ok\":true,\"payload\":{\"bytes\":-1}}", .wrongType("payload.bytes")),
        ("{\"ok\":true,\"payload\":{\"bytes\":1.5}}", .wrongType("payload.bytes")),
        ("{\"ok\":true,\"payload\":{\"bytes\":\"1\"}}", .wrongType("payload.bytes")),
        ("{\"ok\":true,\"payload\":{\"bytes\":true}}", .wrongType("payload.bytes")),
    ])
    func malformedAnswerIsRefused(text: String, expected: WireError) {
        #expect(answerError([line(text)]) == expected)
    }
}
