import BenchCore
import Foundation

/// How much the lock screen dashboard (a Live Activity) shows. Its updates
/// can't be sealed like notifications, so whatever it shows passes through
/// Workbench's relay and Apple in the clear.
public enum DashboardLevel: String, Sendable, CaseIterable {
    /// No dashboard: not offered to phones.
    case off
    /// Project names and what each session is at (working, needs you,
    /// finished), never what Claude is doing or said.
    case counts
    /// As on a Mac: what each session is doing, asking or said last.
    case full
}

/// The lock screen dashboards phones started, kept up to date. After
/// upstream's `CompanionPush.updateDashboards` and `registerDashboard`,
/// with the text cut down to `level`.
public actor Dashboards {
    struct Dashboard {
        var registered: Date
        var state: DashboardAttributes.ContentState?
        var sentAt: Date?
        var environment: String?
    }

    let relay: PushRelay?
    private var dashboards: [String: Dashboard] = [:]
    /// What went out, newest last, for tests.
    private(set) var sent: [(state: DashboardAttributes.ContentState, alert: String?)] = []
    var log: (@Sendable (String) -> Void)?

    public init(relay: PushRelay?) {
        self.relay = relay
    }

    func setLog(_ log: @escaping @Sendable (String) -> Void) { self.log = log }

    var count: Int { dashboards.count }

    /// A phone started its dashboard (or ended it), with the Live
    /// Activity's push token.
    func register(token: String, ended: Bool) {
        guard PushDevices.isToken(token) else { return }
        if ended {
            dashboards[token] = nil
        } else if dashboards[token] == nil {
            dashboards[token] = Dashboard(registered: .now)
        }
    }

    /// Pushes the dashboard to every phone showing it, when it changed or
    /// it's been a while. Routine changes go at low priority; a session
    /// that just started needing you comes with an alert.
    func update(_ projects: [CompanionProject], level: DashboardLevel, now: Date = .now) async {
        guard let relay, level != .off, !dashboards.isEmpty else { return }
        let state = Self.state(for: projects, level: level, now: now)
        for (token, dashboard) in dashboards {
            // iOS ends a Live Activity after 8 hours, and keeps it on the
            // lock screen up to 4 more. Past that it's surely gone.
            if now.timeIntervalSince(dashboard.registered) > 12 * 60 * 60 {
                dashboards[token] = nil
                continue
            }
            let since = dashboard.sentAt.map { now.timeIntervalSince($0) } ?? .infinity
            guard dashboard.state != state || since > DashboardActivity.heartbeat else { continue }
            let newlyWaiting = dashboard.state != nil && state.waiting > (dashboard.state?.waiting ?? 0)
            // What a busy session is doing changes every few seconds; a
            // dashboard doesn't need every step.
            guard newlyWaiting || since > 10 else { continue }
            let alert: (title: String, body: String)? =
                newlyWaiting
                ? state.rows.first.map { ("An agent needs you", "\($0.project): \($0.text)") } : nil
            dashboards[token]?.state = state
            dashboards[token]?.sentAt = now
            do {
                let payload = try DashboardPayload.update(state, alert: alert, now: now)
                let environment = try await relay.send(
                    payload, to: token, environment: dashboard.environment, collapseID: nil,
                    liveActivity: true, priority: alert == nil ? 5 : 10)
                dashboards[token]?.environment = environment
                sent.append((state, alert?.body))
                if sent.count > 50 { sent.removeFirst(sent.count - 50) }
            } catch let failure as PushRelay.Failure where ["BadDeviceToken", "Unregistered", "ExpiredToken"].contains(failure.message) {
                dashboards[token] = nil
            } catch {
                log?("lock screen dashboard update failed: \(error)")
            }
        }
    }

    /// Upstream's dashboard, with each row's text cut down to `level`.
    static func state(for projects: [CompanionProject], level: DashboardLevel, now: Date = .now) -> DashboardAttributes.ContentState {
        var state = DashboardActivity.state(for: projects, now: now)
        guard level == .counts else { return state }
        state.rows = state.rows.map { row in
            var row = row
            row.text =
                switch ActivityKind(rawValue: row.activity) {
                case .waiting?: "Needs you"
                case .attention?: "Needs attention"
                case .working?, .remoteWorking?: "Working"
                case .done?: "Finished"
                default: ""
                }
            return row
        }
        return state
    }
}
