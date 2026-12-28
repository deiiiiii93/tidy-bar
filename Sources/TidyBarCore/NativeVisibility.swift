import Foundation

/// The service operates on whole applications, independent of screen geometry.
public enum NativeVisibilityPlan {
    public static func allowed(running: Set<String>, hidden: Set<String>, own: String) -> [String] {
        running.subtracting(hidden).union([own]).filter { !$0.isEmpty }.sorted()
    }
}

public enum NativeVisibilityState: Equatable, Sendable {
    case expanded
    case preparing
    /// macOS accepted the request. Physical icon visibility is a separate check.
    case active
    case failed(String)
}

public struct NativeVisibilityDiagnostic: Equatable, Sendable {
    public let event: String
    public let request: UInt64
    public let elapsedMilliseconds: Int?

    public init(event: String, request: UInt64, elapsedMilliseconds: Int? = nil) {
        self.event = event
        self.request = request
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

@MainActor public protocol VisibilityLease: AnyObject {
    func activate(allowing: [String], completion: @escaping @MainActor (String?) -> Void)
    func invalidate() -> String?
}

@MainActor public protocol VisibilityBackend: AnyObject {
    var unavailableReason: String? { get }
    func makeLease() -> any VisibilityLease
}

/// Owns the active lease. Allowlist changes update it in place without tearing
/// it down. Reveal invalidates the lease immediately, even if macOS never calls
/// its completion handler.
@MainActor public final class NativeVisibilityCoordinator {
    public static let defaultTimeoutInterval: TimeInterval = 10

    public private(set) var state: NativeVisibilityState = .expanded
    public private(set) var revision: UInt64 = 0
    public var onChange: ((NativeVisibilityState) -> Void)?
    public var onDiagnostic: ((NativeVisibilityDiagnostic) -> Void)?
    private let backend: any VisibilityBackend
    private let timeoutInterval: TimeInterval
    private let uptime: () -> TimeInterval
    private let scheduleTimeout: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var lease: (any VisibilityLease)?
    private var activeAllowed: [String]?
    private var targetAllowed: [String]?
    private var inFlight: (seq: UInt64, ticket: UInt64, allowed: [String], startedAt: TimeInterval, timedOut: Bool)?
    private var attemptSeq: UInt64 = 0
    private var watchdogToken: UInt64 = 0

    public init(
        backend: any VisibilityBackend,
        timeoutInterval: TimeInterval = NativeVisibilityCoordinator.defaultTimeoutInterval,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        scheduleTimeout: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, action in
            Task { @MainActor in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                action()
            }
        }
    ) {
        self.backend = backend
        self.timeoutInterval = timeoutInterval
        self.uptime = uptime
        self.scheduleTimeout = scheduleTimeout
    }

    public func hide(running: Set<String>, hidden: Set<String>, own: String) {
        guard !own.isEmpty else {
            failAndRelease("Tidy Bar has no bundle identity.", diagnostic: "request.missing_identity")
            return
        }
        let allowed = NativeVisibilityPlan.allowed(running: running, hidden: hidden, own: own)
        guard !running.intersection(hidden.subtracting([own])).isEmpty else {
            diagnostic("request.no_targets", request: revision &+ 1)
            reveal()
            return
        }
        if let reason = backend.unavailableReason {
            failAndRelease(reason, diagnostic: "request.unavailable")
            return
        }
        if lease != nil, state == .preparing || state == .active, targetAllowed == allowed {
            diagnostic("request.unchanged", request: revision)
            return
        }

        revision &+= 1
        let ticket = revision
        diagnostic("request.started", request: ticket)
        if lease == nil {
            startNewLease(allowing: allowed, ticket: ticket)
            return
        }

        // Update the existing assertion in place. Invalidating it first makes
        // MenuBarAgent rebuild status-item scenes and stalls acknowledgement.
        targetAllowed = allowed
        diagnostic("request.retargeted", request: ticket)
        if let flight = inFlight, flight.timedOut {
            diagnostic("request.queued_after_timeout", request: ticket)
        } else {
            pump()
        }
    }

    public func reveal() {
        revision &+= 1
        diagnostic("reveal.requested", request: revision)
        invalidateTimersAndFlight()
        targetAllowed = nil
        if let error = releaseCurrentLease() { publish(.failed(error)) }
        else { publish(.expanded) }
    }

    public func timeout(ticket: UInt64) {
        handleTimeout(ticket: ticket)
    }

    private func startNewLease(allowing: [String], ticket: UInt64) {
        let next = backend.makeLease()
        lease = next
        activeAllowed = nil
        targetAllowed = allowing
        inFlight = nil
        publish(.preparing)
        guard revision == ticket, lease === next, targetAllowed == allowing else { return }
        pump()
    }

    private func pump() {
        guard let lease, let target = targetAllowed, inFlight == nil else { return }
        guard state == .preparing || state == .active else { return }
        if activeAllowed == target {
            watchdogToken &+= 1
            if state != .active {
                diagnostic("request.settled", request: revision)
                publish(.active)
            }
            return
        }
        // Serialize activations on one assertion because concurrent activations
        // on the same MBAssessmentModeAssertion can complete out of order.
        let ticket = revision
        let startedAt = uptime()
        attemptSeq &+= 1
        let seq = attemptSeq
        inFlight = (seq, ticket, target, startedAt, false)
        armWatchdog(seq: seq, ticket: ticket)
        diagnostic("request.activation_sent", request: ticket)
        lease.activate(allowing: target) { [weak self, weak lease] error in
            guard let self else { return }
            let elapsed = Int((self.uptime() - startedAt) * 1000)
            guard let lease, self.lease === lease,
                  let current = self.inFlight, current.seq == seq else {
                self.diagnostic("callback.stale", request: ticket, elapsedMilliseconds: elapsed)
                return
            }
            self.inFlight = nil
            self.watchdogToken &+= 1
            guard let error else {
                self.diagnostic("callback.succeeded", request: ticket, elapsedMilliseconds: elapsed)
                self.activeAllowed = target
                self.pump()
                return
            }
            self.diagnostic("callback.failed", request: ticket, elapsedMilliseconds: elapsed)
            if self.activeAllowed != nil {
                if self.targetAllowed == target { self.targetAllowed = self.activeAllowed }
                self.pump()
            } else {
                self.targetAllowed = nil
                let restoreError = self.releaseCurrentLease()
                self.publish(.failed(restoreError ?? error))
            }
        }
    }

    private func handleTimeout(ticket: UInt64) {
        guard let flight = inFlight, flight.ticket == ticket, !flight.timedOut,
              state == .preparing || state == .active else {
            diagnostic("timeout.stale", request: ticket)
            return
        }
        watchdogToken &+= 1
        diagnostic("timeout.fired", request: ticket)
        if activeAllowed != nil {
            inFlight?.timedOut = true
            targetAllowed = activeAllowed
            diagnostic("request.update_reverted", request: ticket)
            return
        }
        inFlight = nil
        revision &+= 1
        targetAllowed = nil
        let restoreError = releaseCurrentLease()
        publish(.failed(restoreError ?? "macOS did not confirm hiding. The request was cancelled; try again."))
    }

    private func failAndRelease(_ message: String, diagnostic event: String) {
        revision &+= 1
        diagnostic(event, request: revision)
        invalidateTimersAndFlight()
        targetAllowed = nil
        let restoreError = releaseCurrentLease()
        publish(.failed(restoreError ?? message))
    }

    private func armWatchdog(seq: UInt64, ticket: UInt64) {
        watchdogToken &+= 1
        let token = watchdogToken
        scheduleTimeout(timeoutInterval) { [weak self] in
            guard let self else { return }
            guard self.watchdogToken == token, self.inFlight?.seq == seq else {
                self.diagnostic("timeout.stale", request: ticket)
                return
            }
            self.handleTimeout(ticket: ticket)
        }
    }

    private func invalidateTimersAndFlight() {
        watchdogToken &+= 1
        inFlight = nil
    }

    private func releaseCurrentLease() -> String? {
        guard let lease else {
            activeAllowed = nil
            return nil
        }
        diagnostic("request.invalidating", request: revision)
        if let error = lease.invalidate() { return error }
        self.lease = nil
        activeAllowed = nil
        return nil
    }

    private func publish(_ state: NativeVisibilityState) {
        self.state = state
        onChange?(state)
    }

    private func diagnostic(_ event: String, request: UInt64, elapsedMilliseconds: Int? = nil) {
        onDiagnostic?(.init(event: event, request: request, elapsedMilliseconds: elapsedMilliseconds))
    }
}
