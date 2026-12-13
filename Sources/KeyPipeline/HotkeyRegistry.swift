import Carbon
import CoreGraphics
import Foundation

public enum HotkeyAction: String, Codable, CaseIterable, Hashable, Sendable {
    case cycleMode
    case manualConvert
    case undoLastCorrection
    case pushToTalk
}

public struct HotkeyModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let command  = HotkeyModifiers(rawValue: 1 << 0)
    public static let option   = HotkeyModifiers(rawValue: 1 << 1)
    public static let control  = HotkeyModifiers(rawValue: 1 << 2)
    public static let shift    = HotkeyModifiers(rawValue: 1 << 3)
    public static let function = HotkeyModifiers(rawValue: 1 << 4)

    public init(cgEventFlags: CGEventFlags) {
        var result: HotkeyModifiers = []
        if cgEventFlags.contains(.maskCommand) {
            result.insert(.command)
        }
        if cgEventFlags.contains(.maskAlternate) {
            result.insert(.option)
        }
        if cgEventFlags.contains(.maskControl) {
            result.insert(.control)
        }
        if cgEventFlags.contains(.maskShift) {
            result.insert(.shift)
        }
        if cgEventFlags.contains(.maskSecondaryFn) {
            result.insert(.function)
        }
        self = result
    }

    public var carbonModifierFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.command) {
            flags |= UInt32(cmdKey)
        }
        if contains(.option) {
            flags |= UInt32(optionKey)
        }
        if contains(.control) {
            flags |= UInt32(controlKey)
        }
        if contains(.shift) {
            flags |= UInt32(shiftKey)
        }
        return flags
    }
}

public struct HotkeyBinding: Codable, Equatable, Sendable {
    public var keyCode: UInt16?
    public var modifiers: HotkeyModifiers
    public var isModifierOnly: Bool

    public init(
        keyCode: UInt16?,
        modifiers: HotkeyModifiers,
        isModifierOnly: Bool = false
    ) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.isModifierOnly = isModifierOnly
    }

    public static let defaultCycleMode = HotkeyBinding(
        keyCode: 42, // kVK_ANSI_Backslash (default: Ctrl+Opt+\)
        modifiers: [.control, .option],
        isModifierOnly: false
    )

    public static let defaultManualConvert = HotkeyBinding(
        keyCode: 51, // kVK_Delete (default: Shift+Delete)
        modifiers: [.shift],
        isModifierOnly: false
    )

    public static let defaultUndoLastCorrection = HotkeyBinding(
        keyCode: 6, // kVK_ANSI_Z
        modifiers: [.control, .option],
        isModifierOnly: false
    )

    public static let legacyDefaultPushToTalk = HotkeyBinding(
        keyCode: 49, // kVK_Space
        modifiers: [.option],
        isModifierOnly: false
    )

    public static let defaultPushToTalk = HotkeyBinding(
        keyCode: 61, // kVK_RightOption
        modifiers: [.option],
        isModifierOnly: true
    )

    public static let allModifierKeyCodes: [UInt16] = [
        61, // kVK_RightOption
        58, // kVK_Option (Left Option)
        54, // kVK_RightCommand
        55, // kVK_Command (Left Command)
        62, // kVK_RightControl
        59, // kVK_Control (Left Control)
        60, // kVK_RightShift
        56, // kVK_Shift (Left Shift)
        63, // kVK_Function
    ]

    public static func modifierFlag(forModifierKeyCode keyCode: UInt16) -> HotkeyModifiers? {
        switch keyCode {
        case 54, 55:
            return .command
        case 56, 60:
            return .shift
        case 58, 61:
            return .option
        case 59, 62:
            return .control
        case 63:
            return .function
        default:
            return nil
        }
    }

    public static func isModifierKeyCode(_ keyCode: UInt16) -> Bool {
        modifierFlag(forModifierKeyCode: keyCode) != nil
    }

    public static func defaultModifierKeyCode(for modifier: HotkeyModifiers) -> UInt16? {
        switch modifier {
        case [.option]:
            return 61
        case [.command]:
            return 54
        case [.control]:
            return 62
        case [.shift]:
            return 60
        case [.function]:
            return 63
        default:
            return nil
        }
    }

    public static func modifierKeyCodes(for modifiers: HotkeyModifiers) -> [UInt16] {
        allModifierKeyCodes.filter { keyCode in
            guard let flag = modifierFlag(forModifierKeyCode: keyCode) else { return false }
            return modifiers.contains(flag)
        }
    }

    public static func modifierKeyDisplayName(for keyCode: UInt16) -> String? {
        switch keyCode {
        case 61:
            return "Right Option"
        case 58:
            return "Left Option"
        case 54:
            return "Right Command"
        case 55:
            return "Left Command"
        case 62:
            return "Right Control"
        case 59:
            return "Left Control"
        case 60:
            return "Right Shift"
        case 56:
            return "Left Shift"
        case 63:
            return "Fn"
        default:
            return nil
        }
    }

    public static var defaultBindings: [HotkeyAction: HotkeyBinding] {
        [
            .cycleMode: .defaultCycleMode,
            .manualConvert: .defaultManualConvert,
            .undoLastCorrection: .defaultUndoLastCorrection,
            .pushToTalk: .defaultPushToTalk,
        ]
    }
}

public enum TapHotkeyDisposition: Equatable, Sendable {
    case passThrough
    case consume
}

public protocol ModifierKeyStateChecking: Sendable {
    func isKeyPressed(keyCode: UInt16) -> Bool?
    func isKeyPressed(keyCode: UInt16, eventFlags: CGEventFlags) -> Bool?
}

public extension ModifierKeyStateChecking {
    func isKeyPressed(keyCode: UInt16, eventFlags: CGEventFlags) -> Bool? {
        if let devicePressed = SystemModifierKeyStateChecker.explicitDeviceKeyPressed(
            keyCode: keyCode,
            in: eventFlags
        ) {
            return devicePressed
        }
        return isKeyPressed(keyCode: keyCode)
    }
}

public struct SystemModifierKeyStateChecker: ModifierKeyStateChecking {
    private struct ModifierMaskSpec {
        let aggregateFlag: CGEventFlags
        let deviceMask: UInt64
        let pairDeviceMask: UInt64
    }

    // Verified from <IOKit/hidsystem/IOLLEvent.h> NX_DEVICE*KEYMASK constants.
    private static func maskSpec(for keyCode: UInt16) -> ModifierMaskSpec? {
        switch keyCode {
        case 59: // kVK_Control (Left Control) - NX_DEVICELCTLKEYMASK
            return ModifierMaskSpec(aggregateFlag: .maskControl, deviceMask: 0x0000_0001, pairDeviceMask: 0x0000_2001)
        case 62: // kVK_RightControl (Right Control) - NX_DEVICERCTLKEYMASK
            return ModifierMaskSpec(aggregateFlag: .maskControl, deviceMask: 0x0000_2000, pairDeviceMask: 0x0000_2001)
        case 56: // kVK_Shift (Left Shift) - NX_DEVICELSHIFTKEYMASK
            return ModifierMaskSpec(aggregateFlag: .maskShift, deviceMask: 0x0000_0002, pairDeviceMask: 0x0000_0006)
        case 60: // kVK_RightShift (Right Shift) - NX_DEVICERSHIFTKEYMASK
            return ModifierMaskSpec(aggregateFlag: .maskShift, deviceMask: 0x0000_0004, pairDeviceMask: 0x0000_0006)
        case 55: // kVK_Command (Left Command) - NX_DEVICELCMDKEYMASK
            return ModifierMaskSpec(aggregateFlag: .maskCommand, deviceMask: 0x0000_0008, pairDeviceMask: 0x0000_0018)
        case 54: // kVK_RightCommand (Right Command) - NX_DEVICERCMDKEYMASK
            return ModifierMaskSpec(aggregateFlag: .maskCommand, deviceMask: 0x0000_0010, pairDeviceMask: 0x0000_0018)
        case 58: // kVK_Option (Left Option) - NX_DEVICELALTKEYMASK
            return ModifierMaskSpec(aggregateFlag: .maskAlternate, deviceMask: 0x0000_0020, pairDeviceMask: 0x0000_0060)
        case 61: // kVK_RightOption (Right Option) - NX_DEVICERALTKEYMASK
            return ModifierMaskSpec(aggregateFlag: .maskAlternate, deviceMask: 0x0000_0040, pairDeviceMask: 0x0000_0060)
        case 63: // kVK_Function (Fn) - NX_SECONDARYFNMASK (no side-specific bit)
            return ModifierMaskSpec(aggregateFlag: .maskSecondaryFn, deviceMask: 0, pairDeviceMask: 0)
        default:
            return nil
        }
    }

    public init() {}

    /// Evaluates side-specific modifier state from a CGEventFlags value (e.g., HID flagsState).
    /// Returns nil for non-modifier keyCodes.
    public static func modifierKeyPressed(keyCode: UInt16, in flags: CGEventFlags) -> Bool? {
        guard let spec = maskSpec(for: keyCode) else {
            return nil
        }
        guard flags.contains(spec.aggregateFlag) else {
            return false
        }
        if spec.pairDeviceMask != 0, (flags.rawValue & spec.pairDeviceMask) != 0 {
            return (flags.rawValue & spec.deviceMask) != 0
        }
        return true
    }

    /// Evaluates explicit hardware device-side bits when present on an event.
    /// Returns nil if the key is not a paired modifier or if device-side bits are absent.
    internal static func explicitDeviceKeyPressed(keyCode: UInt16, in flags: CGEventFlags) -> Bool? {
        guard let spec = maskSpec(for: keyCode) else {
            return nil
        }
        guard flags.contains(spec.aggregateFlag) else {
            return false
        }
        if spec.pairDeviceMask != 0, (flags.rawValue & spec.pairDeviceMask) != 0 {
            return (flags.rawValue & spec.deviceMask) != 0
        }
        return nil
    }

    /// Used by .flagsChanged event-tap handling so .headInsertEventTap never reads stale hidSystemState.
    /// Returns nil if aggregate modifier is set without device bits (caller falls back to pressedModifierKeyCodes).
    public static func tapEventModifierKeyPressed(keyCode: UInt16, in flags: CGEventFlags) -> Bool? {
        guard let spec = maskSpec(for: keyCode) else {
            return nil
        }
        guard flags.contains(spec.aggregateFlag) else {
            return false
        }
        if spec.pairDeviceMask == 0 {
            return true
        }
        if (flags.rawValue & spec.pairDeviceMask) != 0 {
            return (flags.rawValue & spec.deviceMask) != 0
        }
        return nil
    }

    public func isKeyPressed(keyCode: UInt16) -> Bool? {
        if let modState = Self.modifierKeyPressed(
            keyCode: keyCode,
            in: CGEventSource.flagsState(.hidSystemState)
        ) {
            return modState
        }
        return CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode))
    }

    public func isKeyPressed(keyCode: UInt16, eventFlags: CGEventFlags) -> Bool? {
        Self.tapEventModifierKeyPressed(keyCode: keyCode, in: eventFlags)
    }
}

public protocol CarbonHotKeyBackend: Sendable {
    func installHandler(_ handler: @escaping @Sendable (UInt32, Bool) -> Void) -> AnyObject?
    func registerHotKey(id: UInt32, keyCode: UInt32, carbonModifiers: UInt32) -> AnyObject?
    func unregisterHotKey(_ token: AnyObject)
    func removeHandler(_ token: AnyObject)
}

private final class CarbonEventHandlerToken: @unchecked Sendable {
    var handlerRef: EventHandlerRef?
    let handler: @Sendable (UInt32, Bool) -> Void

    init(handler: @escaping @Sendable (UInt32, Bool) -> Void) {
        self.handler = handler
    }
}

private final class CarbonHotKeyRefToken: @unchecked Sendable {
    var hotKeyRef: EventHotKeyRef?

    init(hotKeyRef: EventHotKeyRef?) {
        self.hotKeyRef = hotKeyRef
    }
}

public final class SystemCarbonHotKeyBackend: CarbonHotKeyBackend, @unchecked Sendable {
    private static let signature: OSType = 0x54444C54 // 'TDLT'

    public init() {}

    public func installHandler(_ handler: @escaping @Sendable (UInt32, Bool) -> Void) -> AnyObject? {
        let token: CarbonEventHandlerToken? = runOnMainSync {
            let token = CarbonEventHandlerToken(handler: handler)
            let userData = Unmanaged.passRetained(token).toOpaque()
            var eventTypes = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
            ]

            let upp: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
                guard let eventRef, let userData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == SystemCarbonHotKeyBackend.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let kind = GetEventKind(eventRef)
                let isPressed = (kind == UInt32(kEventHotKeyPressed))
                let box = Unmanaged<CarbonEventHandlerToken>.fromOpaque(userData).takeUnretainedValue()
                box.handler(hotKeyID.id, isPressed)
                return noErr
            }

            var handlerRef: EventHandlerRef?
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                upp,
                eventTypes.count,
                &eventTypes,
                userData,
                &handlerRef
            )
            guard status == noErr, let handlerRef else {
                Unmanaged.passUnretained(token).release()
                return nil
            }
            token.handlerRef = handlerRef
            return token
        }
        return token
    }

    public func registerHotKey(id: UInt32, keyCode: UInt32, carbonModifiers: UInt32) -> AnyObject? {
        let token: CarbonHotKeyRefToken? = runOnMainSync {
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                keyCode,
                carbonModifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            guard status == noErr, let ref else {
                return nil
            }
            return CarbonHotKeyRefToken(hotKeyRef: ref)
        }
        return token
    }

    public func unregisterHotKey(_ token: AnyObject) {
        guard let box = token as? CarbonHotKeyRefToken else { return }
        runOnMainSync {
            if let ref = box.hotKeyRef {
                UnregisterEventHotKey(ref)
                box.hotKeyRef = nil
            }
        }
    }

    public func removeHandler(_ token: AnyObject) {
        guard let box = token as? CarbonEventHandlerToken else { return }
        runOnMainSync {
            if let ref = box.handlerRef {
                RemoveEventHandler(ref)
                box.handlerRef = nil
                Unmanaged.passUnretained(box).release()
            }
        }
    }

    private func runOnMainSync<T: Sendable>(_ work: @Sendable () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync {
            work()
        }
    }
}

public final class HotkeyRegistry: @unchecked Sendable {
    public static let defaultModifierHoldThreshold: Duration = .milliseconds(150)

    private static let escapeKeyCode: UInt16 = 53
    private static let defaultSessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
    private static let watchdogInterval: DispatchTimeInterval = .milliseconds(100)

    private let lock = NSLock()
    private let carbonBackend: (any CarbonHotKeyBackend)?
    private let modifierKeyStateChecker: (any ModifierKeyStateChecking)?
    private let modifierHoldThreshold: Duration
    private let callbackQueue = DispatchQueue(label: "com.tidaltype.hotkey-callbacks", qos: .userInteractive)

    private var bindings: [HotkeyAction: HotkeyBinding]
    private var handlerToken: AnyObject?
    private var hotKeyTokens: [UInt32: AnyObject] = [:]
    private var registeredActionsByID: [UInt32: HotkeyAction] = [:]
    private var activeSessions: Set<UUID> = []
    private var isPushToTalkActive = false
    private var pressedModifierKeyCodes: Set<UInt16> = []
    private var pendingModifierHold: (keyCode: UInt16?, epoch: UInt64)?
    private var pttEpoch: UInt64 = 0
    private var suppressedModifierUntilRelease = false
    private var _isRecordingHotkey = false
    private var pttWatchdogTimer: DispatchSourceTimer?
    private var pendingTapReleaseAction: (action: HotkeyAction, keyCode: UInt16)?

    private var _onCycleMode: (@Sendable () -> Void)?
    private var _onManualConvert: (@Sendable () -> Void)?
    private var _onUndoLastCorrection: (@Sendable () -> Void)?
    private var _onPushToTalkDown: (@Sendable () -> Void)?
    private var _onPushToTalkUp: (@Sendable () -> Void)?
    private var _onPushToTalkCancel: (@Sendable () -> Void)?

    public var onCycleMode: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onCycleMode }
        set { lock.lock(); _onCycleMode = newValue; lock.unlock() }
    }
    public var onManualConvert: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onManualConvert }
        set { lock.lock(); _onManualConvert = newValue; lock.unlock() }
    }
    public var onUndoLastCorrection: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onUndoLastCorrection }
        set { lock.lock(); _onUndoLastCorrection = newValue; lock.unlock() }
    }
    public var onPushToTalkDown: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onPushToTalkDown }
        set { lock.lock(); _onPushToTalkDown = newValue; lock.unlock() }
    }
    public var onPushToTalkUp: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onPushToTalkUp }
        set { lock.lock(); _onPushToTalkUp = newValue; lock.unlock() }
    }
    public var onPushToTalkCancel: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onPushToTalkCancel }
        set { lock.lock(); _onPushToTalkCancel = newValue; lock.unlock() }
    }

    public convenience init(
        bindings: [HotkeyAction: HotkeyBinding] = HotkeyBinding.defaultBindings,
        carbonBackend: (any CarbonHotKeyBackend)? = SystemCarbonHotKeyBackend(),
        modifierKeyStateChecker: (any ModifierKeyStateChecking)? = nil
    ) {
        self.init(
            bindings: bindings,
            carbonBackend: carbonBackend,
            modifierKeyStateChecker: modifierKeyStateChecker,
            modifierHoldThreshold: .zero
        )
    }

    public init(
        bindings: [HotkeyAction: HotkeyBinding] = HotkeyBinding.defaultBindings,
        carbonBackend: (any CarbonHotKeyBackend)? = SystemCarbonHotKeyBackend(),
        modifierKeyStateChecker: (any ModifierKeyStateChecking)? = nil,
        modifierHoldThreshold: Duration
    ) {
        self.bindings = bindings
        self.carbonBackend = carbonBackend
        self.modifierKeyStateChecker = modifierKeyStateChecker
        self.modifierHoldThreshold = modifierHoldThreshold
    }

    deinit {
        stop()
    }

    public var isCarbonRegistered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !hotKeyTokens.isEmpty
    }

    public var pushToTalkActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isPushToTalkActive
    }

    public var isRecordingHotkey: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRecordingHotkey
    }

    public func binding(for action: HotkeyAction) -> HotkeyBinding? {
        lock.lock()
        defer { lock.unlock() }
        return bindings[action]
    }

    public func setBinding(_ binding: HotkeyBinding, for action: HotkeyAction) {
        var cancelCallback: (@Sendable () -> Void)?
        var tokensToUnregister: [AnyObject] = []
        var handlerToRemove: AnyObject?
        var shouldReRegister = false

        lock.lock()
        bindings[action] = binding
        if action == .pushToTalk {
            let wasPTTActive = isPushToTalkActive
            isPushToTalkActive = false
            pendingModifierHold = nil
            pressedModifierKeyCodes.removeAll()
            suppressedModifierUntilRelease = false
            pttEpoch &+= 1
            disarmWatchdogLocked()
            if wasPTTActive {
                cancelCallback = _onPushToTalkCancel ?? _onPushToTalkUp
            }
        } else {
            pendingTapReleaseAction = nil
            let hasSessions = !activeSessions.isEmpty
            if (handlerToken != nil || hasSessions) && !_isRecordingHotkey && carbonBackend != nil {
                tokensToUnregister = Array(hotKeyTokens.values)
                handlerToRemove = handlerToken
                hotKeyTokens.removeAll()
                registeredActionsByID.removeAll()
                handlerToken = nil
                shouldReRegister = hasSessions
            }
        }
        lock.unlock()

        if let cancelCallback {
            callbackQueue.async {
                cancelCallback()
            }
        }
        if let carbonBackend {
            for token in tokensToUnregister {
                carbonBackend.unregisterHotKey(token)
            }
            if let handlerToRemove {
                carbonBackend.removeHandler(handlerToRemove)
            }
        }
        if shouldReRegister {
            registerCarbonHotKeysIfActive()
        }
    }

    public func setRecordingHotkey(_ recording: Bool) {
        var tokensToUnregister: [AnyObject] = []
        var handlerToRemove: AnyObject?
        var cancelCallback: (@Sendable () -> Void)?
        var shouldReRegister = false

        lock.lock()
        if recording {
            _isRecordingHotkey = true
            let wasPTTActive = isPushToTalkActive
            isPushToTalkActive = false
            pendingModifierHold = nil
            pressedModifierKeyCodes.removeAll()
            pendingTapReleaseAction = nil
            suppressedModifierUntilRelease = false
            pttEpoch &+= 1
            disarmWatchdogLocked()
            if wasPTTActive {
                cancelCallback = _onPushToTalkCancel ?? _onPushToTalkUp
            }
            if handlerToken != nil || !hotKeyTokens.isEmpty {
                tokensToUnregister = Array(hotKeyTokens.values)
                handlerToRemove = handlerToken
                hotKeyTokens.removeAll()
                registeredActionsByID.removeAll()
                handlerToken = nil
            }
        } else {
            let wasRecording = _isRecordingHotkey
            _isRecordingHotkey = false
            shouldReRegister = (wasRecording || handlerToken == nil) && !activeSessions.isEmpty && carbonBackend != nil
        }
        lock.unlock()

        if let cancelCallback {
            callbackQueue.async {
                cancelCallback()
            }
        }
        if let carbonBackend {
            for token in tokensToUnregister {
                carbonBackend.unregisterHotKey(token)
            }
            if let handlerToRemove {
                carbonBackend.removeHandler(handlerToRemove)
            }
        }
        if shouldReRegister {
            registerCarbonHotKeysIfActive()
        }
    }

    public func start() {
        start(sessionID: Self.defaultSessionID)
    }

    internal func start(sessionID: UUID) {
        lock.lock()
        activeSessions.insert(sessionID)
        let canRegister = carbonBackend != nil && !_isRecordingHotkey && handlerToken == nil
        lock.unlock()
        if canRegister {
            registerCarbonHotKeysIfActive(requiringSessionID: sessionID)
        }
    }

    private func registerCarbonHotKeysIfActive(requiringSessionID: UUID? = nil) {
        lock.lock()
        guard let carbonBackend,
              !_isRecordingHotkey,
              handlerToken == nil,
              !activeSessions.isEmpty,
              requiringSessionID == nil || activeSessions.contains(requiringSessionID!) else {
            lock.unlock()
            return
        }
        let currentBindings = bindings
        lock.unlock()

        guard let newHandlerToken = carbonBackend.installHandler({ [weak self] id, isPressed in
            self?.handleCarbonHotKey(id: id, isPressed: isPressed)
        }) else {
            return
        }

        var tokens: [UInt32: AnyObject] = [:]
        var actionsByID: [UInt32: HotkeyAction] = [:]

        let carbonActions: [(UInt32, HotkeyAction)] = [
            (1, .cycleMode),
            (2, .manualConvert),
            (3, .undoLastCorrection),
        ]

        for (id, action) in carbonActions {
            guard let binding = currentBindings[action],
                  !binding.isModifierOnly,
                  let keyCode = binding.keyCode else {
                continue
            }
            if let token = carbonBackend.registerHotKey(
                id: id,
                keyCode: UInt32(keyCode),
                carbonModifiers: binding.modifiers.carbonModifierFlags
            ) {
                tokens[id] = token
                actionsByID[id] = action
            }
        }

        lock.lock()
        let sessionStillValid = requiringSessionID.map { activeSessions.contains($0) } ?? !activeSessions.isEmpty
        if sessionStillValid && !_isRecordingHotkey && handlerToken == nil {
            handlerToken = newHandlerToken
            hotKeyTokens = tokens
            registeredActionsByID = actionsByID
            lock.unlock()
        } else {
            lock.unlock()
            for token in tokens.values {
                carbonBackend.unregisterHotKey(token)
            }
            carbonBackend.removeHandler(newHandlerToken)
        }
    }

    public func stop() {
        lock.lock()
        activeSessions.removeAll()
        let tokens = Array(hotKeyTokens.values)
        let hToken = handlerToken
        let wasPTTActive = isPushToTalkActive
        let pttCancelCb = _onPushToTalkCancel
        let pttUpCb = _onPushToTalkUp
        hotKeyTokens.removeAll()
        registeredActionsByID.removeAll()
        handlerToken = nil
        isPushToTalkActive = false
        pendingModifierHold = nil
        pressedModifierKeyCodes.removeAll()
        suppressedModifierUntilRelease = false
        pttEpoch &+= 1
        disarmWatchdogLocked()
        pendingTapReleaseAction = nil
        lock.unlock()

        if wasPTTActive {
            callbackQueue.async {
                (pttCancelCb ?? pttUpCb)?()
            }
        }

        guard let carbonBackend else { return }
        for token in tokens {
            carbonBackend.unregisterHotKey(token)
        }
        if let hToken {
            carbonBackend.removeHandler(hToken)
        }
    }

    internal func stop(sessionID: UUID) {
        lock.lock()
        activeSessions.remove(sessionID)
        guard activeSessions.isEmpty else {
            lock.unlock()
            return
        }
        let tokens = Array(hotKeyTokens.values)
        let hToken = handlerToken
        let wasPTTActive = isPushToTalkActive
        let pttCancelCb = _onPushToTalkCancel
        let pttUpCb = _onPushToTalkUp
        hotKeyTokens.removeAll()
        registeredActionsByID.removeAll()
        handlerToken = nil
        isPushToTalkActive = false
        pendingModifierHold = nil
        pressedModifierKeyCodes.removeAll()
        suppressedModifierUntilRelease = false
        pttEpoch &+= 1
        disarmWatchdogLocked()
        pendingTapReleaseAction = nil
        lock.unlock()

        if wasPTTActive {
            callbackQueue.async {
                (pttCancelCb ?? pttUpCb)?()
            }
        }

        guard let carbonBackend else { return }
        for token in tokens {
            carbonBackend.unregisterHotKey(token)
        }
        if let hToken {
            carbonBackend.removeHandler(hToken)
        }
    }

    public func cancelPushToTalkIfActive() {
        lock.lock()
        let wasPTTActive = isPushToTalkActive
        let pttCancelCb = _onPushToTalkCancel
        let pttUpCb = _onPushToTalkUp
        isPushToTalkActive = false
        pendingModifierHold = nil
        pressedModifierKeyCodes.removeAll()
        suppressedModifierUntilRelease = false
        pttEpoch &+= 1
        disarmWatchdogLocked()
        pendingTapReleaseAction = nil
        lock.unlock()

        if wasPTTActive {
            callbackQueue.async {
                (pttCancelCb ?? pttUpCb)?()
            }
        }
    }

    private static func isSuppressedModifierStillPressed(
        ptt: HotkeyBinding,
        checker: any ModifierKeyStateChecking
    ) -> Bool {
        if let targetKeyCode = ptt.keyCode {
            if checker.isKeyPressed(keyCode: targetKeyCode) != false {
                return true
            }
            let codes = HotkeyBinding.modifierKeyCodes(for: ptt.modifiers)
            return codes.contains { $0 != targetKeyCode && checker.isKeyPressed(keyCode: $0) == true }
        }
        let codes = HotkeyBinding.modifierKeyCodes(for: ptt.modifiers)
        guard !codes.isEmpty else { return false }
        return codes.contains { checker.isKeyPressed(keyCode: $0) != false }
    }

    public func reconcileActivePushToTalkState(cancelPendingIfAny: Bool = false) {
        var fireUpCb: (@Sendable () -> Void)?
        lock.lock()
        if cancelPendingIfAny && pendingModifierHold != nil {
            pendingModifierHold = nil
            pressedModifierKeyCodes.removeAll()
            pttEpoch &+= 1
            if let ptt = bindings[.pushToTalk], ptt.isModifierOnly, let checker = modifierKeyStateChecker {
                if Self.isSuppressedModifierStillPressed(ptt: ptt, checker: checker) {
                    suppressedModifierUntilRelease = true
                    armWatchdogLocked()
                }
            } else {
                suppressedModifierUntilRelease = true
            }
        }

        if suppressedModifierUntilRelease,
           let ptt = bindings[.pushToTalk],
           ptt.isModifierOnly,
           let checker = modifierKeyStateChecker,
           !Self.isSuppressedModifierStillPressed(ptt: ptt, checker: checker) {
            suppressedModifierUntilRelease = false
        }

        if isPushToTalkActive,
           let ptt = bindings[.pushToTalk],
           let checker = modifierKeyStateChecker {
            let stillPressed: Bool
            if ptt.isModifierOnly {
                if let targetKeyCode = ptt.keyCode {
                    stillPressed = checker.isKeyPressed(keyCode: targetKeyCode) != false
                } else {
                    let individualFlags: [HotkeyModifiers] = [.command, .option, .control, .shift, .function]
                    var allFlagsPressed = true
                    for flag in individualFlags where ptt.modifiers.contains(flag) {
                        let flagCodes = HotkeyBinding.modifierKeyCodes(for: flag)
                        if !flagCodes.isEmpty {
                            let anyPressed = flagCodes.contains { checker.isKeyPressed(keyCode: $0) != false }
                            if !anyPressed {
                                allFlagsPressed = false
                                break
                            }
                        }
                    }
                    stillPressed = allFlagsPressed
                }
            } else if let pttKey = ptt.keyCode {
                stillPressed = checker.isKeyPressed(keyCode: pttKey) != false
            } else {
                stillPressed = true
            }

            if !stillPressed {
                isPushToTalkActive = false
                pendingModifierHold = nil
                pressedModifierKeyCodes.removeAll()
                pttEpoch &+= 1
                fireUpCb = _onPushToTalkUp
            }
        }

        if !isPushToTalkActive && !suppressedModifierUntilRelease {
            disarmWatchdogLocked()
        }
        lock.unlock()

        if let fireUpCb {
            callbackQueue.async {
                fireUpCb()
            }
        }
    }

    private func armWatchdogLocked() {
        disarmWatchdogLocked()
        guard modifierKeyStateChecker != nil, isPushToTalkActive || suppressedModifierUntilRelease else { return }
        let timer = DispatchSource.makeTimerSource(queue: callbackQueue)
        timer.schedule(deadline: .now() + Self.watchdogInterval, repeating: Self.watchdogInterval)
        timer.setEventHandler { [weak self] in
            self?.reconcileActivePushToTalkState()
        }
        pttWatchdogTimer = timer
        timer.resume()
    }

    private func disarmWatchdogLocked() {
        pttWatchdogTimer?.cancel()
        pttWatchdogTimer = nil
    }

    private func completePendingModifierHold(epoch: UInt64) {
        var pttDownCb: (@Sendable () -> Void)?
        lock.lock()
        guard !_isRecordingHotkey,
              let pending = pendingModifierHold,
              pending.epoch == epoch,
              !isPushToTalkActive,
              let ptt = bindings[.pushToTalk],
              ptt.isModifierOnly else {
            lock.unlock()
            return
        }
        if let checker = modifierKeyStateChecker {
            if let targetKeyCode = ptt.keyCode {
                if checker.isKeyPressed(keyCode: targetKeyCode) == false {
                    pendingModifierHold = nil
                    pressedModifierKeyCodes.removeAll()
                    pttEpoch &+= 1
                    lock.unlock()
                    return
                }
            } else if let pendingKeyCode = pending.keyCode {
                if checker.isKeyPressed(keyCode: pendingKeyCode) == false {
                    pendingModifierHold = nil
                    pressedModifierKeyCodes.removeAll()
                    pttEpoch &+= 1
                    lock.unlock()
                    return
                }
            }
        }
        pendingModifierHold = nil
        isPushToTalkActive = true
        armWatchdogLocked()
        pttDownCb = _onPushToTalkDown
        lock.unlock()

        pttDownCb?()
    }

    private static func dispatchTimeInterval(from duration: Duration) -> DispatchTimeInterval {
        let comps = duration.components
        let totalNanosDouble = Double(comps.seconds) * 1_000_000_000.0 + Double(comps.attoseconds) / 1_000_000_000.0
        let clampedNanos = max(0.0, min(totalNanosDouble, Double(Int.max)))
        return .nanoseconds(Int(clampedNanos))
    }

    @discardableResult
    public func processTapEvent(
        type: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        isARepeat: Bool
    ) -> TapHotkeyDisposition {
        let activeModifiers = HotkeyModifiers(cgEventFlags: flags)

        enum ActionToFire {
            case cycleMode
            case manualConvert
            case undoLastCorrection
            case pttDown
            case pttUp
            case pttCancel
        }

        var actionToFire: ActionToFire?
        var disposition: TapHotkeyDisposition = .passThrough

        lock.lock()
        if _isRecordingHotkey {
            lock.unlock()
            return .passThrough
        }

        if let ptt = bindings[.pushToTalk] {
            if ptt.isModifierOnly {
                if type == .flagsChanged {
                    let exactMods = activeModifiers == ptt.modifiers && !ptt.modifiers.isEmpty
                    let stillHoldsMods = activeModifiers.intersection(ptt.modifiers) == ptt.modifiers && !ptt.modifiers.isEmpty
                    if suppressedModifierUntilRelease {
                        if activeModifiers.intersection(ptt.modifiers).isEmpty {
                            suppressedModifierUntilRelease = false
                            if !isPushToTalkActive {
                                disarmWatchdogLocked()
                            }
                        }
                    } else if !isPushToTalkActive {
                        if let pending = pendingModifierHold {
                            let hwPressed = modifierKeyStateChecker?.isKeyPressed(keyCode: keyCode, eventFlags: flags)
                            let releasedPendingKey = pending.keyCode.map { $0 == keyCode } ?? false
                            if !exactMods || !stillHoldsMods || (releasedPendingKey && (hwPressed == false || (hwPressed == nil && pressedModifierKeyCodes.contains(keyCode)))) {
                                pendingModifierHold = nil
                                pressedModifierKeyCodes.removeAll()
                                pttEpoch &+= 1
                                if stillHoldsMods {
                                    suppressedModifierUntilRelease = true
                                    armWatchdogLocked()
                                }
                            }
                        } else if let targetKeyCode = ptt.keyCode {
                            if keyCode == targetKeyCode && exactMods {
                                let hwPressed = modifierKeyStateChecker?.isKeyPressed(keyCode: keyCode, eventFlags: flags)
                                if hwPressed != false {
                                    pressedModifierKeyCodes.insert(keyCode)
                                    if modifierHoldThreshold <= .zero {
                                        isPushToTalkActive = true
                                        armWatchdogLocked()
                                        actionToFire = .pttDown
                                    } else {
                                        pttEpoch &+= 1
                                        let epoch = pttEpoch
                                        pendingModifierHold = (keyCode: keyCode, epoch: epoch)
                                        let delay = Self.dispatchTimeInterval(from: modifierHoldThreshold)
                                        callbackQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                                            self?.completePendingModifierHold(epoch: epoch)
                                        }
                                    }
                                }
                            }
                        } else if exactMods {
                            let hwPressed = modifierKeyStateChecker?.isKeyPressed(keyCode: keyCode, eventFlags: flags)
                            if hwPressed != false {
                                pressedModifierKeyCodes.insert(keyCode)
                                if modifierHoldThreshold <= .zero {
                                    isPushToTalkActive = true
                                    armWatchdogLocked()
                                    actionToFire = .pttDown
                                } else {
                                    pttEpoch &+= 1
                                    let epoch = pttEpoch
                                    pendingModifierHold = (keyCode: keyCode, epoch: epoch)
                                    let delay = Self.dispatchTimeInterval(from: modifierHoldThreshold)
                                    callbackQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                                        self?.completePendingModifierHold(epoch: epoch)
                                    }
                                }
                            }
                        }
                    } else {
                        if !stillHoldsMods {
                            isPushToTalkActive = false
                            pendingModifierHold = nil
                            pressedModifierKeyCodes.removeAll()
                            pttEpoch &+= 1
                            disarmWatchdogLocked()
                            actionToFire = .pttUp
                        } else if let targetKeyCode = ptt.keyCode, keyCode == targetKeyCode {
                            let hwPressed = modifierKeyStateChecker?.isKeyPressed(keyCode: keyCode, eventFlags: flags)
                            if hwPressed == false || (hwPressed == nil && pressedModifierKeyCodes.contains(keyCode)) {
                                pressedModifierKeyCodes.remove(keyCode)
                                isPushToTalkActive = false
                                pendingModifierHold = nil
                                pttEpoch &+= 1
                                disarmWatchdogLocked()
                                actionToFire = .pttUp
                            } else if !exactMods {
                                isPushToTalkActive = false
                                pendingModifierHold = nil
                                pressedModifierKeyCodes.removeAll()
                                suppressedModifierUntilRelease = true
                                pttEpoch &+= 1
                                armWatchdogLocked()
                                actionToFire = .pttCancel
                            }
                        } else if !exactMods {
                            isPushToTalkActive = false
                            pendingModifierHold = nil
                            pressedModifierKeyCodes.removeAll()
                            suppressedModifierUntilRelease = true
                            pttEpoch &+= 1
                            armWatchdogLocked()
                            actionToFire = .pttCancel
                        }
                    }
                } else if type == .keyDown {
                    if pendingModifierHold != nil {
                        pendingModifierHold = nil
                        pressedModifierKeyCodes.removeAll()
                        suppressedModifierUntilRelease = true
                        pttEpoch &+= 1
                        armWatchdogLocked()
                    } else if isPushToTalkActive {
                        if keyCode == Self.escapeKeyCode {
                            isPushToTalkActive = false
                            pressedModifierKeyCodes.removeAll()
                            suppressedModifierUntilRelease = true
                            pttEpoch &+= 1
                            armWatchdogLocked()
                            actionToFire = .pttCancel
                            disposition = .consume
                        } else {
                            isPushToTalkActive = false
                            pressedModifierKeyCodes.removeAll()
                            suppressedModifierUntilRelease = true
                            pttEpoch &+= 1
                            armWatchdogLocked()
                            actionToFire = .pttCancel
                            disposition = .passThrough
                        }
                    }
                }
            } else if let pttKey = ptt.keyCode {
                if type == .keyDown {
                    if isPushToTalkActive && keyCode == Self.escapeKeyCode {
                        isPushToTalkActive = false
                        disarmWatchdogLocked()
                        actionToFire = .pttCancel
                        disposition = .consume
                    } else if keyCode == pttKey && (activeModifiers == ptt.modifiers || (isPushToTalkActive && isARepeat)) {
                        if !isARepeat && !isPushToTalkActive {
                            isPushToTalkActive = true
                            armWatchdogLocked()
                            actionToFire = .pttDown
                        }
                        disposition = .consume
                    }
                } else if type == .keyUp && isPushToTalkActive && keyCode == pttKey {
                    isPushToTalkActive = false
                    disarmWatchdogLocked()
                    actionToFire = .pttUp
                    disposition = .consume
                }
            }
        }

        if disposition == .passThrough && actionToFire == nil {
            let mapActionToFire: (HotkeyAction) -> ActionToFire? = { action in
                switch action {
                case .cycleMode:
                    return .cycleMode
                case .manualConvert:
                    return .manualConvert
                case .undoLastCorrection:
                    return .undoLastCorrection
                case .pushToTalk:
                    return nil
                }
            }
            if type == .keyUp, let pending = pendingTapReleaseAction, pending.keyCode == keyCode {
                pendingTapReleaseAction = nil
                actionToFire = mapActionToFire(pending.action)
                disposition = .consume
            } else if type == .keyDown {
                if let pending = pendingTapReleaseAction, pending.keyCode == keyCode, isARepeat {
                    disposition = .consume
                } else if !isARepeat {
                    let carbonRegisteredActions = Set(registeredActionsByID.values)
                    let fallbackActions: [(HotkeyAction, ActionToFire)] = [
                        (.cycleMode, .cycleMode),
                        (.manualConvert, .manualConvert),
                        (.undoLastCorrection, .undoLastCorrection),
                    ]
                    for (action, fire) in fallbackActions {
                        guard !carbonRegisteredActions.contains(action),
                              let binding = bindings[action],
                              !binding.isModifierOnly,
                              let expectedKey = binding.keyCode,
                              expectedKey == keyCode,
                              activeModifiers == binding.modifiers else {
                            continue
                        }
                        if Self.shouldTriggerOnRelease(action: action, binding: binding) {
                            pendingTapReleaseAction = (action, expectedKey)
                        } else {
                            actionToFire = fire
                        }
                        disposition = .consume
                        break
                    }
                }
            }
        }

        let cycleCb = _onCycleMode
        let manualCb = _onManualConvert
        let undoCb = _onUndoLastCorrection
        let pttDownCb = _onPushToTalkDown
        let pttUpCb = _onPushToTalkUp
        let pttCancelCb = _onPushToTalkCancel
        lock.unlock()

        if let actionToFire {
            callbackQueue.async {
                switch actionToFire {
                case .cycleMode:
                    cycleCb?()
                case .manualConvert:
                    manualCb?()
                case .undoLastCorrection:
                    undoCb?()
                case .pttDown:
                    pttDownCb?()
                case .pttUp:
                    pttUpCb?()
                case .pttCancel:
                    (pttCancelCb ?? pttUpCb)?()
                }
            }
        }

        return disposition
    }

    public func isCarbonRegisteredHotkey(
        type: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags
    ) -> Bool {
        guard type == .keyDown else { return false }
        let activeModifiers = HotkeyModifiers(cgEventFlags: flags)
        lock.lock()
        defer { lock.unlock() }
        guard !_isRecordingHotkey else { return false }
        let carbonRegisteredActions = Set(registeredActionsByID.values)
        for action in carbonRegisteredActions {
            guard let binding = bindings[action],
                  !binding.isModifierOnly,
                  let expectedKey = binding.keyCode,
                  expectedKey == keyCode,
                  activeModifiers == binding.modifiers else {
                continue
            }
            return true
        }
        return false
    }

    private static func shouldTriggerOnRelease(action: HotkeyAction, binding: HotkeyBinding?) -> Bool {
        action == .manualConvert || binding?.keyCode == UInt16(kVK_Delete)
    }

    private func handleCarbonHotKey(id: UInt32, isPressed: Bool) {
        lock.lock()
        guard !_isRecordingHotkey else {
            lock.unlock()
            return
        }
        let action = registeredActionsByID[id]
        let binding = action.flatMap { bindings[$0] }
        let cycleCb = _onCycleMode
        let manualCb = _onManualConvert
        let undoCb = _onUndoLastCorrection
        lock.unlock()

        guard let action else { return }
        if Self.shouldTriggerOnRelease(action: action, binding: binding) {
            guard !isPressed else { return }
        } else {
            guard isPressed else { return }
        }

        lock.lock()
        let stillActive = !_isRecordingHotkey
        lock.unlock()
        guard stillActive else { return }

        switch action {
        case .cycleMode:
            cycleCb?()
        case .manualConvert:
            manualCb?()
        case .undoLastCorrection:
            undoCb?()
        case .pushToTalk:
            break
        }
    }

    public static func hasSystemShortcutConflict(_ binding: HotkeyBinding) -> Bool {
        guard !binding.isModifierOnly, let keyCode = binding.keyCode else {
            return false
        }
        let mods = binding.modifiers
        if mods == [.command] {
            let reservedCmdKeys: Set<UInt16> = [
                49, // Cmd+Space (Spotlight)
                48, // Cmd+Tab (App Switcher)
                12, // Cmd+Q (Quit)
                13, // Cmd+W (Close)
                8,  // Cmd+C (Copy)
                9,  // Cmd+V (Paste)
                7,  // Cmd+X (Cut)
                6,  // Cmd+Z (Undo)
                0,  // Cmd+A (Select All)
            ]
            return reservedCmdKeys.contains(keyCode)
        }
        if mods == [.control] && keyCode == 49 {
            return true // Ctrl+Space (Input Source Switch)
        }
        if mods == [.command, .option] && keyCode == 49 {
            return true // Cmd+Opt+Space (Finder search)
        }
        return false
    }
}
