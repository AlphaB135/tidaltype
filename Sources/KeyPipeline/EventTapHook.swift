import Carbon
import CoreGraphics
import Foundation
import LayoutKit

public enum WorkerWorkItem: Equatable, Sendable {
    case keyEvent(RawKeyEvent, sequence: UInt64? = nil)
    case replayEvents([RawKeyEvent], resetBufferFirst: Bool)
    case tapReset
    case appActivated(String?)
    case externalLanguageChanged(Language?)
    case cycleMode
    case manualConvert
    case undoLastCorrection
    case stop
}

public final class WorkerWakeSignal: @unchecked Sendable {
    private let condition = NSCondition()
    private var queue: [WorkerWorkItem] = []

    public init() {}

    public func enqueue(_ item: WorkerWorkItem) {
        condition.lock()
        queue.append(item)
        condition.signal()
        condition.unlock()
    }

    public func wakeAll() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    public func waitAndDrain(
        timeout: Duration? = nil,
        shouldBreak: (@Sendable () -> Bool)? = nil
    ) -> [WorkerWorkItem] {
        condition.lock()
        if queue.isEmpty && shouldBreak?() != true {
            if let timeout {
                let comps = timeout.components
                let seconds = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
                let deadline = Date(timeIntervalSinceNow: max(0.001, seconds))
                while queue.isEmpty && shouldBreak?() != true {
                    if !condition.wait(until: deadline) {
                        break
                    }
                }
            } else {
                while queue.isEmpty && shouldBreak?() != true {
                    condition.wait()
                }
            }
        }
        let drained = queue
        queue.removeAll(keepingCapacity: true)
        condition.unlock()
        return drained
    }

    public func drainWithoutWaiting() -> [WorkerWorkItem] {
        condition.lock()
        let drained = queue
        queue.removeAll(keepingCapacity: true)
        condition.unlock()
        return drained
    }
}

public final class KeyWorkerThread: Thread, @unchecked Sendable {
    private let stateCondition = NSCondition()
    private var _isStopped = false
    private var _hasStarted = false
    private var _didEnterMain = false
    private var _didExitMain = false

    public let wakeSignal: WorkerWakeSignal
    public let cancellationFlag: CancellationFlag
    private let handler: @Sendable (WorkerWorkItem) -> Void
    private let pollTimeoutInterval: @Sendable () -> Duration?
    private let onPollTick: @Sendable () -> Void

    public var isStopped: Bool {
        if cancellationFlag.isCancelled {
            return true
        }
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return _isStopped
    }

    public init(
        wakeSignal: WorkerWakeSignal,
        cancellationFlag: CancellationFlag = CancellationFlag(),
        pollTimeoutInterval: @escaping @Sendable () -> Duration? = { nil },
        onPollTick: @escaping @Sendable () -> Void = {},
        handler: @escaping @Sendable (WorkerWorkItem) -> Void
    ) {
        self.wakeSignal = wakeSignal
        self.cancellationFlag = cancellationFlag
        self.pollTimeoutInterval = pollTimeoutInterval
        self.onPollTick = onPollTick
        self.handler = handler
        super.init()
        self.name = "com.tidaltype.key-worker"
        self.qualityOfService = .userInteractive
    }

    public override func main() {
        stateCondition.lock()
        _didEnterMain = true
        stateCondition.unlock()

        defer {
            stateCondition.lock()
            _didExitMain = true
            stateCondition.broadcast()
            stateCondition.unlock()
        }

        while !isStopped {
            let items = wakeSignal.waitAndDrain(timeout: pollTimeoutInterval()) { [weak self] in
                self?.isStopped ?? true
            }
            for item in items {
                if isStopped {
                    return
                }
                if case .stop = item {
                    cancellationFlag.cancel()
                    stateCondition.lock()
                    _isStopped = true
                    stateCondition.unlock()
                    return
                }
                handler(item)
            }
            if !isStopped {
                onPollTick()
            }
        }
    }

    public override func start() {
        stateCondition.lock()
        guard !_hasStarted && !_isStopped else {
            stateCondition.unlock()
            return
        }
        _hasStarted = true
        stateCondition.unlock()
        super.start()
    }

    public func stopAndWait(timeout: DispatchTimeInterval = .milliseconds(500)) {
        cancellationFlag.cancel()
        stateCondition.lock()
        _isStopped = true
        let started = _hasStarted
        let alreadyExited = _didExitMain
        stateCondition.unlock()

        wakeSignal.wakeAll()

        guard started && !alreadyExited else {
            return
        }

        let deadline = Self.deadlineDate(for: timeout)
        stateCondition.lock()
        while !_didExitMain {
            if !stateCondition.wait(until: deadline) {
                break
            }
        }
        stateCondition.unlock()
    }

    private static func deadlineDate(for timeout: DispatchTimeInterval) -> Date {
        switch timeout {
        case .seconds(let s):
            return Date(timeIntervalSinceNow: max(0.0, Double(s)))
        case .milliseconds(let ms):
            return Date(timeIntervalSinceNow: max(0.0, Double(ms) / 1_000.0))
        case .microseconds(let us):
            return Date(timeIntervalSinceNow: max(0.0, Double(us) / 1_000_000.0))
        case .nanoseconds(let ns):
            return Date(timeIntervalSinceNow: max(0.0, Double(ns) / 1_000_000_000.0))
        case .never:
            return Date.distantFuture
        @unknown default:
            return Date(timeIntervalSinceNow: 0.5)
        }
    }
}

public enum TapEventAction: Equatable, Sendable {
    case passThrough
    case consume
}

public final class CGEventTapHook: @unchecked Sendable {
    private enum LifecycleState: Equatable {
        case stopped
        case starting(generation: UInt64)
        case running(generation: UInt64)
        case stopping(generation: UInt64)
    }

    private final class SecureProbeState: @unchecked Sendable {
        let group = DispatchGroup()
        var hasActiveWaiter: Bool

        init(hasActiveWaiter: Bool) {
            self.hasActiveWaiter = hasActiveWaiter
            self.group.enter()
        }
    }

    private let stateCondition = NSCondition()
    private var lifecycleState: LifecycleState = .stopped
    private var lifecycleGeneration: UInt64 = 0
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var machPort: CFMachPort?
    private let recoveryCallbackQueue = DispatchQueue(label: "com.tidaltype.tap-recovery-callbacks", qos: .userInteractive)
    private let secureCacheLock = NSLock()
    private var _cachedSecureInputActive = false
    private var _hasCompletedSecureProbe = false
    private var _lastSecureProbeInstant: ContinuousClock.Instant?
    private var _inFlightSecureProbe: SecureProbeState?
    private var _secureProbeGeneration: UInt64 = 0
    private let secureProbeQueue = DispatchQueue(label: "com.tidaltype.secure-input-probe", qos: .userInteractive)
    private static let secureCacheTTL: Duration = .milliseconds(50)
    private static let defaultSecureProbeMicroBudget: DispatchTimeInterval = .microseconds(2_500)
    private let secureProbeMicroBudget: DispatchTimeInterval

    public let wakeSignal: WorkerWakeSignal
    public let recoveryCoordinator: ReplacementRecoveryCoordinator
    public let hotkeyRegistry: HotkeyRegistry
    public let secureInputChecker: any SecureInputChecking
    public let eventTag: Int64
    private var _onTapDisabledRecovered: (@Sendable () -> Void)?
    private var _onTapTerminated: (@Sendable () -> Void)?

    public var onTapDisabledRecovered: (@Sendable () -> Void)? {
        get {
            stateCondition.lock()
            defer { stateCondition.unlock() }
            return _onTapDisabledRecovered
        }
        set {
            stateCondition.lock()
            _onTapDisabledRecovered = newValue
            stateCondition.unlock()
        }
    }

    public var onTapTerminated: (@Sendable () -> Void)? {
        get {
            stateCondition.lock()
            defer { stateCondition.unlock() }
            return _onTapTerminated
        }
        set {
            stateCondition.lock()
            _onTapTerminated = newValue
            stateCondition.unlock()
        }
    }

    public var isActive: Bool {
        stateCondition.lock()
        let port: CFMachPort?
        if case .running = lifecycleState {
            port = machPort
        } else {
            port = nil
        }
        stateCondition.unlock()
        guard let port else {
            return false
        }
        return CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
    }

    public init(
        wakeSignal: WorkerWakeSignal,
        recoveryCoordinator: ReplacementRecoveryCoordinator,
        hotkeyRegistry: HotkeyRegistry,
        secureInputChecker: any SecureInputChecking = SystemSecureInputChecker(),
        eventTag: Int64 = SyntheticEventTag.keyReplacement
    ) {
        self.wakeSignal = wakeSignal
        self.recoveryCoordinator = recoveryCoordinator
        self.hotkeyRegistry = hotkeyRegistry
        self.secureInputChecker = secureInputChecker
        self.eventTag = eventTag
        self.secureProbeMicroBudget = Self.defaultSecureProbeMicroBudget
    }

    internal init(
        wakeSignal: WorkerWakeSignal,
        recoveryCoordinator: ReplacementRecoveryCoordinator,
        hotkeyRegistry: HotkeyRegistry,
        secureInputChecker: any SecureInputChecking = SystemSecureInputChecker(),
        eventTag: Int64 = SyntheticEventTag.keyReplacement,
        secureProbeMicroBudget: DispatchTimeInterval
    ) {
        self.wakeSignal = wakeSignal
        self.recoveryCoordinator = recoveryCoordinator
        self.hotkeyRegistry = hotkeyRegistry
        self.secureInputChecker = secureInputChecker
        self.eventTag = eventTag
        self.secureProbeMicroBudget = secureProbeMicroBudget
    }

    deinit {
        stop()
    }

    public func refreshSecureInputCacheAsync() {
        invalidateSecureProbeCache()
        scheduleSecureInputProbeIfNeeded()
    }

    @discardableResult
    public func start() -> Bool {
        while true {
            stateCondition.lock()
            switch lifecycleState {
            case .running:
                let port = machPort
                stateCondition.unlock()
                if let port, CFMachPortIsValid(port), CGEvent.tapIsEnabled(tap: port) {
                    return true
                }
                stop()
                continue

            case let .starting(gen):
                let deadline = Date(timeIntervalSinceNow: 2.0)
                while lifecycleState == .starting(generation: gen) {
                    if !stateCondition.wait(until: deadline) {
                        break
                    }
                }
                stateCondition.unlock()
                continue

            case let .stopping(gen):
                let deadline = Date(timeIntervalSinceNow: 2.0)
                while lifecycleState == .stopping(generation: gen) {
                    if !stateCondition.wait(until: deadline) {
                        break
                    }
                }
                stateCondition.unlock()
                continue

            case .stopped:
                lifecycleGeneration &+= 1
                let myGen = lifecycleGeneration

                let thread = Thread { [weak self] in
                    guard let self else { return }
                    self.runTapThread(generation: myGen)
                }
                thread.name = "com.tidaltype.event-tap"
                thread.qualityOfService = .userInteractive

                self.lifecycleState = .starting(generation: myGen)
                self.tapThread = thread
                stateCondition.broadcast()
                stateCondition.unlock()

                thread.start()

                stateCondition.lock()
                let deadline = Date(timeIntervalSinceNow: 2.0)
                while lifecycleState == .starting(generation: myGen) {
                    if !stateCondition.wait(until: deadline) {
                        break
                    }
                }
                let started = (lifecycleState == .running(generation: myGen))
                stateCondition.unlock()
                if started {
                    refreshSecureInputCacheAsync()
                }
                return started
            }
        }
    }

    private func runTapThread(generation myGen: UInt64) {
        defer {
            completeRunTapThread(generation: myGen)
        }

        stateCondition.lock()
        guard lifecycleState == .starting(generation: myGen) else {
            stateCondition.unlock()
            return
        }
        stateCondition.unlock()

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, userInfo -> Unmanaged<CGEvent>? in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let hook = Unmanaged<CGEventTapHook>.fromOpaque(userInfo).takeUnretainedValue()
            return hook.handleCGEvent(type: type, event: event)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: selfPtr
        ) else {
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return
        }

        let runLoop = CFRunLoopGetCurrent()

        stateCondition.lock()
        guard lifecycleState == .starting(generation: myGen) else {
            stateCondition.unlock()
            CFMachPortInvalidate(port)
            return
        }

        CFRunLoopAddSource(runLoop, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        guard CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port) else {
            stateCondition.unlock()
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(port)
            return
        }
        self.machPort = port
        self.tapRunLoop = runLoop
        self.lifecycleState = .running(generation: myGen)
        stateCondition.broadcast()
        stateCondition.unlock()

        CFRunLoopRun()

        CFRunLoopRemoveSource(runLoop, source, .commonModes)
        CFMachPortInvalidate(port)
    }

    internal func completeRunTapThread(generation myGen: UInt64) {
        var terminatedCallback: (@Sendable () -> Void)?
        stateCondition.lock()
        let exitedWhileRunning = (lifecycleState == .running(generation: myGen))
        if lifecycleState == .starting(generation: myGen)
            || lifecycleState == .running(generation: myGen)
            || lifecycleState == .stopping(generation: myGen) {
            self.machPort = nil
            self.tapRunLoop = nil
            self.tapThread = nil
            self.lifecycleState = .stopped
            if exitedWhileRunning {
                terminatedCallback = _onTapTerminated
            }
            stateCondition.broadcast()
        }
        stateCondition.unlock()
        if let terminatedCallback {
            recoveryCallbackQueue.async {
                terminatedCallback()
            }
        }
    }

    public func stop() {
        stateCondition.lock()
        while true {
            switch lifecycleState {
            case .stopped:
                stateCondition.unlock()
                return

            case let .starting(gen), let .running(gen):
                lifecycleState = .stopping(generation: gen)
                let port = machPort
                let runLoop = tapRunLoop
                stateCondition.broadcast()
                stateCondition.unlock()

                if let port {
                    CGEvent.tapEnable(tap: port, enable: false)
                    CFMachPortInvalidate(port)
                }
                if let runLoop {
                    CFRunLoopStop(runLoop)
                }

                stateCondition.lock()
                let deadline = Date(timeIntervalSinceNow: 2.0)
                while lifecycleState == .stopping(generation: gen) {
                    if !stateCondition.wait(until: deadline) {
                        break
                    }
                }
                stateCondition.unlock()
                return

            case let .stopping(gen):
                let deadline = Date(timeIntervalSinceNow: 2.0)
                while lifecycleState == .stopping(generation: gen) {
                    if !stateCondition.wait(until: deadline) {
                        break
                    }
                }
                continue
            }
        }
    }

    internal func handleTapDisabled(
        type: CGEventType,
        timestampNanos: UInt64,
        reenablePort: (CFMachPort?) -> Bool,
        invalidateAndStop: (CFMachPort?, CFRunLoop?) -> Void
    ) -> Bool {
        stateCondition.lock()
        let runningGen: UInt64?
        let port: CFMachPort?
        let loop: CFRunLoop?
        if case let .running(gen) = lifecycleState {
            runningGen = gen
            port = machPort
            loop = tapRunLoop
        } else {
            runningGen = nil
            port = nil
            loop = nil
        }
        stateCondition.unlock()

        guard let gen = runningGen else {
            return false
        }

        let reenabled = reenablePort(port)

        stateCondition.lock()
        let stillRunning = (lifecycleState == .running(generation: gen))
        stateCondition.unlock()
        guard stillRunning else {
            return false
        }

        if !reenabled {
            invalidateSecureProbeCache()
            hotkeyRegistry.cancelPushToTalkIfActive()
            let drained = recoveryCoordinator.drainAndReset()
            wakeSignal.enqueue(.tapReset)
            if !drained.isEmpty {
                wakeSignal.enqueue(.replayEvents(drained, resetBufferFirst: true))
            }
            invalidateAndStop(port, loop)
            return false
        }

        _ = processTapCGEvent(
            type: type,
            keyCode: 0,
            flags: [],
            isRepeat: false,
            userData: 0,
            timestampNanos: timestampNanos
        )
        return true
    }

    internal func setRunningStateForTesting(generation: UInt64) {
        stateCondition.lock()
        lifecycleGeneration = generation
        lifecycleState = .running(generation: generation)
        stateCondition.unlock()
    }

    internal func setStoppingStateForTesting(generation: UInt64) {
        stateCondition.lock()
        lifecycleGeneration = generation
        lifecycleState = .stopping(generation: generation)
        stateCondition.unlock()
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            _ = handleTapDisabled(
                type: type,
                timestampNanos: UInt64(event.timestamp),
                reenablePort: { port in
                    guard let port else { return false }
                    CGEvent.tapEnable(tap: port, enable: true)
                    return CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
                },
                invalidateAndStop: { port, loop in
                    if let port {
                        CFMachPortInvalidate(port)
                    }
                    if let loop {
                        CFRunLoopStop(loop)
                    }
                }
            )
            return Unmanaged.passUnretained(event)
        }

        let userData = event.getIntegerValueField(.eventSourceUserData)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))

        let action = processTapCGEvent(
            type: type,
            keyCode: keyCode,
            flags: event.flags,
            isRepeat: isRepeat,
            userData: userData,
            timestampNanos: UInt64(event.timestamp)
        )

        switch action {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .consume:
            return nil
        }
    }

    public func processTapCGEvent(
        type: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        isRepeat: Bool,
        userData: Int64,
        timestampNanos: UInt64 = 0
    ) -> TapEventAction {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            invalidateSecureProbeCache()
            hotkeyRegistry.cancelPushToTalkIfActive()
            let drained = recoveryCoordinator.drainAndReset()
            wakeSignal.enqueue(.tapReset)
            if !drained.isEmpty {
                wakeSignal.enqueue(.replayEvents(drained, resetBufferFirst: true))
            }
            let cb = onTapDisabledRecovered
            if let cb {
                recoveryCallbackQueue.async {
                    cb()
                }
            }
            return .passThrough
        }

        if userData == eventTag || SyntheticEventTag.isTidalTypeEvent(userData) {
            if userData == eventTag && type == .keyDown {
                let completion = recoveryCoordinator.acknowledgeSyntheticEvent()
                switch completion {
                case .none:
                    break
                case let .completed(_, buffered):
                    if !buffered.isEmpty {
                        wakeSignal.enqueue(.replayEvents(buffered, resetBufferFirst: false))
                    }
                case let .timedOut(buffered):
                    wakeSignal.enqueue(.replayEvents(buffered, resetBufferFirst: true))
                }
            } else if userData == SyntheticEventTag.recoveryReplay && type == .keyDown {
                recoveryCoordinator.acknowledgeReplayEvent()
            }
            return .passThrough
        }

        let shouldInvalidateAfterEvent = Self.isFocusNavigatingKeyDown(
            type: type,
            keyCode: keyCode,
            flags: flags
        )

        if type == .keyDown || type == .keyUp || type == .flagsChanged {
            let disposition = hotkeyRegistry.processTapEvent(
                type: type,
                keyCode: keyCode,
                flags: flags,
                isARepeat: isRepeat
            )
            if disposition == .consume {
                if shouldInvalidateAfterEvent {
                    invalidateSecureProbeCache()
                }
                return .consume
            }
            if hotkeyRegistry.isCarbonRegisteredHotkey(type: type, keyCode: keyCode, flags: flags) {
                if shouldInvalidateAfterEvent {
                    invalidateSecureProbeCache()
                }
                return .passThrough
            }
        }

        if type == .keyUp || type == .flagsChanged {
            return .passThrough
        }

        guard let kind = Self.mapEventKind(type) else {
            return .passThrough
        }

        // .headInsertEventTap fires mouse-down before the target app updates focus;
        // invalidate the TTL cache here without probing pre-click focus so the next keyDown probes fresh.
        if type == .leftMouseDown || type == .rightMouseDown {
            hotkeyRegistry.reconcileActivePushToTalkState(cancelPendingIfAny: true)
            invalidateSecureProbeCache()
        } else if isSecureInputActiveFastOnTap() {
            let drained = recoveryCoordinator.drainAndReset()
            if !drained.isEmpty {
                wakeSignal.enqueue(.replayEvents(drained, resetBufferFirst: true))
            }
            wakeSignal.enqueue(.tapReset)
            if shouldInvalidateAfterEvent {
                invalidateSecureProbeCache()
            }
            return .passThrough
        }

        let rawEvent = RawKeyEvent(
            kind: kind,
            keyCode: keyCode,
            modifiers: KeyModifiers(cgEventFlags: flags),
            isRepeat: isRepeat,
            timestampNanos: timestampNanos
        )

        let decision = recoveryCoordinator.evaluateTapEvent(rawEvent)
        if let drained = decision.drainedEvents, !drained.isEmpty {
            wakeSignal.enqueue(.replayEvents(drained, resetBufferFirst: decision.resetBufferFirst))
        }
        if decision.shouldBuffer {
            if shouldInvalidateAfterEvent {
                invalidateSecureProbeCache()
            }
            return .consume
        }

        wakeSignal.enqueue(.keyEvent(rawEvent, sequence: decision.eventSequence))
        if shouldInvalidateAfterEvent {
            invalidateSecureProbeCache()
        }
        return .passThrough
    }

    private func invalidateSecureProbeCache() {
        secureCacheLock.lock()
        _lastSecureProbeInstant = nil
        _inFlightSecureProbe = nil
        _secureProbeGeneration &+= 1
        secureCacheLock.unlock()
    }

    private static func isFocusNavigatingKeyDown(
        type: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags
    ) -> Bool {
        guard type == .keyDown else { return false }
        if flags.contains(.maskCommand) {
            return true
        }
        switch Int(keyCode) {
        case kVK_Tab, kVK_Return, kVK_ANSI_KeypadEnter, kVK_Escape:
            return true
        default:
            return false
        }
    }

    private func isSecureInputActiveFastOnTap() -> Bool {
        if let fast = secureInputChecker.isFastInProcessSecureInputActive() {
            let now = ContinuousClock.now
            secureCacheLock.lock()
            _cachedSecureInputActive = fast
            _hasCompletedSecureProbe = true
            _lastSecureProbeInstant = now
            secureCacheLock.unlock()
            return fast
        }

        let now = ContinuousClock.now
        let probeToWait: SecureProbeState?
        let probeToDispatch: SecureProbeState?
        let probeGeneration: UInt64

        secureCacheLock.lock()
        let isFresh = _hasCompletedSecureProbe
            && _lastSecureProbeInstant.map { (now - $0) < Self.secureCacheTTL } == true
        if isFresh {
            let cached = _cachedSecureInputActive
            secureCacheLock.unlock()
            return cached
        }

        probeGeneration = _secureProbeGeneration
        if let existing = _inFlightSecureProbe {
            existing.hasActiveWaiter = true
            probeToWait = existing
            probeToDispatch = nil
        } else {
            let created = SecureProbeState(hasActiveWaiter: true)
            _inFlightSecureProbe = created
            probeToWait = created
            probeToDispatch = created
        }
        secureCacheLock.unlock()

        if let probeToDispatch {
            dispatchSecureInputProbe(probeToDispatch, generation: probeGeneration)
        }
        if let probeToWait {
            // Wait outside secureCacheLock and stateCondition with a bounded micro-budget.
            _ = probeToWait.group.wait(timeout: .now() + secureProbeMicroBudget)
        }

        secureCacheLock.lock()
        probeToWait?.hasActiveWaiter = false
        let cached: Bool
        if !_hasCompletedSecureProbe || _lastSecureProbeInstant == nil {
            cached = true
        } else {
            cached = _cachedSecureInputActive
        }
        secureCacheLock.unlock()
        return cached
    }

    private func scheduleSecureInputProbeIfNeeded() {
        let probeToDispatch: SecureProbeState?
        let probeGeneration: UInt64
        secureCacheLock.lock()
        probeGeneration = _secureProbeGeneration
        if _inFlightSecureProbe == nil {
            let created = SecureProbeState(hasActiveWaiter: false)
            _inFlightSecureProbe = created
            probeToDispatch = created
        } else {
            probeToDispatch = nil
        }
        secureCacheLock.unlock()

        if let probeToDispatch {
            dispatchSecureInputProbe(probeToDispatch, generation: probeGeneration)
        }
    }

    private func dispatchSecureInputProbe(_ probe: SecureProbeState, generation probeGeneration: UInt64) {
        let checker = secureInputChecker
        secureProbeQueue.async { [weak self] in
            defer { probe.group.leave() }
            let active = checker.isSecureInputActive()
            guard let self else { return }

            let now = ContinuousClock.now
            self.secureCacheLock.lock()
            if self._inFlightSecureProbe === probe {
                self._inFlightSecureProbe = nil
            }
            guard self._secureProbeGeneration == probeGeneration else {
                self.secureCacheLock.unlock()
                return
            }
            let transitionedToSecure = (!self._cachedSecureInputActive && active)
            self._cachedSecureInputActive = active
            self._hasCompletedSecureProbe = true
            self._lastSecureProbeInstant = now
            let waiterActive = probe.hasActiveWaiter
            self.secureCacheLock.unlock()

            if transitionedToSecure && !waiterActive {
                let drained = self.recoveryCoordinator.drainAndReset()
                if !drained.isEmpty {
                    self.wakeSignal.enqueue(.replayEvents(drained, resetBufferFirst: true))
                }
                self.wakeSignal.enqueue(.tapReset)
            }
        }
    }

    private static func mapEventKind(_ type: CGEventType) -> KeyEventKind? {
        switch type {
        case .keyDown:
            return .keyDown
        case .keyUp:
            return .keyUp
        case .flagsChanged:
            return .flagsChanged
        case .leftMouseDown:
            return .leftMouseDown
        case .rightMouseDown:
            return .rightMouseDown
        default:
            return nil
        }
    }
}
