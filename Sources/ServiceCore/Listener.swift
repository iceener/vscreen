import Darwin
import Dispatch
import Foundation

public enum ListenerError: Error, Equatable, Sendable, CustomStringConvertible {
    case alreadyRunning(String)
    case notASocket(String)
    case system(SocketError)

    public var code: String {
        switch self {
        case .alreadyRunning: "service_running"
        case .notASocket, .system: "service_failed"
        }
    }

    public var description: String {
        switch self {
        case .alreadyRunning(let path): "another listener serves \(path)"
        case .notASocket(let path): "\(path) exists and is not a socket; it is left as it is"
        case .system(let error): "\(error)"
        }
    }
}

public final class ServiceListener: @unchecked Sendable {
    public static let socketMode: mode_t = 0o600

    public let path: String
    private let admit: @Sendable (uid_t, Int) -> Admission
    private let spawn: @Sendable (Int32) throws -> pid_t
    private let queue = DispatchQueue(label: "vscreen.service.listener")
    private var listener: Int32 = -1
    private var lock: Int32 = -1
    private var socketFile: (device: dev_t, inode: ino_t)?
    private var acceptSource: DispatchSourceRead?
    private var children: [pid_t: DispatchSourceProcess] = [:]

    public init(path: String, admit: @escaping @Sendable (uid_t, Int) -> Admission,
                spawn: @escaping @Sendable (Int32) throws -> pid_t) {
        self.path = path
        self.admit = admit
        self.spawn = spawn
    }

    public static func lockPath(for path: String) -> String { path + ".lock" }

    public static func isListening(at path: String) -> Bool {
        var status = stat()
        guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else { return false }
        let fd = open(lockPath(for: path), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
        flock(fd, LOCK_UN)
        return false
    }

    public var activeChildren: Int { queue.sync { children.count } }

    public func start(lockWait: Double = 2) throws(ListenerError) {
        let lockFile = open(Self.lockPath(for: path), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lockFile >= 0 else { throw .system(SocketError("open \(Self.lockPath(for: path))", errno)) }
        let deadline = Date().addingTimeInterval(lockWait)
        while flock(lockFile, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                close(lockFile)
                throw .alreadyRunning(path)
            }
            usleep(20_000)
        }
        var existing = stat()
        if lstat(path, &existing) == 0, existing.st_mode & S_IFMT != S_IFSOCK {
            close(lockFile)
            throw .notASocket(path)
        }
        let fd: Int32
        do {
            fd = try UnixSocket.listen(path, mode: Self.socketMode)
        } catch {
            close(lockFile)
            throw .system(error)
        }
        var bound = stat()
        if lstat(path, &bound) == 0 { socketFile = (bound.st_dev, bound.st_ino) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        lock = lockFile
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        acceptSource = source
        source.resume()
    }

    public func stop() {
        queue.sync {
            acceptSource?.cancel()
            acceptSource = nil
            if listener >= 0 { close(listener) }
            listener = -1
            var current = stat()
            if let socketFile, lstat(path, &current) == 0, current.st_dev == socketFile.device, current.st_ino == socketFile.inode {
                unlink(path)
            }
            socketFile = nil
            if lock >= 0 { close(lock) }
            lock = -1
        }
    }

    private func acceptPending() {
        while listener >= 0 {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
            _ = fcntl(connection, F_SETFL, fcntl(connection, F_GETFL) & ~O_NONBLOCK)
            UnixSocket.noSigPipe(connection)
            handle(connection)
            close(connection)
        }
    }

    private func handle(_ connection: Int32) {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(connection, &uid, &gid) == 0 else { return }
        switch admit(uid, children.count) {
        case .close:
            return
        case .refuse(let refusal):
            ServiceSession.send(.refused(refusal), to: connection)
        case .accept:
            do {
                track(try spawn(connection))
            } catch {
                ServiceSession.send(ServiceOutcome(answer: ["ok": false, "error": ["code": "service_failed",
                                                                                 "message": "the service cannot start a worker: \(error)"]]),
                                    to: connection)
            }
        }
    }

    private func track(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in self?.reap(pid) }
        children[pid] = source
        source.resume()
        reap(pid)
    }

    private func reap(_ pid: pid_t) {
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        guard result == pid || (result == -1 && errno == ECHILD) else { return }
        children.removeValue(forKey: pid)?.cancel()
    }
}
