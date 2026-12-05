import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public protocol ACPTransport: Sendable {
    /// One ordered stream per connection, consumed by its session client.
    var events: AsyncStream<ACPTransportEvent> { get }
    func send(_ message: ACPMessage) async throws
    /// Stop I/O and finish the event stream before returning.
    func close() async
}

public enum ACPTransportEvent: Sendable, Equatable {
    case message(ACPMessage)
    case malformedMessage
    case disconnected(ACPDisconnect)
}

public struct ACPDisconnect: Sendable, Equatable {
    public let exitStatus: Int32?
    /// Stderr can echo credentials. Expose volume for diagnostics without exposing its content.
    public let stderrBytes: Int
    public let stderrTruncated: Bool

    public init(exitStatus: Int32?, stderrBytes: Int = 0, stderrTruncated: Bool = false) {
        self.exitStatus = exitStatus
        self.stderrBytes = stderrBytes
        self.stderrTruncated = stderrTruncated
    }
}

public enum ACPLifecycleError: Error, Equatable, Sendable {
    case closed
    case disconnected(ACPDisconnect)
    case framingLimit
    case stdio(Int32)
    case timeout(method: String)
    case unsupportedVersion(Int)
    case unsupportedOperation
    case invalidSessionID
    case sessionBusy
    case unknownSession
    case duplicateSession
    case connectionInUse
    case permissionUnavailable
    case invalidPermissionOption
}

public struct ACPProcessLaunchConfig: Equatable, Sendable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String]?
    public var workingDirectory: URL?

    public init(executable: URL, arguments: [String] = [], environment: [String: String]? = nil, workingDirectory: URL? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
    }
}

/// A launcher takes ownership of spawning with the supplied descriptors. It reports the child exit exactly once.
public typealias ACPProcessLauncher = @Sendable (ACPProcessLaunchConfig, ACPProcessStdio, @escaping @Sendable (Int32) -> Void) throws -> ACPProcessControl

public struct ACPProcessStdio: Sendable {
    public let stdin: FileHandle
    public let stdout: FileHandle
    public let stderr: FileHandle
}

public struct ACPProcessControl: Sendable {
    let terminate: @Sendable () -> Void

    public init(terminate: @escaping @Sendable () -> Void) { self.terminate = terminate }
}

public final class ProcessACPTransport: ACPTransport, Sendable {
    public let events: AsyncStream<ACPTransportEvent>
    private let io: ACPProcessIO

    public init(config: ACPProcessLaunchConfig, launcher: ACPProcessLauncher = ProcessACPTransport.launch) throws {
        let pair = AsyncStream<ACPTransportEvent>.makeStream(bufferingPolicy: .bufferingOldest(1024))
        events = pair.stream
        io = try ACPProcessIO(config: config, launcher: launcher, events: pair.continuation)
    }

    deinit { io.stop() }

    public func send(_ message: ACPMessage) async throws {
        var bytes = try JSONEncoder().encode(message)
        guard bytes.count <= ACPProcessIO.lineLimit else { throw ACPLifecycleError.framingLimit }
        bytes.append(10)
        try await io.send(bytes)
    }

    public func close() async {
        io.stop()
        await io.waitForExit()
    }

    public static func launch(_ config: ACPProcessLaunchConfig, stdio: ACPProcessStdio,
                              onExit: @escaping @Sendable (Int32) -> Void) throws -> ACPProcessControl {
        try ACPSystemProcess.spawn(config, stdio: stdio, onExit: onExit)
    }
}

/// Confined to the read queue except for socket shutdown (under the fd lock) and serialized writes.
private final class ACPProcessIO: @unchecked Sendable {
    static let lineLimit = 1 << 20

    private let events: AsyncStream<ACPTransportEvent>.Continuation
    private let readQueue = DispatchQueue(label: "side-a.acp.read")
    private let writeQueue = DispatchQueue(label: "side-a.acp.write")
    private let stdin: FileHandle
    private let stdout: FileHandle
    private let stderr: FileHandle
    private let closeLock = NSLock()
    private var inputClosed = false
    private var control: ACPProcessControl?
    private var outSource: DispatchSourceRead?
    private var errSource: DispatchSourceRead?
    private var stopRequested = false
    private var exited = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private var line = Data()
    private var droppingLine = false
    private var stderrTail = [UInt8](repeating: 0, count: 16 * 1024)
    private var stderrBytes = 0

    init(config: ACPProcessLaunchConfig, launcher: ACPProcessLauncher, events: AsyncStream<ACPTransportEvent>.Continuation) throws {
        let endpoints = try Self.makeInput()
        let out = Pipe()
        let err = Pipe()
        stdin = endpoints.parent
        stdout = out.fileHandleForReading
        stderr = err.fileHandleForReading
        self.events = events

        let child = ACPProcessStdio(stdin: endpoints.child, stdout: out.fileHandleForWriting, stderr: err.fileHandleForWriting)
        defer {
            Self.close(child.stdin)
            Self.close(child.stdout)
            Self.close(child.stderr)
        }
        // Serialize setup with exit callbacks from children that exit before the launcher returns.
        try readQueue.sync {
            try Self.prepare(stdout, nonblocking: true)
            try Self.prepare(stderr, nonblocking: true)
            try Self.prepare(child.stdout)
            try Self.prepare(child.stderr)
            control = try launcher(config, child) { [self] status in readQueue.async { self.finish(status: status) } }
            outSource = watch(stdout, isError: false)
            errSource = watch(stderr, isError: true)
        }
    }

    func send(_ bytes: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeQueue.async {
                do {
                    try self.write(bytes)
                    continuation.resume()
                } catch {
                    self.stop()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func write(_ bytes: Data) throws {
        let fd = try closeLock.withLock {
            guard !inputClosed else { throw ACPLifecycleError.closed }
            return stdin.fileDescriptor
        }
        try bytes.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return }
            var sent = 0
            while sent < buffer.count {
                #if canImport(Darwin)
                let count = Darwin.send(fd, start + sent, buffer.count - sent, 0)
                #else
                let count = Glibc.send(fd, start + sent, buffer.count - sent, Int32(MSG_NOSIGNAL))
                #endif
                if count > 0 { sent += count }
                else if count == 0 || errno != EINTR { throw ACPLifecycleError.stdio(count == 0 ? EPIPE : errno) }
            }
        }
    }

    func stop() {
        closeInput()
        readQueue.async {
            guard !self.stopRequested, !self.exited else { return }
            self.stopRequested = true
            self.control?.terminate()
        }
    }

    func waitForExit() async {
        await withCheckedContinuation { continuation in
            readQueue.async {
                if self.exited { continuation.resume() }
                else { self.exitWaiters.append(continuation) }
            }
        }
    }

    private func closeInput() {
        closeLock.withLock {
            guard !inputClosed else { return }
            inputClosed = true
            _ = shutdown(stdin.fileDescriptor, Int32(SHUT_RDWR))
            writeQueue.async { Self.close(self.stdin) }
        }
    }

    private func watch(_ file: FileHandle, isError: Bool) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: file.fileDescriptor, queue: readQueue)
        source.setEventHandler { [weak self] in self?.drain(file, isError: isError) }
        source.setCancelHandler { Self.close(file) }
        source.resume()
        return source
    }

    private func drain(_ file: FileHandle, isError: Bool) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        // Each dispatch source gets a turn even if a child keeps writing to the other pipe.
        for _ in 0..<32 {
            let count = read(file.fileDescriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return }
            guard count > 0 else {
                if isError { errSource?.cancel(); errSource = nil }
                else {
                    outSource?.cancel(); outSource = nil
                    // Once stdout is gone the connection cannot complete any more requests.
                    if !exited { stop() }
                }
                return
            }
            if isError {
                let at = stderrBytes % stderrTail.count
                let head = min(count, stderrTail.count - at)
                stderrTail.replaceSubrange(at..<(at + head), with: buffer.prefix(head))
                stderrTail.replaceSubrange(0..<(count - head), with: buffer[head..<count])
                stderrBytes += count
            } else {
                consume(buffer.prefix(count))
            }
        }
    }

    private func consume(_ bytes: ArraySlice<UInt8>) {
        var remaining = bytes
        while !remaining.isEmpty {
            let newline = remaining.firstIndex(of: 10)
            let piece = remaining[..<(newline ?? remaining.endIndex)]
            if line.count + piece.count > Self.lineLimit {
                droppingLine = true
                line.removeAll(keepingCapacity: true)
            }
            if !droppingLine { line.append(contentsOf: piece) }
            guard let newline else { return }
            if droppingLine { publish(.malformedMessage) }
            else if !line.isEmpty {
                if let message = try? JSONDecoder().decode(ACPMessage.self, from: line) { publish(.message(message)) }
                else { publish(.malformedMessage) }
            }
            line.removeAll(keepingCapacity: true)
            droppingLine = false
            remaining = remaining[(newline + 1)...]
        }
    }

    private func publish(_ event: ACPTransportEvent) {
        // Losing a response or permission request would leave the peer waiting for an event we can no longer deliver.
        if case .dropped = events.yield(event) { stop() }
    }

    private func finish(status: Int32) {
        guard !exited else { return }
        exited = true
        if outSource != nil { drain(stdout, isError: false) }
        if errSource != nil { drain(stderr, isError: true) }
        outSource?.cancel()
        errSource?.cancel()
        control = nil
        closeInput()
        events.yield(.disconnected(ACPDisconnect(exitStatus: status, stderrBytes: stderrBytes, stderrTruncated: stderrBytes > stderrTail.count)))
        stderrTail.removeAll()
        events.finish()
        for waiter in exitWaiters { waiter.resume() }
        exitWaiters.removeAll()
    }

    private static func makeInput() throws -> (parent: FileHandle, child: FileHandle) {
        var fds: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let socketType = SOCK_STREAM
        #else
        let socketType = Int32(SOCK_STREAM.rawValue)
        #endif
        guard socketpair(AF_UNIX, socketType, 0, &fds) == 0 else { throw ACPLifecycleError.stdio(errno) }
        let parent = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        try prepare(parent)
        try prepare(child)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        guard setsockopt(parent.fileDescriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw ACPLifecycleError.stdio(errno)
        }
        #if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(parent.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw ACPLifecycleError.stdio(errno)
        }
        #endif
        return (parent, child)
    }

    private static func prepare(_ file: FileHandle, nonblocking: Bool = false) throws {
        let fd = file.fileDescriptor
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1,
              !nonblocking || fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw ACPLifecycleError.stdio(errno) }
    }

    private static func close(_ file: FileHandle) {
        do { try file.close() }
        catch { /* The descriptor is already unusable. */ }
    }
}
