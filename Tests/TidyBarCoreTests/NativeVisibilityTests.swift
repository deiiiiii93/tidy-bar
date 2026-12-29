import Foundation
import Testing
@testable import TidyBarCore

@MainActor private final class ControlledLease: VisibilityLease {
    var activations: [[String]?] = []
    var completions: [@MainActor (String?) -> Void] = []
    var releases = 0
    var releaseError: String?
    var allowed: [String]? { activations.last ?? nil }
    var completion: (@MainActor (String?) -> Void)? { completions.last }

    func activate(allowing: [String]?, completion: @escaping @MainActor (String?) -> Void) {
        activations.append(allowing)
        completions.append(completion)
    }

    func invalidate() -> String? {
        releases += 1
        return releaseError
    }

    func finish(_ error: String? = nil, activationIndex index: Int? = nil) {
        let target = index ?? completions.count - 1
        guard completions.indices.contains(target) else { return }
        completions[target](error)
    }
}

@MainActor private final class ControlledBackend: VisibilityBackend {
    var unavailableReason: String?
    var leases: [ControlledLease] = []
    func makeLease() -> any VisibilityLease {
        let lease = ControlledLease()
        leases.append(lease)
        return lease
    }
}

@MainActor private final class WatchdogHarness {
    struct Scheduled {
        let delay: TimeInterval
        let action: @MainActor () -> Void
    }
    var scheduled: [Scheduled] = []
    func schedule(_ delay: TimeInterval, action: @escaping @MainActor () -> Void) {
        scheduled.append(.init(delay: delay, action: action))
    }
    func fireAll() {
        for item in scheduled { item.action() }
    }
}

@MainActor private final class DiagnosticRecorder {
    var events: [String] = []
}

@MainActor private func diagnosticEvents(_ coordinator: NativeVisibilityCoordinator) -> DiagnosticRecorder {
    let recorder = DiagnosticRecorder()
    coordinator.onDiagnostic = { diagnostic in
        let elapsed = diagnostic.elapsedMilliseconds.map { ",\($0)ms" } ?? ""
        recorder.events.append("\(diagnostic.request):\(diagnostic.event)\(elapsed)")
    }
    return recorder
}

@MainActor private func makeCoordinator(
    _ backend: ControlledBackend,
    uptime: @escaping () -> TimeInterval = { 10 },
    watchdogs: WatchdogHarness? = nil
) -> NativeVisibilityCoordinator {
    if let watchdogs {
        return NativeVisibilityCoordinator(
            backend: backend,
            timeoutInterval: NativeVisibilityCoordinator.defaultTimeoutInterval,
            uptime: uptime,
            scheduleTimeout: { delay, action in watchdogs.schedule(delay, action: action) }
        )
    }
    return NativeVisibilityCoordinator(backend: backend, uptime: uptime)
}

@Test func nativePlanNeverHidesItsOwnControl() {
    #expect(NativeVisibilityPlan.allowed(running: ["chosen", "keep", "tidy", ""], hidden: ["chosen", "tidy"], own: "tidy") == ["keep", "tidy"])
}

@Test @MainActor func nativeWaitsForAcknowledgementAndKeepsUnrestrictedLeaseOnReveal() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    #expect(coordinator.state == .preparing)
    #expect(backend.leases[0].allowed == ["keep", "tidy"])
    backend.leases[0].finish()
    #expect(coordinator.state == .active)
    coordinator.reveal()
    #expect(coordinator.state == .restoring)
    #expect(backend.leases[0].allowed == nil)
    backend.leases[0].finish()
    #expect(coordinator.state == .expanded)
    #expect(backend.leases[0].releases == 0)
    coordinator.shutdown()
    #expect(backend.leases[0].releases == 1)
}

@Test @MainActor func revealSupersedesPendingHideAndWaitsForUnrestrictedAcknowledgement() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    coordinator.reveal()
    #expect(coordinator.state == .restoring)
    backend.leases[0].finish(activationIndex: 0)
    #expect(coordinator.state == .restoring)
    #expect(backend.leases[0].allowed == nil)
    backend.leases[0].finish()
    #expect(coordinator.state == .expanded)
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func timeoutUsesTenSecondWatchdogAndRejectsLateCompletion() {
    let backend = ControlledBackend()
    let watchdogs = WatchdogHarness()
    var now = 10.0
    let coordinator = makeCoordinator(backend, uptime: { now }, watchdogs: watchdogs)
    let recorder = diagnosticEvents(coordinator)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    #expect(watchdogs.scheduled.map(\.delay) == [10])
    now = 20.0
    watchdogs.fireAll()
    #expect(coordinator.state == .restoring)
    #expect(backend.leases[0].allowed == nil)
    now = 20.25
    backend.leases[0].finish(activationIndex: 0)
    #expect(coordinator.state == .restoring)
    backend.leases[0].finish()
    if case .failed = coordinator.state {} else { Issue.record("Late completion must not undo timeout") }
    #expect(recorder.events == [
        "1:request.started", "1:request.activation_sent", "1:timeout.fired",
        "2:reveal.activation_sent", "1:callback.stale,10250ms", "2:reveal.succeeded,250ms",
    ])
}

@Test @MainActor func completedRequestDisarmsItsWatchdog() {
    let backend = ControlledBackend()
    let watchdogs = WatchdogHarness()
    let coordinator = makeCoordinator(backend, watchdogs: watchdogs)
    let recorder = diagnosticEvents(coordinator)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    #expect(coordinator.state == .active)
    watchdogs.fireAll()
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)
    #expect(recorder.events.last == "1:timeout.stale")
}

@Test @MainActor func unchangedAllowlistDuringPreparingPreservesTicketAndCallback() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    let ticket = coordinator.revision
    coordinator.hide(running: ["chosen", "keep", "otherHidden"], hidden: ["chosen", "otherHidden"], own: "tidy")
    #expect(coordinator.revision == ticket)
    #expect(coordinator.state == .preparing)
    backend.leases[0].finish()
    #expect(coordinator.state == .active)
    #expect(backend.leases.count == 1)
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func unchangedAllowlistDuringPreparingStillTimesOut() {
    let backend = ControlledBackend()
    let watchdogs = WatchdogHarness()
    let coordinator = makeCoordinator(backend, watchdogs: watchdogs)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    coordinator.hide(running: ["chosen", "keep", "otherHidden"], hidden: ["chosen", "otherHidden"], own: "tidy")
    #expect(coordinator.state == .preparing)
    #expect(watchdogs.scheduled.count == 1)
    watchdogs.fireAll()
    backend.leases[0].finish()
    if case .failed = coordinator.state {} else { Issue.record("Pending request must still time out after unchanged refresh") }
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func inventoryRefreshWithUnchangedAllowlistKeepsTheActiveLease() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    let recorder = diagnosticEvents(coordinator)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    let ticket = coordinator.revision
    coordinator.hide(running: ["chosen", "unrelated"], hidden: ["chosen", "unrelated"], own: "tidy")
    #expect(coordinator.revision == ticket)
    #expect(coordinator.state == .active)
    #expect(backend.leases.count == 1)
    #expect(backend.leases[0].releases == 0)
    coordinator.timeout(ticket: ticket)
    #expect(coordinator.state == .active)
    #expect(recorder.events == [
        "1:request.started", "1:request.activation_sent", "1:callback.succeeded,0ms",
        "1:request.settled", "1:request.unchanged", "1:timeout.stale",
    ])
}

@Test @MainActor func changedAllowlistUpdatesActiveLeaseInPlaceWithoutInvalidating() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    coordinator.hide(running: ["chosen", "keep", "newApp"], hidden: ["chosen"], own: "tidy")
    #expect(backend.leases.count == 1)
    #expect(backend.leases[0].releases == 0)
    #expect(backend.leases[0].activations == [["keep", "tidy"], ["keep", "newApp", "tidy"]])
    #expect(coordinator.state == .active)
    backend.leases[0].finish(nil, activationIndex: 1)
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func rapidRetargetsSerializeAndConvergeToLatestAllowlist() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()

    coordinator.hide(running: ["chosen", "keep", "a"], hidden: ["chosen"], own: "tidy")
    coordinator.hide(running: ["chosen", "keep", "a", "b"], hidden: ["chosen"], own: "tidy")
    #expect(backend.leases[0].activations == [
        ["keep", "tidy"],
        ["a", "keep", "tidy"],
    ])
    #expect(coordinator.state == .active)

    backend.leases[0].finish(nil, activationIndex: 1)
    #expect(backend.leases[0].activations == [
        ["keep", "tidy"],
        ["a", "keep", "tidy"],
        ["a", "b", "keep", "tidy"],
    ])
    backend.leases[0].finish(nil, activationIndex: 2)
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func retargetDuringInitialPreparingAppliesNewestAllowlistAfterAcknowledgement() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    coordinator.hide(running: ["chosen", "keep", "newApp"], hidden: ["chosen"], own: "tidy")
    #expect(coordinator.state == .preparing)
    #expect(backend.leases.count == 1)
    #expect(backend.leases[0].activations == [["keep", "tidy"]])
    #expect(backend.leases[0].releases == 0)

    backend.leases[0].finish()
    #expect(backend.leases[0].activations == [["keep", "tidy"], ["keep", "newApp", "tidy"]])
    #expect(coordinator.state == .preparing)
    backend.leases[0].finish(nil, activationIndex: 1)
    #expect(coordinator.state == .active)
}

@Test @MainActor func failedHideRestoresUnrestrictedVisibility() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish("Denied by service")
    #expect(backend.leases[0].allowed == nil)
    backend.leases[0].finish()
    #expect(coordinator.state == .failed("Denied by service"))
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func failedUpdateKeepsConfirmedHidingActiveAndCanBeRetried() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    coordinator.hide(running: ["chosen", "keep", "newApp"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish("Service busy", activationIndex: 1)
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)

    coordinator.hide(running: ["chosen", "keep", "newApp"], hidden: ["chosen"], own: "tidy")
    #expect(backend.leases[0].activations.count == 3)
    backend.leases[0].finish(nil, activationIndex: 2)
    #expect(coordinator.state == .active)
}

@Test @MainActor func timeoutDuringUpdateKeepsConfirmedLeaseWithoutDroppingHiding() {
    let backend = ControlledBackend()
    let watchdogs = WatchdogHarness()
    let coordinator = makeCoordinator(backend, watchdogs: watchdogs)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    coordinator.hide(running: ["chosen", "keep", "newApp"], hidden: ["chosen"], own: "tidy")
    #expect(coordinator.state == .active)
    watchdogs.fireAll()
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)
    #expect(backend.leases[0].activations.count == 2)
    // A late success after the timed-out update must not clobber a newer target.
    coordinator.hide(running: ["chosen", "keep", "other"], hidden: ["chosen"], own: "tidy")
    #expect(backend.leases[0].activations.count == 2)
    backend.leases[0].finish(nil, activationIndex: 1)
    #expect(backend.leases[0].allowed == ["keep", "other", "tidy"])
    backend.leases[0].finish(nil, activationIndex: 2)
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func failedSupersededUpdateStillConvergesToNewerTarget() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    coordinator.hide(running: ["chosen", "keep", "a"], hidden: ["chosen"], own: "tidy")
    coordinator.hide(running: ["chosen", "keep", "b"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish("Cancelled", activationIndex: 1)
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].allowed == ["b", "keep", "tidy"])
    backend.leases[0].finish(nil, activationIndex: 2)
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func failedRestorationKeepsTheLeaseForRetry() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    coordinator.reveal()
    backend.leases[0].finish("Restore failed")
    #expect(coordinator.state == .failed("Restore failed"))
    coordinator.reveal()
    backend.leases[0].finish()
    #expect(coordinator.state == .expanded)
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func restoreTimeoutAllowsRetryAndIgnoresLateAcknowledgement() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    let lease = backend.leases[0]
    lease.finish()
    coordinator.reveal()
    coordinator.timeout(ticket: coordinator.revision)
    if case .failed = coordinator.state {} else { Issue.record("Restore timeout must report failure") }
    coordinator.reveal()
    lease.finish(activationIndex: 1)
    #expect(coordinator.state == .restoring)
    lease.finish()
    #expect(coordinator.state == .expanded)
    #expect(lease.releases == 0)
}

@Test @MainActor func hideDuringRestoreWaitsForAcknowledgementAndReusesLease() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    let lease = backend.leases[0]
    lease.finish()
    coordinator.reveal()
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    #expect(lease.activations == [["tidy"], nil])
    lease.finish()
    #expect(coordinator.state == .preparing)
    #expect(lease.activations == [["tidy"], nil, ["tidy"]])
    lease.finish()
    #expect(coordinator.state == .active)
    #expect(lease.releases == 0)
}

@Test @MainActor func emptyOrOfflineSelectionsHoldNoRestriction() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["keep"], hidden: ["offline"], own: "tidy")
    #expect(coordinator.state == .expanded)
    #expect(backend.leases.isEmpty)
    coordinator.hide(running: ["tidy"], hidden: ["tidy"], own: "tidy")
    #expect(backend.leases.isEmpty)
}

@Test @MainActor func losingTargetsOrIdentityWhileActiveRestoresVisibility() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    coordinator.hide(running: ["chosen"], hidden: ["offline"], own: "tidy")
    backend.leases[0].finish()
    #expect(coordinator.state == .expanded)
    #expect(backend.leases[0].allowed == nil)

    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "")
    backend.leases[0].finish()
    if case .failed = coordinator.state {} else { Issue.record("Missing identity must fail") }
    #expect(backend.leases[0].allowed == nil)
}

@Test @MainActor func backendBecomingUnavailableRequestsRestoration() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    backend.unavailableReason = "Interface changed"
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    #expect(coordinator.state == .failed("Interface changed"))
    #expect(backend.leases[0].allowed == nil)
}

@Test @MainActor func unavailableBackendDoesNotCreateAnAssertion() {
    let backend = ControlledBackend()
    backend.unavailableReason = "Interface changed"
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    #expect(coordinator.state == .failed("Interface changed"))
    #expect(backend.leases.isEmpty)
}

@Test @MainActor func reentrantRevealDoesNotStartTheCancelledLease() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.onChange = { state in if state == .preparing { coordinator.reveal() } }
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    #expect(backend.leases[0].activations == [nil])
    backend.leases[0].finish()
    #expect(coordinator.state == .expanded)
}

@Test @MainActor func lateCallbackFromShutdownCannotDisturbNextSession() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    coordinator.shutdown()
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    #expect(backend.leases.count == 2)
    backend.leases[0].finish()
    #expect(coordinator.state == .preparing)
    #expect(backend.leases[1].releases == 0)
    backend.leases[1].finish()
    #expect(coordinator.state == .active)
}

@Test @MainActor func replacementAndRevealDiagnosticsIdentifyEachRequest() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    let recorder = diagnosticEvents(coordinator)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    coordinator.hide(running: ["chosen", "keep", "new"], hidden: ["chosen"], own: "tidy")
    coordinator.reveal()
    #expect(recorder.events == [
        "1:request.started", "1:request.activation_sent", "2:request.started",
        "2:request.retargeted", "3:reveal.requested", "3:reveal.activation_sent",
    ])
    coordinator.timeout(ticket: 2)
    #expect(recorder.events.last == "2:timeout.stale")
}

@Test @MainActor func realWatchdogExpiresUnacknowledgedRequest() async throws {
    let backend = ControlledBackend()
    let coordinator = NativeVisibilityCoordinator(backend: backend, timeoutInterval: 0.05)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    #expect(coordinator.state == .preparing)
    try await Task.sleep(for: .milliseconds(120))
    backend.leases[0].finish()
    if case .failed = coordinator.state {} else { Issue.record("Default watchdog must time out an unacknowledged request") }
    #expect(backend.leases[0].allowed == nil)
}

@Test @MainActor func realWatchdogDoesNotFireAfterRevealOrCompletion() async throws {
    let backend = ControlledBackend()
    let coordinator = NativeVisibilityCoordinator(backend: backend, timeoutInterval: 0.05)
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    coordinator.reveal()
    backend.leases[0].finish()
    coordinator.hide(running: ["chosen"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    try await Task.sleep(for: .milliseconds(120))
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)
}

@Test @MainActor func refreshBackToOriginalTargetWhilePreparingConvergesWithoutDuplicateWork() {
    let backend = ControlledBackend()
    let coordinator = makeCoordinator(backend)
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    backend.leases[0].finish()
    let original = ["keep", "tidy"]

    coordinator.hide(running: ["chosen", "keep", "extra"], hidden: ["chosen"], own: "tidy")
    coordinator.hide(running: ["chosen", "keep"], hidden: ["chosen"], own: "tidy")
    #expect(backend.leases[0].activations == [original, ["extra", "keep", "tidy"]])
    backend.leases[0].finish(nil, activationIndex: 1)
    // activeAllowed is now ["extra", "keep", "tidy"], so returning to the
    // confirmed original list issues one more update and then settles.
    #expect(backend.leases[0].allowed == original)
    backend.leases[0].finish(nil, activationIndex: 2)
    #expect(coordinator.state == .active)
    #expect(backend.leases[0].releases == 0)
}
