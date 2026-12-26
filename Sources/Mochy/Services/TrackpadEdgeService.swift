import AppKit
import CoreGraphics
import Foundation
import os

private struct MTPoint {
    var x: Float
    var y: Float
}

private struct MTVector {
    var position: MTPoint
    var velocity: MTPoint
}

private struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var pathIndex: Int32
    var state: Int32
    var fingerID: Int32
    var handID: Int32
    var normalizedVector: MTVector
    var size: Float
    var field9: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absoluteVector: MTVector
    var field14: Int32
    var field15: Int32
    var zDensity: Float
}

private typealias MTContactCallback = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32

private func mtFrameCallback(
    _: UnsafeMutableRawPointer?,
    data: UnsafeMutableRawPointer?,
    numFingers: Int32,
    _: Double,
    _: Int32
) -> Int32 {
    TrackpadEdgeEngine.shared.handleFrame(data: data, count: Int(numFingers))
    return 0
}

/// Callback-thread multitouch processor using an unfair lock so idle/normal trackpad usage never hops to @MainActor.
private final class TrackpadEdgeEngine: @unchecked Sendable {
    static let shared = TrackpadEdgeEngine()

    enum EdgeSide: Equatable, Sendable {
        case left
        case right
    }

    struct Config: Sendable {
        var enabled = false
        var requireControl = true
        var edgeWidth: Float = 0.09
        var sensitivity: Float = 1.0
        var freezeCursor = true
    }

    enum Event: Sendable {
        case began(EdgeSide)
        case changed(EdgeSide, Float)
        case ended
    }

    private struct Session {
        var fingerID: Int32
        var side: EdgeSide
        var startX: Float
        var startY: Float
        var lastY: Float
        var locked: Bool
        var accumulatedDelta: Float
    }

    private struct State {
        var config = Config()
        var session: Session?
        var ignoredFingerID: Int32?
        var cursorFrozen = false
        var dispatchScheduled = false
        var pendingEvents: [Event] = []
        var onMainEvents: (@Sendable ([Event]) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func setHandler(_ handler: (@Sendable ([Event]) -> Void)?) {
        lock.withLock { $0.onMainEvents = handler }
    }

    func updateConfig(_ config: Config) {
        let shouldUnfreeze = lock.withLock { state -> Bool in
            state.config = config
            if !config.enabled || !config.freezeCursor {
                if !config.enabled {
                    state.session = nil
                    state.ignoredFingerID = nil
                }
                if state.cursorFrozen {
                    state.cursorFrozen = false
                    return true
                }
            }
            return false
        }
        if shouldUnfreeze {
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    func forceEnd() {
        let result = lock.withLock { state -> (unfreeze: Bool, schedule: Bool, handler: (@Sendable ([Event]) -> Void)?) in
            let hadLocked = state.session?.locked == true
            state.session = nil
            state.ignoredFingerID = nil
            let unfreeze = state.cursorFrozen
            state.cursorFrozen = false
            if hadLocked {
                state.pendingEvents.append(.ended)
            }
            let schedule = hadLocked && !state.dispatchScheduled
            if schedule { state.dispatchScheduled = true }
            return (unfreeze, schedule, state.onMainEvents)
        }
        if result.unfreeze {
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        if result.schedule, let handler = result.handler {
            DispatchQueue.main.async { [weak self] in
                self?.drainEvents(with: handler)
            }
        }
    }

    func handleFrame(data: UnsafeMutableRawPointer?, count: Int) {
        let cfg = lock.withLock { $0.config }
        guard cfg.enabled else { return }

        let flags = CGEventSource.flagsState(.combinedSessionState)
        if cfg.requireControl {
            let validModifiers = flags.contains(.maskControl)
                && flags.intersection([.maskCommand, .maskAlternate, .maskShift]).isEmpty
            if !validModifiers {
                endActiveSessionIfNeeded()
                return
            }
        }

        if CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
        {
            endActiveSessionIfNeeded()
            return
        }

        guard count > 0, let data else {
            endActiveSessionIfNeeded()
            return
        }

        let touches = data.assumingMemoryBound(to: MTTouch.self)
        var activeTouch: MTTouch?
        var activeCount = 0
        for index in 0 ..< count {
            let touch = touches[index]
            // MT touch states 3 (MakeTouch) and 4 (Touching) represent finger contact on the glass.
            if touch.state == 3 || touch.state == 4 {
                activeCount += 1
                if activeCount > 1 { break }
                activeTouch = touch
            }
        }

        guard activeCount == 1, let touch = activeTouch else {
            endActiveSessionIfNeeded()
            return
        }

        if touch.size > 4.2 {
            endActiveSessionIfNeeded()
            return
        }

        let x = touch.normalizedVector.position.x
        let y = touch.normalizedVector.position.y

        let action = lock.withLock { state -> (eventsToSend: Bool, freezeChange: Bool?, handler: (@Sendable ([Event]) -> Void)?) in
            if state.ignoredFingerID == touch.fingerID {
                return (false, nil, nil)
            }

            if var session = state.session {
                if session.fingerID != touch.fingerID {
                    state.session = nil
                    let wasFrozen = state.cursorFrozen
                    state.cursorFrozen = false
                    if session.locked { state.pendingEvents.append(.ended) }
                    let schedule = !state.pendingEvents.isEmpty && !state.dispatchScheduled
                    if schedule { state.dispatchScheduled = true }
                    return (schedule, wasFrozen ? false : nil, state.onMainEvents)
                }

                if !session.locked {
                    let dx = abs(x - session.startX)
                    let dyTotal = abs(y - session.startY)
                    if dx > 0.05 && dx > dyTotal * 1.5 {
                        state.session = nil
                        state.ignoredFingerID = touch.fingerID
                        let wasFrozen = state.cursorFrozen
                        state.cursorFrozen = false
                        return (false, wasFrozen ? false : nil, nil)
                    }
                    guard dyTotal >= 0.035 && dyTotal > dx * 2.0 else {
                        state.session = session
                        return (false, nil, nil)
                    }
                    session.locked = true
                    session.lastY = y
                    state.pendingEvents.append(.began(session.side))
                    var freezeChange: Bool?
                    if state.config.freezeCursor && !state.cursorFrozen {
                        state.cursorFrozen = true
                        freezeChange = true
                    }
                    state.session = session
                    let schedule = !state.dispatchScheduled
                    if schedule { state.dispatchScheduled = true }
                    return (schedule, freezeChange, state.onMainEvents)
                }

                let rawDY = y - session.lastY
                session.lastY = y
                let clampedDY = max(-0.15, min(0.15, rawDY))
                if abs(clampedDY) >= 0.0006 {
                    session.accumulatedDelta += clampedDY * 1.35 * state.config.sensitivity
                }
                var schedule = false
                if abs(session.accumulatedDelta) >= 0.004 {
                    state.pendingEvents.append(.changed(session.side, session.accumulatedDelta))
                    session.accumulatedDelta = 0
                    if !state.dispatchScheduled {
                        state.dispatchScheduled = true
                        schedule = true
                    }
                }
                state.session = session
                return (schedule, nil, state.onMainEvents)
            } else {
                let side: EdgeSide?
                if x <= cfg.edgeWidth {
                    side = .left
                } else if x >= 1.0 - cfg.edgeWidth {
                    side = .right
                } else {
                    side = nil
                }

                guard let side else {
                    state.ignoredFingerID = touch.fingerID
                    return (false, nil, nil)
                }

                let immediateLock = cfg.requireControl
                state.ignoredFingerID = nil
                state.session = Session(
                    fingerID: touch.fingerID,
                    side: side,
                    startX: x,
                    startY: y,
                    lastY: y,
                    locked: immediateLock,
                    accumulatedDelta: 0
                )

                var freezeChange: Bool?
                var schedule = false
                if immediateLock {
                    state.pendingEvents.append(.began(side))
                    if state.config.freezeCursor && !state.cursorFrozen {
                        state.cursorFrozen = true
                        freezeChange = true
                    }
                    if !state.dispatchScheduled {
                        state.dispatchScheduled = true
                        schedule = true
                    }
                }
                return (schedule, freezeChange, state.onMainEvents)
            }
        }

        if let freeze = action.freezeChange {
            CGAssociateMouseAndMouseCursorPosition(freeze ? 0 : 1)
        }
        if action.eventsToSend, let handler = action.handler {
            DispatchQueue.main.async { [weak self] in
                self?.drainEvents(with: handler)
            }
        }
    }

    private func endActiveSessionIfNeeded() {
        let action = lock.withLock { state -> (unfreeze: Bool, schedule: Bool, handler: (@Sendable ([Event]) -> Void)?) in
            state.ignoredFingerID = nil
            guard let session = state.session else {
                if state.cursorFrozen {
                    state.cursorFrozen = false
                    return (true, false, nil)
                }
                return (false, false, nil)
            }
            state.session = nil
            let unfreeze = state.cursorFrozen
            state.cursorFrozen = false
            if session.locked {
                if abs(session.accumulatedDelta) >= 0.0008 {
                    state.pendingEvents.append(.changed(session.side, session.accumulatedDelta))
                }
                state.pendingEvents.append(.ended)
            }
            let schedule = !state.pendingEvents.isEmpty && !state.dispatchScheduled
            if schedule { state.dispatchScheduled = true }
            return (unfreeze, schedule, state.onMainEvents)
        }

        if action.unfreeze {
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        if action.schedule, let handler = action.handler {
            DispatchQueue.main.async { [weak self] in
                self?.drainEvents(with: handler)
            }
        }
    }

    private func drainEvents(with handler: @Sendable ([Event]) -> Void) {
        let batch = lock.withLock { state -> [Event] in
            state.dispatchScheduled = false
            let copy = state.pendingEvents
            state.pendingEvents.removeAll(keepingCapacity: true)
            return copy
        }
        if !batch.isEmpty {
            handler(batch)
        }
    }
}

/// Manages MultitouchSupport device registration, sleep/wake hooks, cursor safety, haptics, and native HUDs.
@MainActor
final class TrackpadEdgeService {
    private let volume: VolumeMonitor
    private let brightness: BrightnessMonitor

    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias RegisterFn = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
    private typealias UnregisterFn = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
    private typealias StartFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
    private typealias StopFn = @convention(c) (UnsafeMutableRawPointer) -> Void

    private let createList: CreateListFn?
    private let registerCallback: RegisterFn?
    private let unregisterCallback: UnregisterFn?
    private let startDevice: StartFn?
    private let stopDevice: StopFn?

    private var activeDevices: [UnsafeMutableRawPointer] = []
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var wakeWork: DispatchWorkItem?
    private var started = false
    private var hapticsEnabled = true
    private var leftTarget: TrackpadEdgeTarget = .brightness

    private var lastHapticBucket: Int?
    private var lastHapticAt = Date.distantPast
    private var lastHUDAt = Date.distantPast
    private var activeSide: TrackpadEdgeEngine.EdgeSide?

    init(volume: VolumeMonitor, brightness: BrightnessMonitor) {
        self.volume = volume
        self.brightness = brightness

        let handle = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY)
        createList = handle.flatMap { dlsym($0, "MTDeviceCreateList") }.map { unsafeBitCast($0, to: CreateListFn.self) }
        registerCallback = handle.flatMap { dlsym($0, "MTRegisterContactFrameCallback") }.map { unsafeBitCast($0, to: RegisterFn.self) }
        unregisterCallback = handle.flatMap { dlsym($0, "MTUnregisterContactFrameCallback") }.map { unsafeBitCast($0, to: UnregisterFn.self) }
        startDevice = handle.flatMap { dlsym($0, "MTDeviceStart") }.map { unsafeBitCast($0, to: StartFn.self) }
        stopDevice = handle.flatMap { dlsym($0, "MTDeviceStop") }.map { unsafeBitCast($0, to: StopFn.self) }
    }

    func apply(preferences: Preferences) {
        hapticsEnabled = preferences.trackpadEdgeHaptics
        leftTarget = preferences.trackpadLeftEdge
        let cfg = TrackpadEdgeEngine.Config(
            enabled: preferences.trackpadEdgeControls,
            requireControl: preferences.trackpadEdgeRequireControl,
            edgeWidth: Float(min(max(preferences.trackpadEdgeWidth, 0.02), 0.16)),
            sensitivity: Float(min(max(preferences.trackpadEdgeSensitivity, 0.5), 2.0)),
            freezeCursor: preferences.trackpadEdgeFreezeCursor
        )
        TrackpadEdgeEngine.shared.updateConfig(cfg)

        if preferences.trackpadEdgeControls {
            start()
        } else {
            stop()
        }
    }

    func stop() {
        wakeWork?.cancel()
        wakeWork = nil
        TrackpadEdgeEngine.shared.forceEnd()
        TrackpadEdgeEngine.shared.setHandler(nil)
        detachDevices()
        removeMonitors()
        started = false
    }

    private func start() {
        guard !started else {
            if activeDevices.isEmpty { attachDevices() }
            return
        }
        started = true
        TrackpadEdgeEngine.shared.setHandler { [weak self] events in
            MainActor.assumeIsolated {
                self?.process(events)
            }
        }
        installObservers()
        attachDevices()
    }

    private func attachDevices() {
        detachDevices()
        guard let createList, let registerCallback, let startDevice,
              let list = createList()?.takeRetainedValue()
        else { return }

        let count = CFArrayGetCount(list)
        for index in 0 ..< count {
            guard let ptr = CFArrayGetValueAtIndex(list, index) else { continue }
            let device = UnsafeMutableRawPointer(mutating: ptr)
            registerCallback(device, mtFrameCallback)
            _ = startDevice(device, 0)
            activeDevices.append(device)
        }
    }

    private func detachDevices() {
        for device in activeDevices {
            unregisterCallback?(device, mtFrameCallback)
            stopDevice?(device)
        }
        activeDevices.removeAll()
    }

    private func installObservers() {
        removeMonitors()

        // Release cursor freeze immediately if Control is lifted or a click occurs anywhere.
        if let globalFlags = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .leftMouseDown, .rightMouseDown], handler: { event in
            MainActor.assumeIsolated {
                if event.type != .flagsChanged || !event.modifierFlags.contains(.control) {
                    TrackpadEdgeEngine.shared.forceEnd()
                }
            }
        }) { monitors.append(globalFlags) }

        if let localFlags = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .leftMouseDown, .rightMouseDown], handler: { event in
            MainActor.assumeIsolated {
                if event.type != .flagsChanged || !event.modifierFlags.contains(.control) {
                    TrackpadEdgeEngine.shared.forceEnd()
                }
            }
            return event
        }) { monitors.append(localFlags) }

        let ws = NSWorkspace.shared.notificationCenter
        let sleep = ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                TrackpadEdgeEngine.shared.forceEnd()
                self?.detachDevices()
            }
        }
        let wake = ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReattach() }
        }
        let screensWake = ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReattach() }
        }
        let sessionResign = ws.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { TrackpadEdgeEngine.shared.forceEnd() }
        }
        let term = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        observers.append(contentsOf: [sleep, wake, screensWake, sessionResign, term])
    }

    private func scheduleReattach() {
        wakeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.started else { return }
                self.attachDevices()
            }
        }
        wakeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        let ws = NSWorkspace.shared.notificationCenter
        for observer in observers {
            ws.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func target(for side: TrackpadEdgeEngine.EdgeSide) -> TrackpadEdgeTarget {
        side == .left ? leftTarget : leftTarget.opposite
    }

    private func process(_ events: [TrackpadEdgeEngine.Event]) {
        for event in events {
            switch event {
            case .began(let side):
                activeSide = side
                lastHapticBucket = nil
                switch target(for: side) {
                case .volume: volume.beginDrag()
                case .brightness: brightness.beginDrag()
                }
                if hapticsEnabled {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    lastHapticAt = Date()
                }

            case .changed(let side, let delta):
                guard activeSide == side else { continue }
                switch target(for: side) {
                case .volume:
                    guard let state = volume.adjust(by: delta) else { continue }
                    emitStepHaptic(for: state.level)
                    showThrottledHUD {
                        SystemHUD.showVolume(state.level, muted: state.muted)
                    }
                case .brightness:
                    guard let state = brightness.adjust(by: delta) else { continue }
                    emitStepHaptic(for: state.level)
                    showThrottledHUD {
                        SystemHUD.showBrightness(state.level, displayID: state.displayID)
                    }
                }

            case .ended:
                activeSide = nil
                lastHapticBucket = nil
            }
        }
    }

    private func showThrottledHUD(_ work: () -> Void) {
        let now = Date()
        guard now.timeIntervalSince(lastHUDAt) >= 0.025 else { return }
        lastHUDAt = now
        work()
    }

    private func emitStepHaptic(for level: Float) {
        guard hapticsEnabled else { return }
        let bucket = Int((max(0, min(1, level)) * 16).rounded())
        if lastHapticBucket == nil {
            lastHapticBucket = bucket
            return
        }
        guard bucket != lastHapticBucket else { return }
        lastHapticBucket = bucket

        let now = Date()
        guard now.timeIntervalSince(lastHapticAt) >= 0.045 else { return }
        lastHapticAt = now
        let pattern: NSHapticFeedbackManager.FeedbackPattern = (bucket == 0 || bucket == 16) ? .alignment : .generic
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}
