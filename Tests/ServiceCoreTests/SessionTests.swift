import CoreGraphics
import Darwin
import Foundation
import ServiceCore
import Testing

private func systemPolicy(canary: String) -> ServicePolicy<SystemFacts> {
    ServicePolicy(facts: SystemFacts(canary: canary, virtualDisplay: { Fixture.virtualDisplay }))
}

private final class Calls: @unchecked Sendable {
    var authorizations: [Authorization] = []
}

private func serve(_ input: Data?, deadline: Double = 2, canary: String, closeInput: Bool = false) throws
    -> (head: AnswerHead, calls: Int, seconds: Double) {
    let (server, client) = try Sockets.pair()
    defer { close(client) }
    if let input { #expect(UnixSocket.writeAll(client, input)) }
    if closeInput { shutdown(client, SHUT_WR) }
    let calls = Calls()
    let started = Date()
    _ = ServiceSession.serve(socket: server, policy: systemPolicy(canary: canary), deadline: deadline) { authorization in
        calls.authorizations.append(authorization)
        return ServiceOutcome(answer: ["ok": true])
    }
    let seconds = Date().timeIntervalSince(started)
    close(server)
    let answer = try Sockets.answer(try Sockets.readToEnd(client))
    return (answer.head, calls.authorizations.count, seconds)
}

struct SessionOverASocketPairTests {
    @Test func peerOutsideASandboxGetsPeerNotSandboxed() throws {
        let temp = try TempFolder()
        let canary = try temp.folder("canary")
        let job = try temp.folder("job")
        let line = try ServiceRequest(scope: job, argv: ["doctor"]).line()
        let result = try serve(line, canary: canary)
        #expect(try Sockets.code(result.head) == "peer_not_sandboxed")
        #expect(result.calls == 0)
    }

    @Test func malformedRequestGetsBadRequest() throws {
        let temp = try TempFolder()
        let canary = try temp.folder("canary")
        for input in ["tree --pid 1\n", "{\"v\":2,\"scope\":\"/\",\"argv\":[\"doctor\"]}\n", "{}\n{}\n", "\n"] {
            let result = try serve(Data(input.utf8), canary: canary)
            #expect(try Sockets.code(result.head) == "bad_request", "\(input)")
            #expect(result.calls == 0)
        }
    }

    @Test func requestThatEndsBeforeItsNewlineGetsBadRequest() throws {
        let temp = try TempFolder()
        let canary = try temp.folder("canary")
        let line = try ServiceRequest(scope: temp.path, argv: ["doctor"]).line().dropLast()
        let result = try serve(Data(line), canary: canary, closeInput: true)
        #expect(try Sockets.code(result.head) == "bad_request")
        let empty = try serve(nil, canary: canary, closeInput: true)
        #expect(try Sockets.code(empty.head) == "bad_request")
    }

    @Test func silentPeerIsClosedAfterTheDeadline() throws {
        let temp = try TempFolder()
        let canary = try temp.folder("canary")
        let result = try serve(nil, deadline: 0.3, canary: canary)
        #expect(try Sockets.code(result.head) == "bad_request")
        #expect(result.seconds >= 0.3)
        #expect(result.seconds < 3)
        let slow = try serve(Data("{\"v\":1,".utf8), deadline: 0.3, canary: canary)
        #expect(try Sockets.code(slow.head) == "bad_request")
    }

    @Test func payloadOfAFileIsSentWithItsExactSize() throws {
        let temp = try TempFolder()
        let text = String(repeating: "m", count: 300_000)
        let file = try temp.file("movie", text)
        let (server, client) = try Sockets.pair()
        defer { close(client) }
        DispatchQueue.global().async {
            ServiceSession.send(ServiceOutcome(answer: ["ok": true, "pixels": 1], payload: .file(TemporaryOutput(folder: temp.path, file: file))), to: server)
            close(server)
        }
        let answer = try Sockets.answer(try Sockets.readToEnd(client))
        #expect(answer.head.payloadBytes == 300_000)
        #expect(answer.payload == Data(text.utf8))
    }

    @Test func missingPayloadFileIsAFailureWithoutPayload() throws {
        let (server, client) = try Sockets.pair()
        defer { close(client) }
        ServiceSession.send(ServiceOutcome(answer: ["ok": true], payload: .file(TemporaryOutput(folder: "/private/tmp", file: "/private/tmp/vscreen-missing-\(UUID().uuidString)"))), to: server)
        close(server)
        let answer = try Sockets.answer(try Sockets.readToEnd(client))
        #expect(try Sockets.code(answer.head) == "output_failed")
        #expect(answer.head.payloadBytes == nil)
    }
}

@Suite(.enabled(if: SandboxLab.available, "needs /usr/bin/sandbox-exec and a test process outside any sandbox"))
struct SessionWithASandboxedPeerTests {
    private func ask(_ argv: [String], scope: (String, String) -> String) throws
        -> (outcome: ServiceOutcome, authorizations: [Authorization], peer: pid_t) {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let other = try temp.folder("other")
        let canary = try temp.folder("canary")
        let path = temp.path + "/s"
        let listener = try UnixSocket.listen(path, mode: 0o600)
        defer { close(listener) }
        let peer = try SandboxLab.sandboxedPeer(socket: path, writable: job, in: temp)
        defer { close(peer.input) }
        let connection = try Sockets.accept(listener)
        defer { close(connection) }
        #expect(UnixSocket.writeAll(peer.input, try ServiceRequest(scope: scope(job, other), argv: argv).line()))
        let calls = Calls()
        let outcome = ServiceSession.serve(socket: connection, policy: systemPolicy(canary: canary)) { authorization in
            calls.authorizations.append(authorization)
            return ServiceOutcome(answer: ["ok": true])
        }
        return (outcome, calls.authorizations, peer.child.pid)
    }

    private func code(_ outcome: ServiceOutcome) -> String? {
        (outcome.answer["error"] as? [String: Any])?["code"] as? String
    }

    @Test func sandboxedPeerOfItsOwnFolderReachesTheCommandGate() throws {
        let result = try ask(["display", "stop"]) { job, _ in job }
        #expect(code(result.outcome) == "not_allowed_in_service")
        #expect(result.authorizations.isEmpty)
    }

    @Test func sandboxedPeerIsCheckedByItsAuditToken() throws {
        let result = try ask(["doctor"]) { job, _ in job }
        #expect(result.outcome.answer["ok"] as? Bool == true)
        #expect(result.authorizations.map(\.peer.pid) == [result.peer])
        #expect(result.authorizations.first?.command.name == .doctor)
    }

    @Test func sandboxedPeerWithTheFolderOfAnotherJobGetsScopeRefused() throws {
        let result = try ask(["doctor"]) { _, other in other }
        #expect(code(result.outcome) == "scope_refused")
        #expect(result.authorizations.isEmpty)
    }

    @Test func peerTokenMembershipFollowsTheSandbox() throws {
        let temp = try TempFolder(prefix: TempFolder.socketPrefix)
        let job = try temp.folder("job")
        let other = try temp.folder("other")
        let canary = try temp.folder("canary")
        let path = temp.path + "/s"
        let listener = try UnixSocket.listen(path, mode: 0o600)
        defer { close(listener) }
        let peer = try SandboxLab.sandboxedPeer(socket: path, writable: job, in: temp)
        defer { close(peer.input) }
        let connection = try Sockets.accept(listener)
        defer { close(connection) }
        let token = try #require(PeerToken(socket: connection))
        #expect(token.pid == peer.child.pid)
        #expect(Sandbox.isSandboxed(token))
        #expect(Sandbox.membership(of: token, in: job, canary: canary) == .member)
        #expect(Sandbox.membership(of: token, in: other, canary: canary) == .notMember(.mayNotWriteFolder))
        #expect(Sandbox.membership(of: token, in: job, canary: job + "/../job") == .notMember(.canaryNotCanonical))
        var values = token.values
        values[7] &+= 1
        let wrongVersion = try #require(PeerToken(values: values))
        #expect(wrongVersion.pid == token.pid)
        #expect(!Sandbox.isSandboxed(wrongVersion))
        #expect(Sandbox.membership(of: wrongVersion, in: job, canary: canary) == .notMember(.processGone))
        peer.child.stop()
        #expect(!Sandbox.isSandboxed(token))
        #expect(Sandbox.membership(of: token, in: job, canary: canary) == .notMember(.processGone))
    }

    @Test func peerOutsideASandboxHasATokenButIsNoMember() throws {
        let temp = try TempFolder()
        let job = try temp.folder("job")
        let canary = try temp.folder("canary")
        let (server, client) = try Sockets.pair()
        defer {
            close(server)
            close(client)
        }
        let token = try #require(PeerToken(socket: server))
        #expect(token.pid == getpid())
        #expect(!Sandbox.isSandboxed(token))
        #expect(Sandbox.membership(of: token, in: job, canary: canary) == .notMember(.notSandboxed))
    }
}

@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: Built.vscreen), "needs the vscreen binary of swift build"))
struct ServeBinaryTests {
    @Test func serveAnswersOnItsStandardInputAndExits() throws {
        let temp = try TempFolder()
        let (server, client) = try Sockets.pair()
        defer { close(client) }
        let child = try Child(Built.vscreen, ["__serve"], stdin: server, stdout: server)
        close(server)
        #expect(UnixSocket.writeAll(client, try ServiceRequest(scope: temp.path, argv: ["doctor"]).line()))
        let answer = try Sockets.answer(try Sockets.readToEnd(client))
        #expect(try Sockets.code(answer.head) == "peer_not_sandboxed")
        try SandboxLab.waitUntil("__serve exits") { child.hasExited }
    }

    @Test func serveRefusesGarbage() throws {
        let (server, client) = try Sockets.pair()
        defer { close(client) }
        let child = try Child(Built.vscreen, ["__serve"], stdin: server, stdout: server)
        close(server)
        #expect(UnixSocket.writeAll(client, Data("help\n".utf8)))
        let answer = try Sockets.answer(try Sockets.readToEnd(client))
        #expect(try Sockets.code(answer.head) == "bad_request")
        try SandboxLab.waitUntil("__serve exits") { child.hasExited }
    }
}
