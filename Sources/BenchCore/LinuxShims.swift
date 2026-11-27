// lnxbenchd's own code, not copied from upstream: stand-ins for Apple-only APIs
// that the copied files call, so those files keep their call sites unchanged.

#if !canImport(OSLog)
import Foundation

/// No-op stand-in for os.Logger. lnxbenchd logs through its own logger; these
/// messages are the Mac app's diagnostics and are dropped on Linux.
struct Logger: Sendable {
    init(subsystem: String, category: String) {}
    func debug(_ message: OSLogMessage) {}
    func info(_ message: OSLogMessage) {}
    func notice(_ message: OSLogMessage) {}
    func error(_ message: OSLogMessage) {}
}

enum OSLogPrivacy { case `public`, `private`, auto }
enum OSLogFloatFormatting { case fixed(precision: Int) }

struct OSLogMessage: ExpressibleByStringInterpolation {
    struct StringInterpolation: StringInterpolationProtocol {
        init(literalCapacity: Int, interpolationCount: Int) {}
        mutating func appendLiteral(_ literal: String) {}
        mutating func appendInterpolation<T>(_ value: T, privacy: OSLogPrivacy = .auto) {}
        mutating func appendInterpolation(_ value: Double, format: OSLogFloatFormatting, privacy: OSLogPrivacy = .auto) {}
    }
    init(stringLiteral value: String) {}
    init(stringInterpolation: StringInterpolation) {}
}

/// No-op stand-in for OSSignposter (Instruments only).
public struct OSSignposter: Sendable {
    public struct IntervalState: Sendable {}
    public init(subsystem: String, category: String) {}
    public func beginInterval(_ name: StaticString) -> IntervalState { IntervalState() }
    public func endInterval(_ name: StaticString, _ state: IntervalState) {}
    public func emitEvent(_ name: StaticString) {}
}
#endif
