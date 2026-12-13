import Foundation
import LayoutKit

public enum ReplacementState: Equatable, Sendable {
    case idle
    case replacing(
        targetLanguage: Language,
        expectedAcks: Int,
        receivedAcks: Int,
        bufferedCount: Int
    )
}

public enum RecoveryCompletion: Equatable, Sendable {
    case none
    case completed(targetLanguage: Language, bufferedEvents: [RawKeyEvent])
    case timedOut(bufferedEvents: [RawKeyEvent])
}

public struct RecoveryBufferDecision: Equatable, Sendable {
    public let shouldBuffer: Bool
    public let timedOutEvents: [RawKeyEvent]?

    public init(shouldBuffer: Bool, timedOutEvents: [RawKeyEvent]?) {
        self.shouldBuffer = shouldBuffer
        self.timedOutEvents = timedOutEvents
    }
}

public struct RecoveryTapDecision: Equatable, Sendable {
    public let shouldBuffer: Bool
    public let drainedEvents: [RawKeyEvent]?
    public let resetBufferFirst: Bool
    public let eventSequence: UInt64

    public init(
        shouldBuffer: Bool,
        drainedEvents: [RawKeyEvent]?,
        resetBufferFirst: Bool,
        eventSequence: UInt64
    ) {
        self.shouldBuffer = shouldBuffer
        self.drainedEvents = drainedEvents
        self.resetBufferFirst = resetBufferFirst
        self.eventSequence = eventSequence
    }
}

public final class ReplacementRecoveryCoordinator: @unchecked Sendable {
    private struct ActiveSession {
        let targetLanguage: Language
        let expectedAcks: Int
        var receivedAcks: Int
        let startedAt: ContinuousClock.Instant
        let timeout: Duration
        var holdUntilWorkerReleases: Bool
        var expectedReplayAcks: Int
        var receivedReplayAcks: Int
        var bufferedEvents: [RawKeyEvent]
    }

    private let condition = NSCondition()
    private var session: ActiveSession?
    private var _eventSequence: UInt64 = 0

    public let timeout: Duration
    public let maxBufferCount: Int
    private let clock: @Sendable () -> ContinuousClock.Instant

    public init(
        timeout: Duration = .milliseconds(300),
        maxBufferCount: Int = 64,
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.timeout = timeout
        self.maxBufferCount = max(1, maxBufferCount)
        self.clock = clock
    }

    public var currentEventSequence: UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return _eventSequence
    }

    public var state: ReplacementState {
        condition.lock()
        defer { condition.unlock() }
        guard let session else {
            return .idle
        }
        return .replacing(
            targetLanguage: session.targetLanguage,
            expectedAcks: session.expectedAcks,
            receivedAcks: session.receivedAcks,
            bufferedCount: session.bufferedEvents.count
        )
    }

    public var isReplacing: Bool {
        condition.lock()
        defer { condition.unlock() }
        return session != nil
    }

    public func beginReplacement(
        expectedAcks: Int,
        targetLanguage: Language,
        timeoutOverride: Duration? = nil
    ) {
        _ = tryBeginReplacement(
            expectedSequence: nil,
            expectedAcks: expectedAcks,
            targetLanguage: targetLanguage,
            timeoutOverride: timeoutOverride
        )
    }

    @discardableResult
    public func tryBeginReplacement(
        expectedSequence: UInt64?,
        expectedAcks: Int,
        targetLanguage: Language,
        timeoutOverride: Duration? = nil,
        holdUntilWorkerReleases: Bool = false
    ) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if let expectedSequence, _eventSequence != expectedSequence {
            return false
        }
        guard expectedAcks > 0 else {
            session = nil
            condition.broadcast()
            return true
        }
        let effectiveTimeout = max(timeout, timeoutOverride ?? timeout)
        session = ActiveSession(
            targetLanguage: targetLanguage,
            expectedAcks: expectedAcks,
            receivedAcks: 0,
            startedAt: clock(),
            timeout: effectiveTimeout,
            holdUntilWorkerReleases: holdUntilWorkerReleases,
            expectedReplayAcks: 0,
            receivedReplayAcks: 0,
            bufferedEvents: []
        )
        condition.broadcast()
        return true
    }

    public func evaluateTapEvent(_ event: RawKeyEvent) -> RecoveryTapDecision {
        condition.lock()
        defer { condition.unlock() }

        let affectsSequence = (event.kind == .keyDown || event.kind == .leftMouseDown || event.kind == .rightMouseDown)

        guard var current = session else {
            if affectsSequence {
                _eventSequence &+= 1
            }
            return RecoveryTapDecision(
                shouldBuffer: false,
                drainedEvents: nil,
                resetBufferFirst: false,
                eventSequence: _eventSequence
            )
        }

        let now = clock()
        if (now - current.startedAt) >= current.timeout {
            let drained = current.bufferedEvents
            session = nil
            condition.broadcast()
            if affectsSequence {
                _eventSequence &+= 1
            }
            return RecoveryTapDecision(
                shouldBuffer: false,
                drainedEvents: drained,
                resetBufferFirst: true,
                eventSequence: _eventSequence
            )
        }

        if event.kind == .keyDown {
            if current.bufferedEvents.count < maxBufferCount {
                current.bufferedEvents.append(event)
                session = current
                condition.broadcast()
                return RecoveryTapDecision(
                    shouldBuffer: true,
                    drainedEvents: nil,
                    resetBufferFirst: false,
                    eventSequence: _eventSequence
                )
            } else {
                let drained = current.bufferedEvents
                session = nil
                condition.broadcast()
                _eventSequence &+= 1
                return RecoveryTapDecision(
                    shouldBuffer: false,
                    drainedEvents: drained,
                    resetBufferFirst: true,
                    eventSequence: _eventSequence
                )
            }
        }

        let drained = current.bufferedEvents
        if !drained.isEmpty {
            current.bufferedEvents.removeAll(keepingCapacity: true)
            session = current
        }
        if affectsSequence {
            _eventSequence &+= 1
        }
        return RecoveryTapDecision(
            shouldBuffer: false,
            drainedEvents: drained.isEmpty ? nil : drained,
            resetBufferFirst: false,
            eventSequence: _eventSequence
        )
    }

    public func shouldBufferOrCheckTimeout(_ event: RawKeyEvent) -> RecoveryBufferDecision {
        let decision = evaluateTapEvent(event)
        return RecoveryBufferDecision(
            shouldBuffer: decision.shouldBuffer,
            timedOutEvents: decision.drainedEvents
        )
    }

    public func acknowledgeSyntheticEvent() -> RecoveryCompletion {
        condition.lock()
        defer { condition.unlock() }

        guard var current = session else {
            return .none
        }

        current.receivedAcks += 1
        if current.receivedAcks >= current.expectedAcks {
            if current.holdUntilWorkerReleases {
                let now = clock()
                if (now - current.startedAt) >= current.timeout {
                    let events = current.bufferedEvents
                    session = nil
                    condition.broadcast()
                    return .timedOut(bufferedEvents: events)
                }
                session = current
                condition.broadcast()
                return .none
            }
            let events = current.bufferedEvents
            let target = current.targetLanguage
            session = nil
            condition.broadcast()
            return .completed(targetLanguage: target, bufferedEvents: events)
        }

        let now = clock()
        if (now - current.startedAt) >= current.timeout {
            let events = current.bufferedEvents
            session = nil
            condition.broadcast()
            return .timedOut(bufferedEvents: events)
        }

        session = current
        return .none
    }

    public func pollTimeout() -> [RawKeyEvent]? {
        condition.lock()
        defer { condition.unlock() }

        guard let current = session else {
            return nil
        }
        let now = clock()
        guard (now - current.startedAt) >= current.timeout else {
            return nil
        }
        let events = current.bufferedEvents
        session = nil
        condition.broadcast()
        return events
    }

    public func drainBufferedForWorkerReplay(
        maxWait: Duration = .milliseconds(25),
        isCancelled: (@Sendable () -> Bool)? = nil
    ) -> [RawKeyEvent]? {
        condition.lock()
        defer { condition.unlock() }
        guard var current = session else {
            return nil
        }
        if current.receivedAcks < current.expectedAcks && maxWait > .zero {
            let deadline = ContinuousClock.now + maxWait
            while let active = session,
                  active.receivedAcks < active.expectedAcks,
                  !(isCancelled?() ?? false) {
                if (clock() - active.startedAt) >= active.timeout {
                    break
                }
                let remaining = deadline - ContinuousClock.now
                guard remaining > .zero else { break }
                let comps = remaining.components
                let seconds = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
                if seconds <= 0 {
                    break
                }
                _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
            }
            guard let refreshed = session else {
                return nil
            }
            current = refreshed
        }
        if (clock() - current.startedAt) >= current.timeout {
            let events = current.bufferedEvents
            current.bufferedEvents.removeAll(keepingCapacity: true)
            if events.isEmpty {
                session = nil
                condition.broadcast()
                return []
            }
            // Keep the barrier open until the caller replays `events` and calls `finishWorkerBarrierIfEmpty()`.
            session = current
            return events
        }
        guard current.receivedAcks >= current.expectedAcks, !(isCancelled?() ?? false) else {
            current.holdUntilWorkerReleases = false
            session = current
            return nil
        }
        let events = current.bufferedEvents
        current.bufferedEvents.removeAll(keepingCapacity: true)
        session = current
        return events
    }

    public func expectReplayAcks(_ count: Int) {
        guard count > 0 else { return }
        condition.lock()
        defer { condition.unlock() }
        guard var current = session else { return }
        current.expectedReplayAcks += count
        session = current
    }

    public func acknowledgeReplayEvent() {
        condition.lock()
        defer { condition.unlock() }
        guard var current = session, current.expectedReplayAcks > 0 else {
            return
        }
        current.receivedReplayAcks += 1
        session = current
        condition.broadcast()
    }

    public func finishWorkerBarrierIfEmpty(
        maxReplayWait: Duration? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) -> [RawKeyEvent]? {
        condition.lock()
        defer { condition.unlock() }
        guard var current = session else {
            return nil
        }
        if current.bufferedEvents.isEmpty
            && current.receivedReplayAcks < current.expectedReplayAcks
            && (maxReplayWait.map { $0 > .zero } ?? true)
            && !(isCancelled?() ?? false) {
            let effectiveWait = maxReplayWait ?? current.timeout
            let deadline = ContinuousClock.now + effectiveWait
            while let active = session,
                  active.bufferedEvents.isEmpty,
                  active.receivedReplayAcks < active.expectedReplayAcks,
                  !(isCancelled?() ?? false) {
                let elapsed = clock() - active.startedAt
                if elapsed >= active.timeout {
                    break
                }
                let timeoutRemaining = active.timeout - elapsed
                let wallRemaining = deadline - ContinuousClock.now
                let remaining = min(timeoutRemaining, wallRemaining)
                guard remaining > .zero else { break }
                let comps = remaining.components
                let seconds = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
                if seconds <= 0 {
                    break
                }
                _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
            }
            guard let refreshed = session else {
                return nil
            }
            current = refreshed
        }
        let timedOut = (clock() - current.startedAt) >= current.timeout
        if current.bufferedEvents.isEmpty {
            if timedOut
                || current.receivedReplayAcks >= current.expectedReplayAcks
                || (isCancelled?() ?? false)
                || maxReplayWait == nil {
                session = nil
                condition.broadcast()
            }
            return nil
        }
        let events = current.bufferedEvents
        current.bufferedEvents.removeAll(keepingCapacity: true)
        if timedOut {
            session = nil
            condition.broadcast()
        } else {
            session = current
        }
        return events
    }

    public func finishReplacementEarly() -> [RawKeyEvent] {
        condition.lock()
        defer { condition.unlock() }
        let events = session?.bufferedEvents ?? []
        session = nil
        condition.broadcast()
        return events
    }

    public func drainAndReset() -> [RawKeyEvent] {
        condition.lock()
        defer { condition.unlock() }
        let events = session?.bufferedEvents ?? []
        session = nil
        condition.broadcast()
        return events
    }

    public func reset() {
        _ = drainAndReset()
    }
}
