import AppKit
import ApplicationServices
@preconcurrency import AVFoundation
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import Vision

struct GazeDisplayInfo: Equatable, Sendable {
    let id: CGDirectDisplayID
    let key: String
    let roleKey: String
    let name: String
    let bounds: CGRect // Quartz global coordinates (top-left origin)
    let isBuiltIn: Bool
}

struct GazeTrackingConfig: Equatable, Sendable {
    var cursorFollow = false
    var keyboardFollow = false
    var rememberCursor = true
    var cameraID = ""
    var eyeBalance: Double = 0.5
    var dwellMs: Double = 300
    var hysteresisFactor: Double = 0.15
    var mouseGuardSeconds: Double = 1.2
    var typingGuardSeconds: Double = 2.0
    var fps: Double = 6
    var pauseInLowPower = true
    var calibration: [String: Double] = [:]

    var anyEnabled: Bool { cursorFollow || keyboardFollow }
}

/// Runs strictly on `videoQueue`, avoiding any MainActor traps or per-frame thread hops.
private final class GazeFrameProcessor: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let videoQueue = DispatchQueue(label: "mochy.gaze.video", qos: .utility)

    var onFacingChanged: (@Sendable (String) -> Void)?
    var onKeyboardFocusNeeded: (@Sendable (GazeDisplayInfo, Int) -> Void)?

    private struct State {
        var config = GazeTrackingConfig()
        var displays: [GazeDisplayInfo] = []
        var centers: [Double] = []
        var midpoint = 0.0
        var halfSpan = 12.0
        var hysteresis = 3.0
        var gaze: Int?
        var keyboardSwitchedTo: Int?
        var keyboardInFlight = false
        var keyboardAttempts = 0
        var lastKeyboardAttempt = 0.0
        var candidate: Int?
        var candidateSince = 0.0
        var lastFrame = 0.0
        var lastMouse = CGPoint.zero
        var lastPositions: [String: CGPoint] = [:]
        var buffer: [Double] = []
        var calibrating = false
        var calibrationSamples: [Double]?
    }

    private var state = State()

    private let faceRequest: VNDetectFaceRectanglesRequest = {
        let req = VNDetectFaceRectanglesRequest()
        req.revision = VNDetectFaceRectanglesRequestRevision3
        return req
    }()

    private let landmarksRequest: VNDetectFaceLandmarksRequest = {
        let req = VNDetectFaceLandmarksRequest()
        req.revision = VNDetectFaceLandmarksRequestRevision3
        return req
    }()

    func update(
        config: GazeTrackingConfig,
        displays: [GazeDisplayInfo],
        centers: [Double],
        midpoint: Double,
        halfSpan: Double,
        hysteresis: Double
    ) {
        videoQueue.async {
            self.state.config = config
            self.state.displays = displays
            self.state.centers = centers
            self.state.midpoint = midpoint
            self.state.halfSpan = halfSpan
            self.state.hysteresis = hysteresis
            self.state.buffer.removeAll()
            self.state.candidate = nil
            self.state.gaze = nil
            self.state.keyboardSwitchedTo = nil
            self.state.keyboardInFlight = false
            self.state.keyboardAttempts = 0
        }
    }

    func confirmKeyboardFocus(targetIndex: Int, succeeded: Bool, stopRetrying: Bool = false) {
        videoQueue.async {
            self.state.keyboardInFlight = false
            if succeeded {
                self.state.keyboardSwitchedTo = targetIndex
                self.state.keyboardAttempts = 0
            } else if stopRetrying {
                self.state.keyboardSwitchedTo = targetIndex
                self.state.keyboardAttempts = 0
            }
        }
    }

    func setCalibrating(_ calibrating: Bool) {
        videoQueue.async {
            self.state.calibrating = calibrating
            if calibrating {
                self.state.buffer.removeAll()
            }
        }
    }

    func beginCalibrationSampling() {
        videoQueue.sync {
            self.state.calibrationSamples = []
        }
    }

    func finishCalibrationSampling() -> [Double] {
        videoQueue.sync {
            let collected = self.state.calibrationSamples ?? []
            self.state.calibrationSamples = nil
            return collected
        }
    }

    func captureOutput(
        _: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from _: AVCaptureConnection
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let interval = 1.0 / max(1.0, state.config.fps)
        guard now - state.lastFrame >= interval - 0.008 else { return }
        state.lastFrame = now

        // Skip Vision inference while actively steering the pointer (outside calibration).
        if !state.calibrating && state.config.mouseGuardSeconds > 0 {
            if mouseIdleSeconds() < min(state.config.mouseGuardSeconds, 0.6) {
                return
            }
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let signal = measure(pixelBuffer)

        if state.calibrationSamples != nil {
            if let signal { state.calibrationSamples?.append(signal) }
            return
        }
        if state.calibrating { return }

        track(signal: signal, now: now)
    }

    private func measure(_ pixelBuffer: CVPixelBuffer) -> Double? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([faceRequest])
        } catch {
            return nil
        }

        guard let face = faceRequest.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }),
              let yawRad = face.yaw?.doubleValue
        else { return nil }

        // Reject looking far down at desk/phone or ceiling.
        if let pitchRad = face.pitch?.doubleValue {
            let pitchDeg = abs(pitchRad * 180.0 / .pi)
            if pitchDeg > 32.0 { return nil }
        }

        let yawDeg = yawRad * 180.0 / .pi
        var signal = yawDeg

        let eyeWeight = state.config.eyeBalance * 60.0
        let nearBoundary = state.calibrating || abs(yawDeg - state.midpoint) <= max(10.0, state.halfSpan * 0.75)
        if eyeWeight > 0.5 && nearBoundary {
            landmarksRequest.inputFaceObservations = [face]
            try? handler.perform([landmarksRequest])
            if let landmarks = landmarksRequest.results?.first?.landmarks,
               let offset = pupilOffset(landmarks)
            {
                signal += offset * eyeWeight
            }
        }
        return signal
    }

    private func pupilOffset(_ lm: VNFaceLandmarks2D) -> Double? {
        func ratio(_ eye: VNFaceLandmarkRegion2D?, _ pupil: VNFaceLandmarkRegion2D?) -> Double? {
            guard let eye, let pupil, let p = pupil.normalizedPoints.first else { return nil }
            let xs = eye.normalizedPoints.map { Double($0.x) }
            guard let lo = xs.min(), let hi = xs.max(), hi - lo > 0.001 else { return nil }
            return (Double(p.x) - lo) / (hi - lo)
        }
        let values = [ratio(lm.leftEye, lm.leftPupil), ratio(lm.rightEye, lm.rightPupil)].compactMap { $0 }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count) - 0.5
    }

    private func mouseIdleSeconds() -> Double {
        let events: [CGEventType] = [.mouseMoved, .leftMouseDragged, .scrollWheel, .leftMouseDown, .rightMouseDown]
        return events
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .min() ?? .infinity
    }

    private func keyboardIdleSeconds() -> Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    }

    private func track(signal: Double?, now: Double) {
        let cfg = state.config
        guard cfg.anyEnabled, state.displays.count >= 2, state.centers.count == state.displays.count else { return }

        let mouse = CGEvent(source: nil)?.location ?? .zero
        if let currentIdx = state.displays.firstIndex(where: { $0.bounds.contains(mouse) }) {
            if hypot(mouse.x - state.lastMouse.x, mouse.y - state.lastMouse.y) > 2 {
                state.lastPositions[state.displays[currentIdx].key] = mouse
                state.lastMouse = mouse
            }
        }

        guard let signal else {
            state.candidate = nil
            state.buffer.removeAll()
            return
        }

        let smoothCount = cfg.fps <= 6 ? 2 : 3
        state.buffer.append(signal)
        if state.buffer.count > smoothCount { state.buffer.removeFirst() }
        let avg = state.buffer.reduce(0, +) / Double(state.buffer.count)

        let dists = state.centers.map { abs(avg - $0) }
        guard var target = dists.indices.min(by: { dists[$0] < dists[$1] }) else { return }
        let currentCursorIdx = state.displays.firstIndex { $0.bounds.contains(mouse) }
        let reference = state.gaze ?? currentCursorIdx
        if let reference, target != reference, dists[reference] - dists[target] < state.hysteresis {
            target = reference
        }

        if target != state.candidate {
            state.candidate = target
            state.candidateSince = now
            return
        }
        guard (now - state.candidateSince) * 1000.0 >= cfg.dwellMs else { return }

        let targetDisplay = state.displays[target]
        if state.gaze != target {
            state.gaze = target
            state.keyboardAttempts = 0
            state.keyboardInFlight = false
            onFacingChanged?(targetDisplay.name)
        }

        let mouseIdle = mouseIdleSeconds()
        if cfg.cursorFollow,
           target != currentCursorIdx,
           mouseIdle >= cfg.mouseGuardSeconds
        {
            let dest = (cfg.rememberCursor ? state.lastPositions[targetDisplay.key] : nil)
                ?? CGPoint(x: targetDisplay.bounds.midX, y: targetDisplay.bounds.midY)
            CGWarpMouseCursorPosition(dest)
            CGAssociateMouseAndMouseCursorPosition(1)
            state.lastMouse = dest
        }

        if cfg.keyboardFollow,
           state.keyboardSwitchedTo != target,
           !state.keyboardInFlight,
           state.keyboardAttempts < 3,
           now - state.lastKeyboardAttempt >= 0.35,
           keyboardIdleSeconds() >= cfg.typingGuardSeconds,
           mouseIdle >= min(cfg.mouseGuardSeconds, 0.8)
        {
            state.keyboardInFlight = true
            state.keyboardAttempts += 1
            state.lastKeyboardAttempt = now
            onKeyboardFocusNeeded?(targetDisplay, target)
        }
    }
}

@MainActor
final class GazeFocusService: ObservableObject {
    @Published private(set) var statusText = "Off"
    @Published private(set) var cameraAuth = AVCaptureDevice.authorizationStatus(for: .video)
    @Published private(set) var accessibilityTrusted = AXIsProcessTrusted()
    @Published private(set) var isCalibrating = false
    @Published private(set) var availableCameras: [(id: String, name: String)] = []
    @Published private(set) var activeDisplayName: String?

    private let session = AVCaptureSession()
    private let processor = GazeFrameProcessor()
    private var configuredCameraID: String?
    private var cameraReady = false
    private var displays: [GazeDisplayInfo] = []
    private var config = GazeTrackingConfig()
    private var observers: [NSObjectProtocol] = []
    private var systemSleep = false
    private var screenLocked = false
    private var mirrorActive = false
    private var interrupted = false
    private var lastActiveAppByDisplay: [String: (pid: pid_t, bounds: CGRect)] = [:]
    private var started = false
    private var calibrationTask: Task<Void, Never>?
    private var onCalibrationSaved: (([String: Double]) -> Void)?

    func start(onCalibrationSaved: @escaping ([String: Double]) -> Void) {
        self.onCalibrationSaved = onCalibrationSaved
        guard !started else { return }
        started = true
        processor.onFacingChanged = { [weak self] name in
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeDisplayName = name
                if self.config.anyEnabled {
                    self.statusText = "Active · Facing \(name)"
                }
            }
        }
        processor.onKeyboardFocusNeeded = { [weak self] display, targetIndex in
            DispatchQueue.main.async {
                self?.focusWindow(on: display, targetIndex: targetIndex)
            }
        }
        refreshCameras()
        reloadDisplays()
        installObservers()
        refreshPermissions()
        syncLifecycle()
    }

    func stop() {
        calibrationTask?.cancel()
        calibrationTask = nil
        isCalibrating = false
        removeObservers()
        runSession(false)
        started = false
        statusText = "Off"
    }

    func apply(preferences: Preferences) {
        let next = GazeTrackingConfig(
            cursorFollow: preferences.gazeCursorFollow,
            keyboardFollow: preferences.gazeKeyboardFocusFollow,
            rememberCursor: preferences.gazeRememberCursorPosition,
            cameraID: preferences.gazeCameraID,
            eyeBalance: min(max(preferences.gazeEyeBalance, 0), 1),
            dwellMs: min(max(preferences.gazeDwellMs, 100), 600),
            hysteresisFactor: min(max(preferences.gazeHysteresis, 0.05), 0.35),
            mouseGuardSeconds: min(max(preferences.gazeMouseGuardSeconds, 0), 3.0),
            typingGuardSeconds: min(max(preferences.gazeTypingGuardSeconds, 0), 5.0),
            fps: Double(preferences.gazeFps.rawValue),
            pauseInLowPower: preferences.gazePauseInLowPowerMode,
            calibration: preferences.gazeCalibration
        )

        let cameraChanged = next.cameraID != config.cameraID
        config = next
        if cameraChanged && cameraReady {
            reconfigureCameraIfNeeded()
        }
        pushState()
        refreshPermissions()
        syncLifecycle()
    }

    func setMirrorActive(_ active: Bool) {
        guard mirrorActive != active else { return }
        mirrorActive = active
        syncLifecycle()
    }

    func requestCameraAccess() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshPermissions()
                self.refreshCameras()
                self.syncLifecycle()
            }
        }
    }

    func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilityPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    func refreshPermissions() {
        cameraAuth = AVCaptureDevice.authorizationStatus(for: .video)
        accessibilityTrusted = AXIsProcessTrusted()
    }

    func refreshCameras() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        availableCameras = discovery.devices.map { ($0.uniqueID, $0.localizedName) }
    }

    func clearCalibration() {
        config.calibration = [:]
        onCalibrationSaved?([:])
        pushState()
        syncLifecycle()
    }

    func startCalibration() {
        guard !isCalibrating else { return }
        reloadDisplays()
        guard displays.count >= 2 else {
            statusText = "Connect a second display to calibrate"
            return
        }
        refreshPermissions()
        if cameraAuth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshPermissions()
                    if granted { self.startCalibration() }
                }
            }
            return
        }
        guard cameraAuth == .authorized else {
            statusText = "Camera access required"
            return
        }

        ensureCameraConfigured()
        guard cameraReady else {
            statusText = "No camera found"
            return
        }

        isCalibrating = true
        statusText = "Calibrating…"
        runSession(true)
        processor.setCalibrating(true)

        let targets = displays
        calibrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var results = self.config.calibration
            var failed = false

            for display in targets {
                if Task.isCancelled { failed = true; break }
                let overlay = GazeCalibrationOverlay(displayID: display.id)
                CGWarpMouseCursorPosition(CGPoint(x: display.bounds.midX, y: display.bounds.midY))
                CGAssociateMouseAndMouseCursorPosition(1)

                for step in stride(from: 3, through: 1, by: -1) {
                    if Task.isCancelled { overlay.close(); failed = true; break }
                    overlay.setText("Look naturally at the dot on\n\(display.name)\n\(step)")
                    try? await Task.sleep(nanoseconds: 900_000_000)
                }
                if failed { break }

                overlay.setText("Keep looking at the dot…")
                self.processor.beginCalibrationSampling()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let samples = self.processor.finishCalibrationSampling()
                overlay.close()

                guard samples.count >= 6 else {
                    failed = true
                    break
                }
                let value = Self.median(samples)
                results[display.key] = value
                results[display.roleKey] = value
            }

            self.processor.setCalibrating(false)
            self.isCalibrating = false
            self.calibrationTask = nil

            if !failed {
                self.config.calibration = results
                self.onCalibrationSaved?(results)
                self.pushState()
                self.syncLifecycle()
            } else {
                self.syncLifecycle()
                self.statusText = "Face not detected — check lighting and try again"
            }
        }
    }

    // MARK: Lifecycle & Observers

    private func installObservers() {
        let nc = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()

        observers.append(nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadDisplays()
                self?.syncLifecycle()
            }
        })
        observers.append(nc.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncLifecycle() }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.systemSleep = true
                self?.syncLifecycle()
            }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.systemSleep = false
                self?.reloadDisplays()
                self?.syncLifecycle()
            }
        })
        observers.append(dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screenLocked = true
                self?.syncLifecycle()
            }
        })
        observers.append(dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screenLocked = false
                self?.syncLifecycle()
            }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.config.anyEnabled,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                else { return }
                self.recordActivatedApp(app)
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.interrupted = true
                self?.syncLifecycle()
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.interrupted = false
                self?.syncLifecycle()
            }
        })
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()
        for obs in observers {
            nc.removeObserver(obs)
            ws.removeObserver(obs)
            dnc.removeObserver(obs)
        }
        observers.removeAll()
    }

    private func syncLifecycle() {
        guard config.anyEnabled || isCalibrating else {
            activeDisplayName = nil
            runSession(false)
            statusText = "Off"
            return
        }
        if isCalibrating {
            statusText = "Calibrating…"
            return
        }
        if mirrorActive {
            runSession(false)
            statusText = "Paused — Mirror tab open"
            return
        }
        if systemSleep || screenLocked {
            runSession(false)
            statusText = "Paused"
            return
        }
        if config.pauseInLowPower && ProcessInfo.processInfo.isLowPowerModeEnabled {
            runSession(false)
            statusText = "Paused — Low Power Mode"
            return
        }
        if displays.count < 2 {
            activeDisplayName = nil
            runSession(false)
            statusText = "Waiting for a second display"
            return
        }
        if resolveCenters().count != displays.count {
            runSession(false)
            statusText = "Calibration needed"
            return
        }
        if cameraAuth == .notDetermined {
            statusText = "Camera permission needed"
            requestCameraAccess()
            return
        }
        guard cameraAuth == .authorized else {
            runSession(false)
            statusText = "No camera access — System Settings › Privacy › Camera"
            return
        }
        if interrupted {
            statusText = "Paused — camera in use by another app"
            return
        }

        ensureCameraConfigured()
        guard cameraReady else {
            statusText = "No camera found"
            return
        }
        runSession(true)
        if let name = activeDisplayName {
            statusText = "Active · Facing \(name)"
        } else {
            statusText = "Active on \(displays.count) displays"
        }
    }

    private func ensureCameraConfigured() {
        if cameraReady && configuredCameraID == config.cameraID { return }
        reconfigureCameraIfNeeded()
    }

    private func reconfigureCameraIfNeeded() {
        let targetID = config.cameraID
        let device: AVCaptureDevice?
        if !targetID.isEmpty, let chosen = AVCaptureDevice(uniqueID: targetID) {
            device = chosen
        } else {
            device = AVCaptureDevice.default(for: .video)
        }
        guard let device else {
            cameraReady = false
            return
        }

        let wasRunning = session.isRunning
        let session = self.session
        let processor = self.processor
        let resume = config.anyEnabled
        var ok = false
        processor.videoQueue.sync {
            if wasRunning { session.stopRunning() }
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }

            if session.canSetSessionPreset(.vga640x480) {
                session.sessionPreset = .vga640x480
            }
            if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                session.addInput(input)
            }
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(processor, queue: processor.videoQueue)
            if session.canAddOutput(output) {
                session.addOutput(output)
            }
            session.commitConfiguration()
            ok = !session.inputs.isEmpty && !session.outputs.isEmpty
            if wasRunning && ok && resume {
                session.startRunning()
            }
        }
        configuredCameraID = targetID
        cameraReady = ok
    }

    private func runSession(_ on: Bool) {
        guard cameraReady else { return }
        let session = self.session
        processor.videoQueue.async {
            if on && !session.isRunning { session.startRunning() }
            if !on && session.isRunning { session.stopRunning() }
        }
    }

    // MARK: Displays & Calibration Mapping

    private func reloadDisplays() {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else {
            displays = []
            pushState()
            return
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)

        let screenNames: [CGDirectDisplayID: String] = Dictionary(
            uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
                guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                return (num.uint32Value, screen.localizedName)
            }
        )

        let sortedIDs = ids.prefix(Int(count)).sorted { CGDisplayBounds($0).minX < CGDisplayBounds($1).minX }
        displays = sortedIDs.enumerated().map { idx, id in
            let bounds = CGDisplayBounds(id)
            let isBuiltIn = CGDisplayIsBuiltin(id) != 0
            let key = Self.displayKey(for: id, isBuiltIn: isBuiltIn)
            let roleKey = "role:\(idx)"
            let fallbackName = isBuiltIn ? "Built-in Display" : "External Display"
            return GazeDisplayInfo(
                id: id,
                key: key,
                roleKey: roleKey,
                name: screenNames[id] ?? fallbackName,
                bounds: bounds,
                isBuiltIn: isBuiltIn
            )
        }
        pushState()
    }

    private static func displayKey(for id: CGDirectDisplayID, isBuiltIn: Bool) -> String {
        if isBuiltIn { return "builtin" }
        if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
           let str = CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
        {
            return "uuid:\(str)"
        }
        return "id:\(id)"
    }

    private func resolveCenters() -> [Double] {
        var resolved: [Double] = []
        for display in displays {
            if let exact = config.calibration[display.key] {
                resolved.append(exact)
            } else if let role = config.calibration[display.roleKey] {
                resolved.append(role)
            } else {
                return []
            }
        }
        return resolved
    }

    private func pushState() {
        let cfg = config
        let ds = displays
        let cs = resolveCenters()
        let ready = ds.count >= 2 && cs.count == ds.count

        var minGap = Double.infinity
        for i in 0 ..< cs.count {
            for j in (i + 1) ..< cs.count {
                minGap = min(minGap, abs(cs[i] - cs[j]))
            }
        }
        let halfSpan = minGap.isFinite ? max(4.0, minGap / 2.0) : 12.0
        let midpoint = cs.count >= 2 ? (cs[0] + cs[1]) / 2.0 : 0.0
        let hysteresis = minGap.isFinite ? max(2.0, minGap * cfg.hysteresisFactor) : 3.0

        processor.update(
            config: cfg,
            displays: ready ? ds : [],
            centers: ready ? cs : [],
            midpoint: midpoint,
            halfSpan: halfSpan,
            hysteresis: hysteresis
        )
    }

    // MARK: Keyboard Focus (Event-Driven, Zero Polling)

    private func recordActivatedApp(_ app: NSRunningApplication) {
        let bundleID = Bundle.main.bundleIdentifier
        guard app.bundleIdentifier != bundleID, app.bundleIdentifier != "com.sidescreen.app" else { return }
        let pid = app.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }

        for window in list {
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let b = window[kCGWindowBounds as String] as? [String: Double]
            else { continue }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard rect.width >= 120, rect.height >= 80 else { continue }
            if let display = displays.max(by: { Self.overlapArea(rect, $0.bounds) < Self.overlapArea(rect, $1.bounds) }),
               Self.overlapArea(rect, display.bounds) > 0
            {
                lastActiveAppByDisplay[display.key] = (pid, rect)
                break
            }
        }
    }

    private func focusWindow(on display: GazeDisplayInfo, targetIndex: Int) {
        let trusted = AXIsProcessTrusted()
        accessibilityTrusted = trusted
        guard trusted else {
            statusText = "Accessibility permission needed for Keyboard Focus"
            processor.confirmKeyboardFocus(targetIndex: targetIndex, succeeded: false, stopRetrying: true)
            return
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            processor.confirmKeyboardFocus(targetIndex: targetIndex, succeeded: false)
            return
        }

        let systemOwners: Set<String> = [
            "Dock", "Mochy", "SideScreen", "Control Center", "Control Centre",
            "Notification Center", "Notification Centre", "Window Server",
            "WindowManager", "SystemUIServer", "Spotlight", "Wallpaper"
        ]

        let candidates: [(pid: pid_t, rect: CGRect, area: CGFloat)] = list.compactMap { window in
            let owner = window[kCGWindowOwnerName as String] as? String ?? ""
            guard !systemOwners.contains(owner),
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let b = window[kCGWindowBounds as String] as? [String: Double]
            else { return nil }
            let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha >= 0.05 else { return nil }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard rect.width >= 160, rect.height >= 120 else { return nil }
            let overlap = Self.overlapArea(rect, display.bounds)
            guard overlap >= rect.width * rect.height * 0.4 else { return nil }
            return (pid, rect, overlap)
        }

        let target: (pid: pid_t, rect: CGRect)?
        if let last = lastActiveAppByDisplay[display.key],
           let bestForLast = candidates.filter({ $0.pid == last.pid }).max(by: { $0.area < $1.area })
        {
            target = (bestForLast.pid, bestForLast.rect)
        } else if let biggest = candidates.max(by: { $0.area < $1.area }) {
            target = (biggest.pid, biggest.rect)
        } else {
            target = nil
        }

        guard let target, let app = NSRunningApplication(processIdentifier: target.pid) else {
            processor.confirmKeyboardFocus(targetIndex: targetIndex, succeeded: false)
            return
        }

        let appAX = AXUIElementCreateApplication(target.pid)

        // 1) Activate the owning app first via AX frontmost + NSRunningApplication so macOS 14+ grants focus reliably.
        AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        app.activate()

        // 2) Locate and focus the specific window occupying the target display (supports Electron/full-screen/dual-monitor apps).
        let targetWindow = bestAXWindow(for: appAX, on: display)
        if let targetWindow {
            raiseWindow(targetWindow, in: appAX)
        }

        // 3) Verify after a brief settle period that macOS actually transferred frontmost & window focus; retry once if needed.
        let pid = target.pid
        let displayKey = display.key
        let rect = target.rect
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let self else { return }

            var focusedOK = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            if !focusedOK {
                AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                app.activate()
                if let win = self.bestAXWindow(for: appAX, on: display) {
                    self.raiseWindow(win, in: appAX)
                }
                try? await Task.sleep(nanoseconds: 80_000_000)
                focusedOK = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            } else if let win = self.bestAXWindow(for: appAX, on: display) {
                // Re-assert target window if same-app activation brought a window on the other screen to the front.
                var focusedRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &focusedRef) != .success
                    || (focusedRef.map { !CFEqual($0, win) } ?? true)
                {
                    self.raiseWindow(win, in: appAX)
                }
            }

            if focusedOK {
                self.lastActiveAppByDisplay[displayKey] = (pid: pid, bounds: rect)
            }
            self.processor.confirmKeyboardFocus(targetIndex: targetIndex, succeeded: focusedOK)
        }
    }

    private func bestAXWindow(for appAX: AXUIElement, on display: GazeDisplayInfo) -> AXUIElement? {
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement]
        else { return nil }

        var bestWindow: AXUIElement?
        var bestOverlap: CGFloat = 0
        for win in axWindows {
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let posVal = posRef, let sizeVal = sizeRef
            else { continue }
            var origin = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(posVal as! AXValue, .cgPoint, &origin)
            AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
            guard size.width >= 160, size.height >= 120 else { continue }
            let rect = CGRect(origin: origin, size: size)
            let overlap = Self.overlapArea(rect, display.bounds)
            if overlap > bestOverlap {
                bestOverlap = overlap
                bestWindow = win
            }
        }
        return bestWindow
    }

    private func raiseWindow(_ win: AXUIElement, in appAX: AXUIElement) {
        AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, win)
        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    }

    private static func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        return inter.isNull ? 0 : inter.width * inter.height
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}

@MainActor
private final class GazeCalibrationOverlay {
    private var window: NSWindow?
    private let model = OverlayModel()

    final class OverlayModel: ObservableObject {
        @Published var text = ""
    }

    struct OverlayView: View {
        @ObservedObject var model: OverlayModel

        var body: some View {
            ZStack {
                Circle()
                    .fill(Color(red: 0x1B / 255.0, green: 0x91 / 255.0, blue: 0x1F / 255.0))
                    .frame(width: 28, height: 28)
                    .shadow(color: Color(red: 0x1B / 255.0, green: 0x91 / 255.0, blue: 0x1F / 255.0), radius: 14)

                Text(model.text)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .offset(y: 92)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    init(displayID: CGDirectDisplayID) {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) else { return }

        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.setFrame(screen.frame, display: true)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = NSColor.black.withAlphaComponent(0.62)
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: OverlayView(model: model))
        window.orderFrontRegardless()
        self.window = window
    }

    func setText(_ text: String) {
        model.text = text
    }

    func close() {
        window?.orderOut(nil)
        window = nil
    }
}
