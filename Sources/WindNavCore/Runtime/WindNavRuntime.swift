import AppKit
import Carbon
import Foundation

@MainActor
public final class WindNavRuntime {
    private enum InputSessionFlow {
        case activationCycle
        case directionalNavigation
        case directionalBrowse
    }

    enum CycleInputCommand: Equatable {
        case move(Direction)
        case quitSelectedApp
        case closeSelectedWindow
        case cancel
    }

    private struct InputSession {
        let requiredModifiers: NSEvent.ModifierFlags
        let flow: InputSessionFlow
    }

    private let configLoader: ConfigLoader
    private let hotkeys: CarbonHotkeyRegistrar
    private let windowProvider: CatalogWindowProvider
    private let focusPerformer: FocusPerformer
    private let hudController: any HUDControlling
    private let permissionService: PermissionService

    private var navigationCoordinator: NavigationCoordinator?
    private var directionalCoordinator: DirectionalCoordinator?
    private var modifierEventTap: CFMachPort?
    private var arrowKeyEventTap: CFMachPort?
    private var modifierRunLoopSource: CFRunLoopSource?
    private var arrowKeyRunLoopSource: CFRunLoopSource?
    private var modifierReArmPolicy = EventTapReArmPolicy()
    private var arrowReArmPolicy = EventTapReArmPolicy()
    private var wakeObserver: (any NSObjectProtocol)?
    private var config: WindNavConfig?
    private var inputSession: InputSession? {
        didSet {
            if (oldValue == nil) != (inputSession == nil) { updateEventTaps() }
        }
    }
    nonisolated(unsafe) private let captureState = SessionCaptureState()

    public convenience init(configURL: URL? = nil) {
        let permissionService = PermissionService()
        let sourceProvider = AXWindowProvider()
        self.init(
            configLoader: ConfigLoader(configURL: configURL ?? ConfigLoader.defaultConfigURL()),
            hotkeys: CarbonHotkeyRegistrar(),
            windowProvider: CatalogWindowProvider(source: sourceProvider),
            focusPerformer: AXFocusPerformer(),
            hudController: MinimalHUDController(permissionService: permissionService),
            permissionService: permissionService
        )
    }

    init(
        configLoader: ConfigLoader,
        hotkeys: CarbonHotkeyRegistrar,
        windowProvider: CatalogWindowProvider,
        focusPerformer: FocusPerformer,
        hudController: any HUDControlling,
        permissionService: PermissionService = PermissionService()
    ) {
        self.configLoader = configLoader
        self.hotkeys = hotkeys
        self.windowProvider = windowProvider
        self.focusPerformer = focusPerformer
        self.hudController = hudController
        self.permissionService = permissionService
    }

    public func start() {
        Logger.configure(level: .info, colorMode: .auto)
        Logger.info(.runtime, "Starting WindNav runtime")

        do {
            let loaded = try configLoader.loadOrCreate()
            Logger.configure(level: loaded.performance.logLevel, colorMode: loaded.performance.logColor)
            Logger.info(.config, "Loaded config at \(configLoader.configURL.path)")
            try configureRuntime(with: loaded)
            Logger.info(.runtime, "WindNav runtime started")
        } catch {
            Logger.error(.runtime, "Failed to start runtime: \(error.localizedDescription)")
            Logger.error(.runtime, "Startup aborted: initialization error")
            NSApp.terminate(nil)
        }
        
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.handleSystemWake()
            }
        }
    }

    public func applyConfig(_ updated: WindNavConfig) throws {
        try configureRuntime(with: updated)
    }

    public func currentConfig() -> WindNavConfig? {
        config
    }

    public func permissionStatus(for permission: PermissionKind) -> PermissionStatus {
        permissionService.status(for: permission)
    }

    public func requestPermission(_ permission: PermissionKind) -> PermissionRequestResult {
        permissionService.request(permission)
    }

    public func openSystemSettings(for permission: PermissionKind) {
        permissionService.openSystemSettings(for: permission)
    }

    public func stop() {
        navigationCoordinator?.cancelCycleSession()
        directionalCoordinator?.cancelSession()
        captureState.set(activation: false, directional: false)
        inputSession = nil
        removeModifierMonitor()
        removeArrowKeyMonitor()
        hotkeys.unregisterAll()
        SystemHotkeyOverride.restoreSystemCmdTab()
        
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
        
        Logger.info(.runtime, "WindNav runtime stopped")
    }

    private func configureRuntime(with loaded: WindNavConfig) throws {
        navigationCoordinator?.cancelCycleSession()
        directionalCoordinator?.cancelSession()
        captureState.set(activation: false, directional: false)
        inputSession = nil
        removeModifierMonitor()
        removeArrowKeyMonitor()
        hotkeys.unregisterAll()
        SystemHotkeyOverride.restoreSystemCmdTab()

        config = loaded
        windowProvider.updateConfig(loaded)
        navigationCoordinator = NavigationCoordinator(
            windowProvider: windowProvider,
            focusedWindowProvider: windowProvider,
            focusPerformer: focusPerformer,
            hudController: hudController,
            config: loaded
        )
        directionalCoordinator = DirectionalCoordinator(
            windowProvider: windowProvider,
            focusedWindowProvider: windowProvider,
            focusPerformer: focusPerformer,
            hudController: hudController,
            config: loaded
        )

        let bindings = try parseBindings(loaded)
        try hotkeys.register(bindings: bindings) { [weak self] action, carbonModifiers in
            self?.handleHotkeyAction(action, carbonModifiers: carbonModifiers)
        }
        refreshPermissionDependentCapabilities(config: loaded)
        prewarm(config: loaded)
    }

    // The first scan and the first HUD layout take ~100 ms; do them before the first hotkey.
    private func prewarm(config: WindNavConfig) {
        guard permissionService.status(for: .accessibility) == .granted else { return }
        Task { @MainActor in
            guard inputSession == nil, let windows = try? await windowProvider.currentSnapshot() else { return }
            let model = HUDModelFactory.makeModel(
                windows: windows,
                selectedIndex: 0,
                appearance: config.appearance,
                hud: config.hud
            )
            hudController.prepare(model: model, appearance: config.appearance, hud: config.hud)
        }
    }

    private func parseBindings(_ config: WindNavConfig) throws -> [HotkeyAction: ParsedHotkey] {
        var bindings: [HotkeyAction: ParsedHotkey] = [:]

        bindings[.activationForward] = try HotkeyParser.parse(config.activation.trigger)

        if config.directional.enabled {
            bindings[.directionalLeft] = try HotkeyParser.parse(config.directional.left)
            bindings[.directionalRight] = try HotkeyParser.parse(config.directional.right)
            bindings[.directionalBrowseUp] = try HotkeyParser.parse(config.directional.up)
            bindings[.directionalBrowseDown] = try HotkeyParser.parse(config.directional.down)
        }

        return bindings
    }

    private func refreshPermissionDependentCapabilities(config: WindNavConfig) {
        let accessibilityGranted = permissionService.status(for: .accessibility) == .granted
        let shouldEnableAdvancedInput = Self.shouldEnableAdvancedInput(
            accessibilityGranted: accessibilityGranted
        )

        if !accessibilityGranted {
            Logger.info(.runtime, "Accessibility permission missing; running in limited mode")
        }

        if shouldEnableAdvancedInput {
            SystemHotkeyOverride.disableSystemCmdTab()
        } else {
            SystemHotkeyOverride.restoreSystemCmdTab()
        }

        let needsEventTaps = shouldEnableAdvancedInput
        if needsEventTaps {
            if !installModifierMonitorIfNeeded() {
                Logger.error(.hotkey, "Failed to install modifier monitor; continuing without event taps")
                removeModifierMonitor()
            }
            if !installArrowKeyMonitorIfNeeded() {
                Logger.error(.hotkey, "Failed to install arrow key monitor; continuing without event taps")
                removeArrowKeyMonitor()
            }
        } else {
            removeModifierMonitor()
            removeArrowKeyMonitor()
        }
    }

    static func shouldEnableAdvancedInput(accessibilityGranted: Bool) -> Bool {
        accessibilityGranted
    }

    private func handleHotkeyAction(_ action: HotkeyAction, carbonModifiers: UInt32) {
        let flow: InputSessionFlow
        let direction: Direction

        switch action {
            case .activationForward:
                flow = .activationCycle
                direction = .right
            case .directionalLeft:
                flow = .directionalNavigation
                direction = .left
            case .directionalRight:
                flow = .directionalNavigation
                direction = .right
            case .directionalBrowseUp:
                flow = .directionalBrowse
                direction = .up
            case .directionalBrowseDown:
                flow = .directionalBrowse
                direction = .down
        }

        if inputSession == nil {
            var required = Self.eventModifierFlags(fromCarbonModifiers: carbonModifiers)
            if flow == .activationCycle {
                required = [.command]
            }
            inputSession = InputSession(requiredModifiers: required, flow: flow)
        } else if inputSession?.flow == .activationCycle && flow != .activationCycle {
            return
        }

        switch flow {
            case .activationCycle:
                captureState.set(activation: true, directional: false)
                Task { @MainActor in
                    await navigationCoordinator?.startOrAdvanceCycle(direction: direction, hotkeyTimestamp: .now())
                    syncCaptureStateFromCoordinators()
                    endSessionIfModifiersReleased()
                }
            case .directionalNavigation, .directionalBrowse:
                captureState.set(activation: false, directional: true)
                Task { @MainActor in
                    await directionalCoordinator?.handleHotkey(direction: direction, hotkeyTimestamp: .now())
                    syncCaptureStateFromCoordinators()
                    endSessionIfModifiersReleased()
                }
        }
    }

    // The tap misses a release that happened before it was on or while the main thread was blocked.
    private func endSessionIfModifiersReleased() {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        handleModifierFlagsChanged(NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)))
    }

    private func handleCycleInputCommand(_ command: CycleInputCommand) {
        if command == .cancel {
            inputSession = nil
            captureState.set(activation: false, directional: false)
            navigationCoordinator?.cancelCycleSession()
            syncCaptureStateFromCoordinators()
            return
        }

        // A Tab can be captured just before its session ends; without a new one no release would close the HUD.
        if case .move = command, inputSession == nil {
            inputSession = InputSession(requiredModifiers: [.command], flow: .activationCycle)
        }
        captureState.set(activation: true, directional: false)

        Task { @MainActor in
            switch command {
                case .move(let direction):
                    Logger.info(.hotkey, "cycle-input=arrow direction=\(direction.rawValue)")
                    await navigationCoordinator?.startOrAdvanceCycle(direction: direction, hotkeyTimestamp: .now())
                case .quitSelectedApp:
                    await navigationCoordinator?.requestQuitSelectedAppInCycle()
                case .closeSelectedWindow:
                    await navigationCoordinator?.requestCloseSelectedWindowInCycle()
                case .cancel:
                    return
            }
            syncCaptureStateFromCoordinators()
            endSessionIfModifiersReleased()
        }
    }

    private func handleDirectionalMutationCommand(_ command: CycleInputCommand) {
        captureState.set(activation: false, directional: true)

        Task { @MainActor in
            switch command {
                case .quitSelectedApp:
                    await directionalCoordinator?.requestQuitSelectedAppInSession()
                case .closeSelectedWindow:
                    await directionalCoordinator?.requestCloseSelectedWindowInSession()
                case .move:
                    return
                case .cancel:
                    return
            }
            syncCaptureStateFromCoordinators()
        }
    }

    // The taps run only during a session; otherwise every keystroke on the Mac would pass through WindNav.
    private func updateEventTaps() {
        for tap in [modifierEventTap, arrowKeyEventTap].compactMap({ $0 }) {
            CGEvent.tapEnable(tap: tap, enable: inputSession != nil)
        }
    }

    private func installModifierMonitorIfNeeded() -> Bool {
        guard modifierEventTap == nil else { return true }

        let eventMask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let runtime = Unmanaged<WindNavRuntime>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .flagsChanged {
                DispatchQueue.main.async {
                    let modifiers = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
                    runtime.handleModifierFlagsChanged(modifiers)
                }
            } else if type == .tapDisabledByUserInput || type == .tapDisabledByTimeout {
                DispatchQueue.main.async {
                    runtime.reArmModifierTap()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        modifierEventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

        guard let tap = modifierEventTap else {
            Logger.error(.hotkey, "Failed to install modifier monitor")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        modifierRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: inputSession != nil)
        return true
    }

    private func removeModifierMonitor() {
        if let source = modifierRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            modifierRunLoopSource = nil
        }
        guard let tap = modifierEventTap else { return }
        CFMachPortInvalidate(tap)
        modifierEventTap = nil
        modifierReArmPolicy.reset()
    }

    private func installArrowKeyMonitorIfNeeded() -> Bool {
        guard arrowKeyEventTap == nil else { return true }

        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let runtime = Unmanaged<WindNavRuntime>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .keyDown {
                let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))

                if runtime.captureState.isActivationActive, flags.contains(.command) {
                    let command = WindNavRuntime.cycleCommand(keyCode: keyCode, flags: flags)
                    if let command {
                        DispatchQueue.main.async {
                            runtime.handleCycleInputCommand(command)
                        }
                        return nil
                    }
                }

                if runtime.captureState.isDirectionalActive, flags.contains(.command) {
                    let command = WindNavRuntime.directionalMutationCommand(keyCode: keyCode, flags: flags)
                    if let command {
                        DispatchQueue.main.async {
                            runtime.handleDirectionalMutationCommand(command)
                        }
                        return nil
                    }
                }
            } else if type == .tapDisabledByUserInput || type == .tapDisabledByTimeout {
                DispatchQueue.main.async {
                    runtime.reArmArrowKeyTap()
                }
            }

            return Unmanaged.passUnretained(event)
        }

        arrowKeyEventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

        guard let tap = arrowKeyEventTap else {
            Logger.error(.hotkey, "Failed to install arrow key monitor")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        arrowKeyRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: inputSession != nil)
        return true
    }

    private func removeArrowKeyMonitor() {
        if let source = arrowKeyRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            arrowKeyRunLoopSource = nil
        }
        guard let tap = arrowKeyEventTap else { return }
        CFMachPortInvalidate(tap)
        arrowKeyEventTap = nil
        arrowReArmPolicy.reset()
    }

    private func reArmModifierTap() {
        guard inputSession != nil else { return }
        switch modifierReArmPolicy.shouldReArm() {
        case .reArm:
            if let tap = modifierEventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
                Logger.info(.hotkey, "Re-armed modifier event tap")
            }
        case .throttled:
            Logger.info(.hotkey, "Throttled modifier event tap re-arm")
        case .recreate:
            Logger.info(.hotkey, "Recreating modifier event tap after repeated disables")
            removeModifierMonitor()
            if !installModifierMonitorIfNeeded() {
                Logger.error(.hotkey, "Failed to recreate modifier monitor")
            }
        }
    }

    private func reArmArrowKeyTap() {
        guard inputSession != nil else { return }
        switch arrowReArmPolicy.shouldReArm() {
        case .reArm:
            if let tap = arrowKeyEventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
                Logger.info(.hotkey, "Re-armed arrow key event tap")
            }
        case .throttled:
            Logger.info(.hotkey, "Throttled arrow key event tap re-arm")
        case .recreate:
            Logger.info(.hotkey, "Recreating arrow key event tap after repeated disables")
            removeArrowKeyMonitor()
            if !installArrowKeyMonitorIfNeeded() {
                Logger.error(.hotkey, "Failed to recreate arrow key monitor")
            }
        }
    }

    private func handleSystemWake() {
        Logger.info(.runtime, "System wake detected, re-arming event taps")
        modifierReArmPolicy.reset()
        arrowReArmPolicy.reset()
        updateEventTaps()
    }

    private func handleModifierFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        guard let inputSession else { return }
        guard !inputSession.requiredModifiers.isEmpty else { return }

        let current = flags.intersection([.command, .option, .control, .shift])
        if !current.isSuperset(of: inputSession.requiredModifiers) {
            let endedFlow = inputSession.flow
            self.inputSession = nil
            captureState.set(activation: false, directional: false)
            let commitTimestamp = DispatchTime.now()
            Task { @MainActor in
                switch endedFlow {
                    case .activationCycle:
                        await navigationCoordinator?.commitCycleOnModifierRelease(commitTimestamp: commitTimestamp)
                    case .directionalNavigation, .directionalBrowse:
                        await directionalCoordinator?.commitOrEndSessionOnModifierRelease(commitTimestamp: commitTimestamp)
                }
                syncCaptureStateFromCoordinators()
            }
        }
    }

    private func syncCaptureStateFromCoordinators() {
        let activation = navigationCoordinator?.hasActiveCycleSession() ?? false
        let directional = directionalCoordinator?.hasActiveSession() ?? false
        captureState.set(activation: activation, directional: directional)
    }

    static func cycleCommand(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> CycleInputCommand? {
        switch keyCode {
            case UInt16(kVK_Tab):
                guard flags.contains(.command) else { return nil }
                guard !flags.contains(.shift) else { return nil }
                return .move(.right)
            case UInt16(kVK_Escape):
                return .cancel
            case UInt16(kVK_LeftArrow):
                guard flags.contains(.command) else { return nil }
                return .move(.left)
            case UInt16(kVK_RightArrow):
                guard flags.contains(.command) else { return nil }
                return .move(.right)
            case UInt16(kVK_ANSI_Q):
                guard flags.contains(.command) else { return nil }
                return .quitSelectedApp
            case UInt16(kVK_ANSI_W):
                guard flags.contains(.command) else { return nil }
                return .closeSelectedWindow
            default:
                return nil
        }
    }

    static func directionalMutationCommand(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> CycleInputCommand? {
        guard flags.contains(.command) else { return nil }
        switch keyCode {
            case UInt16(kVK_ANSI_Q):
                return .quitSelectedApp
            case UInt16(kVK_ANSI_W):
                return .closeSelectedWindow
            default:
                return nil
        }
    }

    private static func eventModifierFlags(fromCarbonModifiers modifiers: UInt32) -> NSEvent.ModifierFlags {
        let cmdMask: UInt32 = 1 << 8
        let shiftMask: UInt32 = 1 << 9
        let optionMask: UInt32 = 1 << 11
        let controlMask: UInt32 = 1 << 12

        var flags: NSEvent.ModifierFlags = []
        if modifiers & cmdMask != 0 { flags.insert(.command) }
        if modifiers & optionMask != 0 { flags.insert(.option) }
        if modifiers & controlMask != 0 { flags.insert(.control) }
        if modifiers & shiftMask != 0 { flags.insert(.shift) }
        return flags
    }
}

private final class SessionCaptureState {
    private let lock = NSLock()
    private var activation = false
    private var directional = false

    var isActivationActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activation
    }

    var isDirectionalActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return directional
    }

    func set(activation: Bool, directional: Bool) {
        lock.lock()
        self.activation = activation
        self.directional = directional
        lock.unlock()
    }
}

internal enum ReArmDecision {
    case reArm
    case throttled
    case recreate
}

@MainActor
internal class EventTapReArmPolicy {
    var lastReArmTime: DispatchTime = .now()
    var disableCount: Int = 0
    var reArmCooldown: TimeInterval = 0.5
    var maxDisablesBeforeRecreate: Int = 5

    func shouldReArm() -> ReArmDecision {
        if disableCount >= maxDisablesBeforeRecreate {
            disableCount = 0
            return .recreate
        }

        let now = DispatchTime.now()
        let elapsed = Double(now.uptimeNanoseconds - lastReArmTime.uptimeNanoseconds) / 1_000_000_000

        if elapsed < reArmCooldown {
            return .throttled
        }

        lastReArmTime = .now()
        disableCount += 1
        return .reArm
    }

    func reset() {
        disableCount = 0
        lastReArmTime = .now()
    }
}

