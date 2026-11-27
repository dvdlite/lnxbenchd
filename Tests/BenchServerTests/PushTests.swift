import BenchCore
import Crypto
import Foundation
import Hummingbird
import HummingbirdTesting
import Synchronization
import Testing
@testable import BenchServer

/// Phone notifications, sent to a stand-in for Workbench's relay.
@Suite(.serialized) struct PushTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lnxbenchd-push-\(UUID().uuidString)")
    let host = "bench.example.com"
    let phoneToken = String(repeating: "ab", count: 32)

    /// What the stand-in relay was sent.
    final class Relay: Sendable {
        let received = Mutex<[Data]>([])
        /// Answers "BadDeviceToken" for this environment.
        let refuses: String?
        init(refuses: String? = nil) { self.refuses = refuses }
        var all: [[String: Any]] {
            received.withLock { $0 }.map { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any]) ?? [:] }
        }
    }

    func withRelay(refusing: String? = nil, _ body: @escaping @Sendable (URL, Relay) async throws -> Void) async throws {
        let relay = Relay(refuses: refusing)
        let router = Router()
        router.post("/api/push") { request, context -> Response in
            let buffer = try await request.body.collect(upTo: 1 << 20)
            let data = Data(buffer.readableBytesView)
            relay.received.withLock { $0.append(data) }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            if json["environment"] as? String == relay.refuses {
                return Response(status: .badRequest, body: .init(byteBuffer: ByteBuffer(string: #"{"reason":"BadDeviceToken"}"#)))
            }
            return Response(status: .ok)
        }
        try await Application(router: router).test(.live) { client in
            try await body(URL(string: "http://127.0.0.1:\(client.port!)/api/push")!, relay)
        }
    }

    /// A paired phone that registered for notifications.
    func notifier(relay: URL, sealHost: String? = "bench.example.com") throws -> (Notifier, DeviceStore, PushDevices, String) {
        let store = DeviceStore(stateDirectory: root)
        let token = try store.pair(device: "phone", sealHost: sealHost)
        let devices = PushDevices(stateDirectory: root)
        devices.register(token: phoneToken, device: "phone", sealed: true)
        return (Notifier(devices: devices, pairedDevices: store, relay: PushRelay(url: relay), host: host), store, devices, token)
    }

    static let project = UUID(), tab = UUID()

    func snapshot(
        _ activity: ActivityKind, question: String? = nil, allowOrDeny: Bool = false, summary: String? = nil, stoppedAt: Date? = nil,
        notifiesPhone: Bool? = nil
    ) -> ProjectsSnapshot {
        let session = CompanionSession(
            id: Self.tab, title: "Claude", activity: activity, question: question, isAllowOrDeny: allowOrDeny, summary: summary,
            stoppedAt: stoppedAt)
        return ProjectsSnapshot(projects: [
            CompanionProject(
                id: Self.project, name: "App", repoName: "app", path: "/srv/app",
                activity: activity, sessions: [session], notifiesPhone: notifiesPhone)
        ])
    }

    /// Opens a sealed payload the way the phone does: its key from the
    /// pairing link's token and host.
    func open(_ envelope: [String: Any], token: String) throws -> NotificationSeal.Contents {
        let payload = try #require(envelope["payload"] as? [String: Any])
        let aps = try #require(payload["aps"] as? [String: Any])
        let alert = try #require(aps["alert"] as? [String: Any])
        // Only the placeholder is readable on the way.
        #expect(alert["title"] as? String == NotificationSeal.placeholderTitle)
        #expect(alert["body"] as? String == NotificationSeal.placeholderBody)
        #expect(payload[NotificationSeal.keyIDKey] as? String == NotificationSeal.keyID(host: host))
        let sealed = try #require(payload[NotificationSeal.payloadKey] as? String)
        return try #require(NotificationSeal.open(sealed, with: NotificationSeal.key(token: token, host: host)))
    }

    @Test func aTabThatNeedsYouOrFinishesIsSentSealed() async throws {
        try await withRelay { url, relay in
            let (notifier, _, devices, token) = try notifier(relay: url)
            await notifier.check(snapshot(.working))
            #expect(relay.all.isEmpty)
            await notifier.check(snapshot(.waiting, question: "Claude needs your permission to use Bash", allowOrDeny: true))
            #expect(relay.all.count == 1)
            let first = try #require(relay.all.first)
            #expect(first["token"] as? String == phoneToken)
            #expect(first["environment"] as? String == "sandbox")
            #expect(first["topic"] as? String == "me.birchtree.BenchPhone")
            let contents = try open(first, token: token)
            #expect(contents.title == "Claude needs you")
            #expect(contents.body == "Claude needs your permission to use Bash")
            #expect(contents.session == Self.tab.uuidString && contents.project == Self.project.uuidString && contents.host == host)
            #expect(devices.all.first?.environment == "sandbox")
            // Allow, Deny and Reply on the phone; named inside the seal only.
            #expect(contents.category == NotificationActions.permissionCategory)
            #expect(((first["payload"] as? [String: Any])?["aps"] as? [String: Any])?["category"] == nil)

            await notifier.check(snapshot(.working))
            await notifier.check(snapshot(.done, summary: "All done.", stoppedAt: .now))
            #expect(relay.all.count == 2)
            let finished = try open(relay.all[1], token: token)
            #expect(finished.title == "App: finished" && finished.body == "All done.")
            #expect(finished.category == NotificationActions.replyCategory)
            // A plain question gets Reply only.
            await notifier.check(snapshot(.working))
            await notifier.check(snapshot(.waiting, question: "Which one?"))
            #expect(try open(relay.all[2], token: token).category == NotificationActions.replyCategory)
            #expect(relay.all.count == 3)
        }
    }

    @Test func theOtherEnvironmentWhenAppleSaysSo() async throws {
        try await withRelay(refusing: "sandbox") { url, relay in
            let (notifier, _, devices, _) = try notifier(relay: url)
            await notifier.notify(title: "t", body: "b", kind: .needsYou, project: nil, session: nil)
            #expect(relay.all.map { $0["environment"] as? String } == ["sandbox", "production"])
            #expect(devices.all.first?.environment == "production")
            // Known from now on.
            await notifier.notify(title: "t", body: "b", kind: .needsYou, project: nil, session: nil)
            #expect(relay.all.last?["environment"] as? String == "production")
            #expect(relay.all.count == 3)
        }
    }

    @Test func aProjectTurnedOffForThePhoneStaysQuiet() async throws {
        try await withRelay { url, relay in
            let (notifier, _, _, _) = try notifier(relay: url)
            await notifier.check(snapshot(.working, notifiesPhone: false))
            await notifier.check(snapshot(.waiting, question: "Which one?", notifiesPhone: false))
            #expect(relay.all.isEmpty)
            await notifier.check(snapshot(.working, notifiesPhone: true))
            await notifier.check(snapshot(.waiting, question: "Which one?", notifiesPhone: true))
            #expect(relay.all.count == 1)
        }
    }

    @Test func quietWhenMutedUnsealedOrRevoked() async throws {
        try await withRelay { url, relay in
            let (notifier, store, devices, _) = try notifier(relay: url)
            // Muted on the phone.
            devices.setMuted([.needsYou], token: phoneToken, device: "phone")
            await notifier.notify(title: "t", body: "b", kind: .needsYou, project: nil, session: nil)
            #expect(relay.all.isEmpty)
            await notifier.notify(title: "t", body: "b", kind: .finished, project: nil, session: nil)
            #expect(relay.all.count == 1)
            // A phone that can't open sealed ones gets nothing at all.
            devices.register(token: phoneToken, device: "phone", sealed: false)
            await notifier.notify(title: "t", body: "b", kind: .finished, project: nil, session: nil)
            #expect(relay.all.count == 1)
            // Revoked: forgotten.
            try store.revoke(device: "phone")
            await notifier.notify(title: "t", body: "b", kind: .finished, project: nil, session: nil)
            #expect(devices.all.isEmpty && relay.all.count == 1)
        }
    }

    @Test func aDevicePairedWithoutAHostHasNoSealKey() async throws {
        try await withRelay { url, relay in
            let (notifier, store, _, _) = try notifier(relay: url, sealHost: nil)
            #expect(store.sealKey(for: "phone") == nil)
            await notifier.notify(title: "t", body: "b", kind: .needsYou, project: nil, session: nil)
            #expect(relay.all.isEmpty)
        }
    }

    @Test func registrationsAreCheckedAndKept() throws {
        let devices = PushDevices(stateDirectory: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        devices.register(token: "not hex!", device: "phone", sealed: true)
        devices.register(token: phoneToken, device: "phone", sealed: true)
        devices.setMuted([.finished], token: phoneToken, device: "someone else")
        #expect(devices.all.count == 1 && devices.all.first?.muted == nil)
        devices.setMuted([.finished], token: phoneToken, device: "phone")
        let again = PushDevices(stateDirectory: root)
        #expect(again.all.first?.muted == [.finished])
        #expect(
            try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("push.json").path)[.posixPermissions] as? Int
                == 0o600)
    }
}
