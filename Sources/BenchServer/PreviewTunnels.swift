import BenchCore
import Foundation
import NIOCore
import NIOPosix

/// lnxbenchd's end of one client's previews: each tunnel stream the app
/// opens becomes a TCP connection to `localhost` on that port, and bytes are
/// passed both ways through a `TunnelMux`. After upstream's
/// `PreviewTunnels`, on SwiftNIO sockets in place of Network's.
///
/// Only ports found listening under one of lnxbenchd's tabs are connected
/// (`DevServers`), so a paired device reaches the dev servers started there
/// and nothing else on the host (D-017).
///
/// Tunnel frames share the connection with everything else the client
/// gets. They go out one at a time from a single sender, each written
/// before the next, so a page's bundle can't hold a chat message up for
/// long, and a stream's reading pauses while it has a window's worth
/// waiting.
actor PreviewTunnels {
    /// The most bytes of tunnel frames one round of sending takes.
    static let socketBudget = 256 * 1024

    private final class Socket: @unchecked Sendable {
        let port: Int
        var channel: Channel?
        var isReady = false
        /// Bytes from the app, held until the connection is ready.
        var waiting: [Data] = []
        /// Reading stopped because the mux has a window's worth to send.
        var isPaused = false
        /// The last write, so closing waits for it.
        var lastWrite: EventLoopFuture<Void>?

        init(port: Int) { self.port = port }
    }

    /// What a socket's handler reports, in order.
    enum SocketEvent: Sendable {
        case data(Data)
        case closed(problem: String?)
    }

    private var mux = TunnelMux()
    private var sockets: [UInt32: Socket] = [:]
    private let send: @Sendable (TunnelFrame) async -> Void
    private let check: @Sendable (Int) async -> String?
    private var pumping = false
    private var pumpAgain = false

    /// `send` puts a frame on the client's connection and returns once it's
    /// written. `check` says why a port may not be connected, or nil when
    /// it may.
    init(send: @escaping @Sendable (TunnelFrame) async -> Void, check: @escaping @Sendable (Int) async -> String?) {
        self.send = send
        self.check = check
    }

    /// How many streams are open, for tests.
    var streamCount: Int { sockets.count }

    /// A frame from the app.
    func receive(_ frame: TunnelFrame) async {
        for event in mux.receive(frame) {
            switch event {
            case .open(let id, let port):
                await open(id, port: port)
            case .data(let id, let bytes):
                write(bytes, to: id)
            case .closed(let id, _):
                finish(id)
            case .connected:
                break
            }
        }
        await pump()
    }

    /// The client went away: every stream is over.
    func reset() {
        _ = mux.reset()
        for socket in sockets.values { socket.channel?.close(promise: nil) }
        sockets.removeAll()
    }

    // MARK: Streams

    private func open(_ id: UInt32, port: Int) async {
        if let old = sockets.removeValue(forKey: id) { old.channel?.close(promise: nil) }
        let problem = (1...65535).contains(port) ? await check(port) : "There's no port \(port)."
        if let problem {
            mux.refuse(id, problem: problem)
            return
        }
        let socket = Socket(port: port)
        sockets[id] = socket
        let (events, continuation) = AsyncStream.makeStream(of: SocketEvent.self)
        Task {
            do {
                // By name, so a server listening only on ::1, as Node often
                // does for "localhost", is found as well as one on 127.0.0.1.
                let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .connectTimeout(.seconds(5))
                    .channelOption(ChannelOptions.autoRead, value: false)
                    .channelInitializer { channel in channel.pipeline.addHandler(Reader(continuation)) }
                    .connect(host: "localhost", port: port).get()
                await self.connected(id, socket: socket, channel: channel)
            } catch {
                continuation.finish()
                await self.failed(id, socket: socket)
            }
            for await event in events { await self.socketEvent(id, socket: socket, event) }
        }
    }

    private func connected(_ id: UInt32, socket: Socket, channel: Channel) async {
        guard sockets[id] === socket else {
            channel.close(promise: nil)
            return
        }
        socket.channel = channel
        socket.isReady = true
        mux.accept(id)
        for bytes in socket.waiting { write(bytes, to: id) }
        socket.waiting = []
        channel.read()
        await pump()
    }

    private func failed(_ id: UInt32, socket: Socket) async {
        guard sockets[id] === socket else { return }
        // Nothing is listening: say so now.
        mux.refuse(id, problem: "Nothing is answering on port \(socket.port).")
        sockets[id] = nil
        await pump()
    }

    private func socketEvent(_ id: UInt32, socket: Socket, _ event: SocketEvent) async {
        guard sockets[id] === socket else { return }
        switch event {
        case .data(let bytes):
            mux.send(bytes, on: id)
            if mux.pendingBytes(on: id) >= TunnelMux.window {
                socket.isPaused = true
            } else {
                socket.channel?.read()
            }
        case .closed(let problem):
            // The server is done; what it sent still goes first.
            mux.close(id, problem: problem)
            sockets[id] = nil
            socket.channel?.close(promise: nil)
        }
        await pump()
    }

    private func write(_ bytes: Data, to id: UInt32) {
        guard let socket = sockets[id] else { return }
        guard socket.isReady, let channel = socket.channel else {
            socket.waiting.append(bytes)
            return
        }
        let count = bytes.count
        let written = channel.writeAndFlush(ByteBuffer(bytes: bytes))
        socket.lastWrite = written
        written.whenComplete { _ in
            Task { await self.consumed(count, on: id) }
        }
    }

    private func consumed(_ count: Int, on id: UInt32) async {
        mux.consumed(count, on: id)
        await pump()
    }

    /// The app closed the stream: writes already sent go first.
    private func finish(_ id: UInt32) {
        guard let socket = sockets.removeValue(forKey: id) else { return }
        guard let channel = socket.channel else { return }
        if let last = socket.lastWrite {
            last.whenComplete { _ in channel.close(promise: nil) }
        } else {
            channel.close(promise: nil)
        }
    }

    // MARK: Sending

    /// Sends what the mux has, one frame at a time from one sender so
    /// frames keep their order, and starts reading again on streams that
    /// have drained.
    private func pump() async {
        guard !pumping else {
            pumpAgain = true
            return
        }
        pumping = true
        repeat {
            pumpAgain = false
            var frames = mux.nextFrames(limit: Self.socketBudget)
            while !frames.isEmpty {
                for frame in frames { await send(frame) }
                frames = mux.nextFrames(limit: Self.socketBudget)
            }
            for (id, socket) in sockets where socket.isPaused && mux.pendingBytes(on: id) < TunnelMux.window {
                socket.isPaused = false
                socket.channel?.read()
            }
        } while pumpAgain
        pumping = false
    }

    /// Passes a socket's bytes and its end on, in order.
    private final class Reader: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let continuation: AsyncStream<SocketEvent>.Continuation
        private var ended = false

        init(_ continuation: AsyncStream<SocketEvent>.Continuation) { self.continuation = continuation }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            if let bytes = buffer.readData(length: buffer.readableBytes), !bytes.isEmpty { continuation.yield(.data(bytes)) }
        }

        func channelInactive(context: ChannelHandlerContext) {
            end(nil)
            context.fireChannelInactive()
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            end("The server on this port closed the connection.")
            context.close(promise: nil)
        }

        private func end(_ problem: String?) {
            guard !ended else { return }
            ended = true
            continuation.yield(.closed(problem: problem))
            continuation.finish()
        }
    }
}
