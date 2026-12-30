import BenchCore
import Crypto
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Phones that asked for notifications, kept in `push.json`.
public final class PushDevices: Sendable {
    public struct Device: Codable, Sendable, Equatable {
        /// The phone's APNs device token.
        public var token: String
        /// The paired device (lnxbenchd's name for it) that registered it.
        public var device: String
        public var registered: Date
        /// The kinds it turned off in its settings.
        public var muted: [CompanionNotificationKind]?
        /// True when it can open sealed notifications.
        public var sealed: Bool
        /// The APNs environment its token turned out to be in, once known.
        public var environment: String?
    }

    let file: URL?
    private let list: Shared<[Device]>

    public init(stateDirectory: URL?) {
        file = stateDirectory?.appendingPathComponent("push.json")
        let saved = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Device].self, from: $0) }
        list = Shared(saved ?? [])
    }

    public var all: [Device] { list.withLock { $0 } }

    /// An APNs device token: hex, as the phone sends it.
    static func isToken(_ token: String) -> Bool {
        (32...200).contains(token.count) && token.allSatisfy(\.isHexDigit)
    }

    /// By token only, as upstream: two phones with one name don't evict
    /// each other.
    func register(token: String, device: String, sealed: Bool) {
        guard Self.isToken(token) else { return }
        update { devices in
            let muted = devices.first { $0.token == token }?.muted
            devices.removeAll { $0.token == token }
            devices.append(Device(token: token, device: device, registered: .now, muted: muted, sealed: sealed))
        }
    }

    func setMuted(_ kinds: [CompanionNotificationKind], token: String, device: String) {
        update { devices in
            guard let index = devices.firstIndex(where: { $0.token == token && $0.device == device }) else { return }
            devices[index].muted = kinds
        }
    }

    func setEnvironment(_ environment: String, token: String) {
        update { devices in
            guard let index = devices.firstIndex(where: { $0.token == token }), devices[index].environment != environment else { return }
            devices[index].environment = environment
        }
    }

    func forget(token: String) {
        update { $0.removeAll { $0.token == token } }
    }

    /// Forgets a token a device asked to stop: only if it's that device's.
    func forget(token: String, device: String) {
        update { $0.removeAll { $0.token == token && $0.device == device } }
    }

    private func update(_ change: (inout [Device]) -> Void) {
        let devices = list.withLock { devices -> [Device] in
            change(&devices)
            return devices
        }
        guard let file, let data = try? JSONEncoder().encode(devices) else { return }
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// Sends notifications through Workbench's push relay, which holds the
/// phone app's APNs key and passes each one to Apple unchanged. After
/// upstream's `PushSender` (Bench/Companion/PushSender.swift), relay only.
public struct PushRelay: Sendable {
    public let url: URL
    public static let workbench = URL(string: "https://workbench-push.vercel.app/api/push")!
    static let topic = "me.birchtree.BenchPhone"

    struct Failure: Error, CustomStringConvertible {
        var message: String
        var description: String { message }
    }

    public init(url: URL) { self.url = url }

    /// Sends one alert. Builds from Xcode use the sandbox and TestFlight
    /// builds production: an unknown token tries the sandbox first, then
    /// the other on "BadDeviceToken". Returns the environment that worked.
    /// `liveActivity` sends to a Live Activity's own token instead.
    func send(
        _ payload: [String: Any], to token: String, environment known: String?, collapseID: String?,
        liveActivity: Bool = false, priority: Int = 10
    ) async throws -> String {
        let first = known ?? "sandbox"
        do {
            try await post(payload, to: token, environment: first, collapseID: collapseID, liveActivity: liveActivity, priority: priority)
            return first
        } catch let failure as Failure where failure.message == "BadDeviceToken" && known == nil {
            let other = first == "sandbox" ? "production" : "sandbox"
            try await post(payload, to: token, environment: other, collapseID: collapseID, liveActivity: liveActivity, priority: priority)
            return other
        }
    }

    private func post(
        _ payload: [String: Any], to token: String, environment: String, collapseID: String?,
        liveActivity: Bool, priority: Int
    ) async throws {
        var envelope: [String: Any] = [
            "environment": environment, "token": token,
            "topic": liveActivity ? Self.topic + ".push-type.liveactivity" : Self.topic,
            "pushType": liveActivity ? "liveactivity" : "alert",
            "priority": priority, "payload": payload,
        ]
        if let collapseID { envelope["collapseID"] = String(collapseID.prefix(64)) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: envelope)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure(message: "No answer from the relay.") }
        guard http.statusCode == 200 else {
            let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String
            throw Failure(message: reason ?? "The relay answered \(http.statusCode).")
        }
    }
}

/// Tells phones when a tab needs them or finishes, as Workbench on a Mac
/// does (upstream's `Companion.handle` and `CompanionPush.notify`): sealed,
/// so the relay and Apple see only that something happened.
public actor Notifier {
    let devices: PushDevices
    let pairedDevices: DeviceStore
    let relay: PushRelay?
    /// The name in pairing links, which the phone's key and the
    /// notification's `host` go by.
    let host: String?
    private var last: [UUID: (activity: ActivityKind, stoppedAt: Date?)]?
    private var warned: Set<String> = []
    /// What was sent, for tests and logs: title, body, device.
    private(set) var sent: [(title: String, body: String, device: String)] = []
    var log: (@Sendable (String) -> Void)?

    public init(devices: PushDevices, pairedDevices: DeviceStore, relay: PushRelay?, host: String?) {
        self.devices = devices
        self.pairedDevices = pairedDevices
        self.relay = relay
        self.host = host
    }

    public func setLog(_ log: @escaping @Sendable (String) -> Void) { self.log = log }

    /// How many alerts went out, for `lnxbenchd notify-test`.
    public var sentCount: Int { sent.count }

    /// Compares the sidebar with the last look and notifies about tabs
    /// that started waiting or finished. The first look only remembers.
    /// Tabs someone has open notify too, as on the Mac: a locked phone
    /// keeps its conversation open for a while, and that's when it's
    /// needed most.
    func check(_ snapshot: ProjectsSnapshot) async {
        var now: [UUID: (activity: ActivityKind, stoppedAt: Date?)] = [:]
        var events: [(title: String, body: String, kind: CompanionNotificationKind, project: UUID, session: UUID, category: String)] = []
        for project in snapshot.projects {
            for session in project.sessions {
                now[session.id] = (session.activity, session.stoppedAt)
                // A project turned off for the phone (its menu's toggle) stays quiet.
                guard let before = last?[session.id], project.notifiesPhone != false else { continue }
                if session.activity == .waiting, before.activity != .waiting {
                    events.append(
                        (
                            "Claude needs you", session.question ?? "Waiting for your permission in \(project.name).",
                            .needsYou, project.id, session.id,
                            // Allow and Deny on the notification only when a yes or no answers it.
                            session.isAllowOrDeny ? NotificationActions.permissionCategory : NotificationActions.replyCategory
                        ))
                } else if before.activity == .working, session.activity == .done || session.activity == .idle,
                    session.stoppedAt != nil, session.stoppedAt != before.stoppedAt
                {
                    events.append(
                        (
                            "\(project.name): finished", session.summary ?? "Claude is done and waiting for your next message.",
                            .finished, project.id, session.id, NotificationActions.replyCategory
                        ))
                }
            }
        }
        last = now
        for event in events {
            await notify(
                title: event.title, body: event.body, kind: event.kind, project: event.project, session: event.session,
                category: event.category)
        }
    }

    /// Sends one alert to every registered phone that hasn't muted its kind.
    /// `kind` nil (a test) goes to every phone, muted kinds or not.
    /// `category` names the buttons the phone puts on it (`NotificationActions`).
    public func notify(
        title: String, body: String, kind: CompanionNotificationKind?, project: UUID?, session: UUID?, category: String? = nil
    ) async {
        guard let host, let relay else { return }
        for device in devices.all where kind.map({ !(device.muted ?? []).contains($0) }) ?? true {
            // Revoked since it registered: forget it.
            guard pairedDevices.isPaired(device.device) else {
                devices.forget(token: device.token)
                continue
            }
            // Only sealed, so the words never pass through the relay. A
            // device paired before lnxbenchd kept seal keys gets nothing.
            guard device.sealed, let key = pairedDevices.sealKey(for: device.device),
                let payload = Self.sealed(
                    title: title, body: body, project: project, session: session, host: host, key: key, category: category)
            else {
                if warned.insert(device.device).inserted {
                    log?(
                        "no notifications for \(device.device): pair it again (lnxbenchd pair --device \(device.device) --replace) so they can be sealed"
                    )
                }
                continue
            }
            do {
                let environment = try await relay.send(
                    payload, to: device.token, environment: device.environment,
                    collapseID: session.map { NotificationSeal.opaque($0.uuidString) })
                devices.setEnvironment(environment, token: device.token)
                sent.append((title, body, device.device))
                if sent.count > 50 { sent.removeFirst(sent.count - 50) }
            } catch {
                log?("couldn't notify \(device.device): \(error)")
                if "\(error)" == "Unregistered" { devices.forget(token: device.token) }
            }
        }
    }

    /// The payload upstream's `CompanionPush.sealed` builds: a placeholder
    /// outside, the real contents sealed with the device's key.
    /// The category goes inside only, as upstream: the phone's extension
    /// sets it once it has opened the seal.
    static func sealed(
        title: String, body: String, project: UUID?, session: UUID?, host: String, key: SymmetricKey, category: String? = nil
    ) -> [String: Any]? {
        let contents = NotificationSeal.Contents(
            title: title, body: body, project: project?.uuidString, session: session?.uuidString,
            url: nil, host: host, category: category)
        guard let sealed = try? NotificationSeal.seal(contents, with: key) else { return nil }
        return [
            "aps": [
                "alert": ["title": NotificationSeal.placeholderTitle, "body": NotificationSeal.placeholderBody],
                "sound": "default",
                "mutable-content": 1,
                "thread-id": NotificationSeal.opaque(project?.uuidString ?? "bench"),
            ] as [String: Any],
            NotificationSeal.payloadKey: sealed,
            NotificationSeal.keyIDKey: NotificationSeal.keyID(host: host),
        ]
    }
}
