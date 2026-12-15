import BenchCore
import Foundation
import Synchronization
import Testing
@testable import BenchServer

/// Dev servers found under tabs, and previews tunnelled to them.
@Suite(.serialized) struct PreviewTests {
    /// A small HTTP server on a free port, started with `environment`. It
    /// answers every request with "hello from <path>".
    final class TestServer: @unchecked Sendable {
        let process = Process()
        let port: Int

        init(environment: [String: String] = [:]) throws {
            let script = """
                import http.server, sys
                class H(http.server.BaseHTTPRequestHandler):
                    def do_GET(self):
                        body = b"x" * 3000000 if self.path == "/big" else ("hello from " + self.path).encode()
                        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
                        self.wfile.write(body)
                    def log_message(self, *a): pass
                s = http.server.HTTPServer(("127.0.0.1", 0), H)
                print(s.server_address[1], flush=True)
                s.serve_forever()
                """
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", "-c", script]
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
            let out = Pipe()
            process.standardOutput = out
            // Its own, so a server left running can't hold the test's output open.
            process.standardError = FileHandle.nullDevice
            try process.run()
            var line = Data()
            while !line.contains(UInt8(ascii: "\n")) {
                let byte = out.fileHandleForReading.readData(ofLength: 1)
                guard !byte.isEmpty else { break }
                line.append(byte)
            }
            port = Int(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }

        /// SIGKILL: the test runner's threads block SIGTERM, and a child
        /// started with Process inherits that, so terminate() does nothing.
        func stop() {
            guard process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }

        deinit { stop() }
    }

    @Test func procTablesAreRead() {
        let tcp = """
              sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
               0: 0100007F:1435 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 41234 1 0000000000000000 100 0 0 10 0
               1: 0100007F:A2C4 0100007F:1435 01 00000000:00000000 00:00000000 00000000  1000        0 41299 1 0000000000000000 20 4 30 10 -1
            """
        #expect(DevServers.parseTCP(tcp) == [41234: 5173])
        #expect(DevServers.parentPID(fromStat: "4242 (node (dev) x) S 4200 4242 4200 0 -1") == 4200)
    }

    @Test func aServerStartedInATabIsFound() throws {
        let tab = UUID()
        let server = try TestServer(environment: [DevServers.environmentKey: tab.uuidString])
        defer { server.stop() }
        #expect(server.port > 0)
        // The tab's pane is some other process; the variable ties the server to it.
        let found = DevServers.scan(panes: [tab: 1])
        #expect(found[tab]?.contains(server.port) == true)
        // Not a tab lnxbenchd has: not found.
        #expect(DevServers.scan(panes: [UUID(): 1]).values.allSatisfy { !$0.contains(server.port) })
    }

    /// The app's side: a mux that opens streams and reads what comes back.
    actor Client {
        var mux = TunnelMux()
        var received: [UInt32: Data] = [:]
        var problems: [UInt32: String] = [:]
        var ended: Set<UInt32> = []

        func open(_ port: Int) -> UInt32 { mux.open(port: port) }
        func send(_ bytes: Data, on id: UInt32) { mux.send(bytes, on: id) }
        func frames() -> [TunnelFrame] { mux.nextFrames() }

        func take(_ frame: TunnelFrame) {
            for event in mux.receive(frame) {
                switch event {
                case .data(let id, let bytes):
                    received[id, default: Data()].append(bytes)
                    mux.consumed(bytes.count, on: id)
                case .closed(let id, let problem):
                    ended.insert(id)
                    if let problem { problems[id] = problem }
                default:
                    break
                }
            }
        }
    }

    @Test func aPreviewReachesTheServerAndOnlyIt() async throws {
        let server = try TestServer()
        defer { server.stop() }
        let served = server.port
        let client = Client()
        let tunnels = PreviewTunnels(
            send: { frame in await client.take(frame) },
            check: { port in port == served ? nil : "Port \(port) isn't a server running in a tab." })
        func flush() async { for frame in await client.frames() { await tunnels.receive(frame) } }

        let id = await client.open(server.port)
        await client.send(Data("GET /about HTTP/1.0\r\nHost: localhost\r\n\r\n".utf8), on: id)
        await flush()
        for _ in 0..<100 where await !client.ended.contains(id) {
            try await Task.sleep(for: .milliseconds(50))
            await flush()
        }
        let reply = String(decoding: await client.received[id] ?? Data(), as: UTF8.self)
        #expect(reply.hasPrefix("HTTP/1.0 200"))
        #expect(reply.hasSuffix("hello from /about"))

        // A port no tab serves is refused, before any connection is made.
        let other = await client.open(server.port == 9 ? 10 : 9)
        await flush()
        #expect(await client.problems[other] == "Port \(server.port == 9 ? 10 : 9) isn't a server running in a tab.")
    }

    /// More than the window: it only all arrives if acks and paused reads work.
    @Test func aBigDownloadArrivesWhole() async throws {
        let server = try TestServer()
        defer { server.stop() }
        let client = Client()
        let tunnels = PreviewTunnels(send: { frame in await client.take(frame) }, check: { _ in nil })
        func flush() async { for frame in await client.frames() { await tunnels.receive(frame) } }
        let id = await client.open(server.port)
        await client.send(Data("GET /big HTTP/1.0\r\n\r\n".utf8), on: id)
        await flush()
        for _ in 0..<400 where await !client.ended.contains(id) {
            try await Task.sleep(for: .milliseconds(25))
            await flush()
        }
        let reply = await client.received[id] ?? Data()
        let body = reply.split(separator: Array("\r\n\r\n".utf8)).last ?? Data()
        #expect(await client.ended.contains(id))
        #expect(body.count == 3_000_000)
    }

    @Test func nothingListeningIsSaid() async throws {
        let port: Int
        do {
            // A port that was free a moment ago.
            let server = try TestServer()
            port = server.port
            server.stop()
        }
        let client = Client()
        let tunnels = PreviewTunnels(send: { frame in await client.take(frame) }, check: { _ in nil })
        let id = await client.open(port)
        for frame in await client.frames() { await tunnels.receive(frame) }
        for _ in 0..<100 where await client.problems[id] == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await client.problems[id] == "Nothing is answering on port \(port).")
        #expect(await tunnels.streamCount == 0)
    }
}
