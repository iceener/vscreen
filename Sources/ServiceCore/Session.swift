import Darwin
import Foundation

public enum ServiceSession {
    public static func serve<F: Facts>(
        socket fd: Int32, policy: ServicePolicy<F>, deadline seconds: Double = Wire.requestDeadlineSeconds,
        execute: (Authorization) -> ServiceOutcome
    ) -> ServiceOutcome {
        UnixSocket.noSigPipe(fd)
        let outcome: ServiceOutcome
        do throws(Refusal) {
            let request = try readRequest(from: fd, deadline: seconds)
            guard let peer = PeerToken(socket: fd) else {
                throw Refusal(.peerNotSandboxed, "the asking process has no audit token; run vscreen directly")
            }
            outcome = execute(try policy.authorize(request, peer: peer))
        } catch {
            outcome = .refused(error)
        }
        send(outcome, to: fd)
        return outcome
    }

    public static func readRequest(from fd: Int32, deadline seconds: Double) throws(Refusal) -> ServiceRequest {
        let end = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, seconds) * 1_000_000_000)
        var reader = RequestReader()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < end else {
                throw Refusal(.badRequest, "no complete request within \(seconds) s")
            }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(min(Double(end - now) / 1_000_000, Double(Int32.max)).rounded(.up))
            let ready = poll(&poller, 1, wait)
            if ready < 0 {
                if errno == EINTR { continue }
                throw Refusal(.badRequest, "the request cannot be read: \(String(cString: strerror(errno)))")
            }
            if ready == 0 { continue }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw Refusal(.badRequest, "the request cannot be read: \(String(cString: strerror(errno)))")
            }
            do throws(WireError) {
                if count == 0 {
                    try reader.finish()
                    throw WireError.emptyStream
                }
                if let request = try reader.feed(Data(buffer[0..<count])) { return request }
            } catch {
                throw Refusal.badRequest(error)
            }
        }
    }

    @discardableResult
    public static func send(_ outcome: ServiceOutcome, to fd: Int32) -> Bool {
        switch outcome.payload {
        case nil:
            return UnixSocket.writeAll(fd, line(outcome.answer, payloadBytes: nil))
        case .data(let data):
            let head = line(outcome.answer, payloadBytes: data.count)
            return UnixSocket.writeAll(fd, head) && (!isPayloadHead(head) || UnixSocket.writeAll(fd, data))
        case .file(let output):
            return sendFile(outcome.answer, path: output.file, to: fd)
        }
    }

    private static func sendFile(_ answer: [String: Any], path: String, to fd: Int32) -> Bool {
        let file = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard file >= 0 else {
            return UnixSocket.writeAll(fd, line(failure("output_failed", "the service cannot read its own output"), payloadBytes: nil))
        }
        defer { close(file) }
        var status = stat()
        guard fstat(file, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            return UnixSocket.writeAll(fd, line(failure("output_failed", "the service output is not a file"), payloadBytes: nil))
        }
        let size = Int(status.st_size)
        let head = line(answer, payloadBytes: size)
        guard UnixSocket.writeAll(fd, head) else { return false }
        guard isPayloadHead(head) else { return true }
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var left = size
        while left > 0 {
            let count = read(file, &buffer, min(buffer.count, left))
            if count < 0 && errno == EINTR { continue }
            guard count > 0, buffer.withUnsafeBytes({ UnixSocket.writeAll(fd, $0.baseAddress!, count) }) else { return false }
            left -= count
        }
        return true
    }

    private static func line(_ answer: [String: Any], payloadBytes: Int?) -> Data {
        do {
            return try Answer.line(answer, payloadBytes: payloadBytes)
        } catch {
            return (try? Answer.line(failure("internal", "the answer cannot be encoded: \(error)"))) ?? Data()
        }
    }

    private static func isPayloadHead(_ line: Data) -> Bool {
        (try? Answer.head(line.dropLast()))?.payloadBytes != nil
    }

    private static func failure(_ code: String, _ message: String) -> [String: Any] {
        ["ok": false, "error": ["code": code, "message": message]]
    }
}
