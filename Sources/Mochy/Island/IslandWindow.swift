import AppKit
import Combine
import SwiftUI

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// AppKit otherwise slides a borderless panel down onto the visible frame, which leaves it stuck under the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class IslandHostingView<Content: View>: NSHostingView<Content> {
    private weak var model: AppModel?
    var islandRectInWindow: (() -> NSRect)?

    init(rootView: Content, model: AppModel) {
        self.model = model
        super.init(rootView: rootView)
        registerForDraggedTypes([
            .fileURL,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @available(*, unavailable)
    required init(rootView: Content) { fatalError() }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    private enum DropTarget {
        case shelf, airDrop, general
    }

    private func target(at point: NSPoint) -> DropTarget? {
        guard let model else { return nil }
        if model.isExpanded && model.tab == .shelf {
            if model.airDropDropRect.contains(point) { return .airDrop }
            if model.shelfDropRect.contains(point) { return .shelf }
            return nil
        }
        if let rect = islandRectInWindow?(), rect.insetBy(dx: -8, dy: -8).contains(point) {
            return .general
        }
        return nil
    }

    private func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty
        {
            return urls.map(\.standardizedFileURL)
        }
        if let paths = pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String],
           !paths.isEmpty
        {
            return paths.map { URL(fileURLWithPath: $0).standardizedFileURL }
        }
        return []
    }

    private func updateTargeting(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let model else { return [] }
        let urls = fileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else {
            clearTargeting()
            return []
        }
        let point = convert(sender.draggingLocation, from: nil)
        if !model.isExpanded, model.prefs.openShelfOnFileDrag,
           let rect = islandRectInWindow?(), rect.insetBy(dx: -24, dy: -20).contains(point)
        {
            model.fileDragActive = true
            model.expand(tab: .shelf)
        }
        switch target(at: point) {
        case .airDrop:
            model.airDropDropTargeted = true
            model.shelfDropTargeted = false
            return .copy
        case .shelf:
            model.shelfDropTargeted = true
            model.airDropDropTargeted = false
            return .copy
        case .general:
            model.shelfDropTargeted = true
            model.airDropDropTargeted = false
            return .copy
        case nil:
            clearTargeting()
            return []
        }
    }

    private func clearTargeting() {
        model?.shelfDropTargeted = false
        model?.airDropDropTargeted = false
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateTargeting(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateTargeting(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        clearTargeting()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        clearTargeting()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let model else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        let resolvedTarget = target(at: point)
        let urls = fileURLs(from: sender.draggingPasteboard)
        clearTargeting()
        guard let resolvedTarget, !urls.isEmpty else { return false }

        switch resolvedTarget {
        case .airDrop:
            var external: [URL] = []
            for url in urls {
                if let shelfItemID = model.shelf.shelfItemID(forDragURL: url) {
                    withAnimation { model.shelf.moveShelfItemToAirDrop(shelfItemID) }
                } else if !FileTools.isDragStagingURL(url) {
                    external.append(url)
                }
            }
            if !external.isEmpty {
                withAnimation { model.shelf.stageForAirDrop(external) }
            }
        case .shelf, .general:
            let external = urls.filter { !FileTools.isDragStagingURL($0) }
            if !external.isEmpty {
                model.addToShelf(external)
            }
        }
        return true
    }
}

/// Owns the island window: placement over the notch, click-through outside the island,
/// hover open and close, file-drag detection, and keyboard focus.
@MainActor
final class IslandController {
    /// Large enough for the biggest panel plus its shadow; everything outside the island passes clicks through.
    private static let canvas = CGSize(width: 1100, height: 420)

    private let model: AppModel
    private var panel: IslandPanel
    private let host: IslandHostingView<AnyView>
    private var monitors: [Any] = []
    private var menuObservers: [NSObjectProtocol] = []
    private var bag = Set<AnyCancellable>()
    private var openWork: DispatchWorkItem?
    private var closeWork: DispatchWorkItem?
    private var idleWork: DispatchWorkItem?
    /// Hover-close only applies once the pointer has been inside the open island,
    /// so an island opened from the keyboard doesn't close under a pointer that never arrived.
    private var pointerVisited = false
    private var dragChangeCount = NSPasteboard(name: .drag).changeCount
    private var screen: NSScreen?
    /// A fullscreen app owns the display, so the notch stays out of the way.
    private var hiddenForFullscreen = false
    /// Window-list scans are expensive. Reuse the last answer until the pointer nears the notch or a space changes.
    private var fullscreenCached = false
    private var fullscreenChecked = Date.distantPast
    private var rejoinWork: DispatchWorkItem?
    private var verifySpaceWork: DispatchWorkItem?
    private var fullscreenRecheckWork: DispatchWorkItem?
    private var lastReattachAt = Date.distantPast
    private var hoverWatch: Timer?

    init(model: AppModel) {
        self.model = model
        let host = IslandHostingView(rootView: AnyView(IslandRoot().environmentObject(model)), model: model)
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = NSRect(origin: .zero, size: Self.canvas)
        host.autoresizingMask = [.width, .height]
        self.host = host

        let initialPanel = Self.makePanel()
        self.panel = initialPanel
        host.islandRectInWindow = { [weak self] in
            guard let self else { return .zero }
            let screenRect = self.islandRect
            let winRect = self.panel.convertFromScreen(screenRect)
            return self.host.convert(winRect, from: nil)
        }
        initialPanel.contentView = host
        applySharing()

        place(refreshFullscreen: true)
        installMonitors()
        observeModel()
    }

    private static func makePanel() -> IslandPanel {
        let panel = IslandPanel(
            contentRect: NSRect(origin: .zero, size: canvas),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        // fullScreenAuxiliary lets the panel follow every Space. A real fullscreen app still hides it below.
        panel.collectionBehavior = spaceBehavior
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = true
        return panel
    }

    func teardown() {
        hoverWatch?.invalidate()
        hoverWatch = nil
        rejoinWork?.cancel()
        rejoinWork = nil
        verifySpaceWork?.cancel()
        verifySpaceWork = nil
        fullscreenRecheckWork?.cancel()
        fullscreenRecheckWork = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        menuObservers.forEach(NotificationCenter.default.removeObserver)
        menuObservers.removeAll()
        panel.orderOut(nil)
    }

    // MARK: Placement

    func place(refreshFullscreen: Bool = false) {
        guard let target = chooseScreen() else { return }
        screen = target
        let geometry = NotchGeometry.of(target)
        if model.notch != geometry { model.notch = geometry }
        let frame = target.frame
        panel.setFrame(NSRect(x: frame.midX - Self.canvas.width / 2, y: frame.maxY - Self.canvas.height, width: Self.canvas.width, height: Self.canvas.height), display: true)
        applyFullscreen(refresh: refreshFullscreen)
        if !hiddenForFullscreen { showOnEverySpace() }
    }

    /// Stay on every desktop. `moveToActiveSpace` pins the panel to one Space, which is why a later desktop switch left it behind until relaunch.
    private static let spaceBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

    private func showOnEverySpace(force: Bool = false) {
        guard !hiddenForFullscreen else {
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            return
        }
        if panel.collectionBehavior != Self.spaceBehavior {
            panel.collectionBehavior = Self.spaceBehavior
        }
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        if !panel.isOnActiveSpace {
            reattachToActiveSpace()
        } else if force {
            panel.orderFrontRegardless()
        }
        updateClickThrough(NSEvent.mouseLocation)
    }

    /// Detaches a Space-pinned panel from its stale Space and moves it to the active Space before restoring all-space membership.
    private func reattachToActiveSpace(bypassCooldown: Bool = false) {
        let now = Date()
        guard bypassCooldown || now.timeIntervalSince(lastReattachAt) > 0.35 else { return }
        lastReattachAt = now
        rejoinWork?.cancel()

        if panel.isKeyWindow {
            panel.resignKey()
        }
        panel.orderOut(nil)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rejoinWork = nil
            guard !self.hiddenForFullscreen else { return }
            self.panel.collectionBehavior = Self.spaceBehavior
            if !self.panel.isVisible || !self.panel.isOnActiveSpace {
                self.rebuildPanel()
            }
            self.updateClickThrough(NSEvent.mouseLocation)
        }
        rejoinWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// Last-resort recovery if WindowServer refuses to unbind an old CGWindowID from a stale Space.
    private func rebuildPanel() {
        let oldPanel = panel
        let wasKey = oldPanel.isKeyWindow
        if wasKey { oldPanel.resignKey() }
        oldPanel.contentView = nil
        oldPanel.orderOut(nil)

        let fresh = Self.makePanel()
        panel = fresh
        applySharing()
        if let target = chooseScreen() {
            screen = target
            let frame = target.frame
            fresh.setFrame(NSRect(x: frame.midX - Self.canvas.width / 2, y: frame.maxY - Self.canvas.height, width: Self.canvas.width, height: Self.canvas.height), display: true)
        }
        fresh.contentView = host
        fresh.orderFrontRegardless()
        if wasKey { fresh.makeKey() }
    }

    /// Space changes can leave the panel one menu-bar height too low or pinned to an older screen. Put it back on the notch.
    private func snapToNotchIfNeeded() {
        guard !hiddenForFullscreen, let target = chooseScreen() else { return }
        let top = target.frame.maxY
        if screen?.frame != target.frame || abs(panel.frame.maxY - top) > 1 || abs(panel.frame.midX - target.frame.midX) > 1 {
            place(refreshFullscreen: true)
        }
    }

    private func chooseScreen() -> NSScreen? {
        let all = NSScreen.screens
        guard !all.isEmpty else { return nil }
        let screens = all.filter { model.prefs.islandScreen.matches($0) }
        let pool = screens.isEmpty ? all : screens
        let followPointer = (model.prefs.followPointerDisplay || model.prefs.islandScreen == .all)
            && !(model.prefs.gazeCursorFollow && !model.prefs.gazeIslandFollowsCursor)
        if followPointer,
           let pointer = pool.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
        {
            return pointer
        }
        return pool.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? pool[0]
    }

    /// The island's current target rectangle in screen coordinates, including the concave shoulders.
    private var islandRect: NSRect {
        guard let frame = screen?.frame else { return .zero }
        let size = model.islandBodySize
        let width = size.width + 2 * model.cornerRadii.top
        return NSRect(x: frame.midX - width / 2, y: frame.maxY - size.height, width: width, height: size.height)
    }

    private var hoverRect: NSRect {
        if model.isExpanded || model.alert != nil { return islandRect.insetBy(dx: -4, dy: -4) }
        // Keep the collapsed trigger aligned with the visible notch/pill so hovering Chrome tabs below the menu bar never expands it.
        // NSRect.contains excludes maxY, so extend +4 above frame.maxY to catch the top pixel edge.
        guard let frame = screen?.frame else { return .zero }
        let rect = islandRect
        let width = max(rect.width, model.notch.width + 2 * model.cornerRadii.top)
        let height = max(rect.height, model.notch.height)
        return NSRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height + 4)
    }

    /// Where a hover may open the island. An alert hangs below the notch; that banner is for its own buttons.
    private var openHoverRect: NSRect {
        guard !model.isExpanded, model.alert != nil, let frame = screen?.frame else { return hoverRect }
        let height = max(model.notch.height, 22)
        let width = model.notch.width + 2 * model.cornerRadii.top
        return NSRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height + 4)
    }

    /// Fullscreen apps cover the display. The island stays hidden, and moving toward the camera does not open it.
    private func applyFullscreen(refresh: Bool = false) {
        if refresh { fullscreenChecked = .distantPast }
        let hide = screenIsFullscreen()
        if hide {
            hiddenForFullscreen = true
            openWork?.cancel()
            openWork = nil
            if model.isExpanded { model.collapse() }
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
        } else if hiddenForFullscreen {
            hiddenForFullscreen = false
            showOnEverySpace(force: true)
        }
    }

    private func screenIsFullscreen() -> Bool {
        let now = Date()
        let nearTop = NSEvent.mouseLocation.y > (screen?.frame.maxY ?? 0) - 96
        let limit: TimeInterval = hiddenForFullscreen ? 1.0 : (nearTop ? 0.5 : 2.0)
        if now.timeIntervalSince(fullscreenChecked) < limit { return fullscreenCached }
        fullscreenCached = measureFullscreen()
        fullscreenChecked = now
        return fullscreenCached
    }

    private func measureFullscreen() -> Bool {
        guard let screen,
              let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }

        let display = screen.frame
        // Desktop, menu bar, and wallpaper windows reach the top of the display. Only normal app windows count.
        let systemOwners: Set<String> = [
            "Dock", "Mochy", "Control Center", "Notification Center", "Window Server",
            "WindowManager", "SystemUIServer", "Spotlight", "Wallpaper", "ControlCenter"
        ]

        var hasMenubarWindow = false
        var unionsByPID: [Int32: NSRect] = [:]

        for window in list {
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any] else { continue }
            func amount(_ key: String) -> CGFloat {
                (bounds[key] as? NSNumber)?.doubleValue ?? 0
            }
            let width = amount("Width")
            let height = amount("Height")
            let rect = NSRect(
                x: amount("X"),
                y: primary.frame.maxY - amount("Y") - height,
                width: width,
                height: height
            )

            let owner = window[kCGWindowOwnerName as String] as? String ?? ""
            let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if owner == "Window Server", layer == 24, height > 0 {
                let menuOverlap = rect.intersection(display.insetBy(dx: -4, dy: -4))
                if !menuOverlap.isNull && menuOverlap.width >= display.width * 0.4 {
                    hasMenubarWindow = true
                }
                continue
            }

            if systemOwners.contains(owner) || layer != 0 { continue }
            let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha < 0.05 || width < 120 || height < 24 { continue }

            let intersection = rect.intersection(display)
            guard !intersection.isNull else { continue }
            let area = rect.width * rect.height
            guard area > 0, (intersection.width * intersection.height) >= area * 0.45 else { continue }

            let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
            if let existing = unionsByPID[pid] {
                unionsByPID[pid] = existing.union(intersection)
            } else {
                unionsByPID[pid] = intersection
            }
        }

        let notchTop = screen.safeAreaInsets.top
        let usableTop = display.maxY - notchTop
        for unionRect in unionsByPID.values {
            let fullWidth = unionRect.width >= display.width - 16
            let coversBottom = unionRect.minY <= display.minY + 8
            guard fullWidth, coversBottom else { continue }

            let coversFullHeight = unionRect.height >= display.height - 16
            if coversFullHeight { return true }

            // Native fullscreen on notched MacBooks spans from screen bottom up to safeAreaInsets.top (menu bar hidden).
            let coversNotchFullscreen = notchTop > 0
                && unionRect.maxY >= usableTop - 6
                && unionRect.height >= display.height - notchTop - 16
            if coversNotchFullscreen && (!hasMenubarWindow || hiddenForFullscreen) {
                return true
            }
        }
        return false
    }

    private func updateClickThrough(_ point: NSPoint) {
        let ignore = !islandRect.insetBy(dx: -2, dy: -2).contains(point)
        if panel.ignoresMouseEvents != ignore { panel.ignoresMouseEvents = ignore }
    }

    // MARK: Pointer

    private func installMonitors() {
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.pointerMoved(dragging: event.type == .leftMouseDragged) }
        }) { monitors.append(global) }
        // A global mouse monitor can stop arriving after sleep or a long session. This only acts while the pointer is near the menu bar.
        let hoverWatch = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let target = self.chooseScreen() else { return }
                guard NSEvent.mouseLocation.y > target.frame.maxY - 90 else { return }
                self.snapToNotchIfNeeded()
                let dragging = (NSEvent.pressedMouseButtons & 1) != 0
                self.pointerMoved(dragging: dragging)
            }
        }
        hoverWatch.tolerance = 0.03
        RunLoop.main.add(hoverWatch, forMode: .common)
        self.hoverWatch = hoverWatch
        if let local = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.pointerMoved(dragging: event.type == .leftMouseDragged) }
            return event
        }) { monitors.append(local) }

        if let down = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.clickedOutside() }
        }) { monitors.append(down) }
        let began = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.menuTracking = true
                self?.cancelClose()
            }
        }
        let ended = NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.menuTracking = self.menuWindowOpen()
                if !self.model.menuTracking { self.scheduleCloseIfNeeded() }
            }
        }
        menuObservers.append(contentsOf: [began, ended])
        if let localDown = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown, handler: { [weak self] event in
            MainActor.assumeIsolated {
                self?.dragChangeCount = NSPasteboard(name: .drag).changeCount
                if self?.model.isExpanded == true { self?.focusIsland() }
            }
            return event
        }) { monitors.append(localDown) }

        if let scroll = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            let dy = event.scrollingDeltaY
            let dx = event.scrollingDeltaX
            let handled = MainActor.assumeIsolated { self?.swipeIsland(deltaY: dy, deltaX: dx) ?? false }
            return handled ? nil : event
        }) { monitors.append(scroll) }
        if let globalScroll = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            let dy = event.scrollingDeltaY
            let dx = event.scrollingDeltaX
            MainActor.assumeIsolated { _ = self?.swipeIsland(deltaY: dy, deltaX: dx) }
        }) { monitors.append(globalScroll) }
        let space = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.spaceChanged()
            }
        }
        let active = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyFullscreen(refresh: true)
                self?.scheduleFullscreenRecheck(after: 0.75)
            }
        }
        let wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        }
        let screensWake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        }
        let policyRestored = NotificationCenter.default.addObserver(forName: Self.spaceSyncNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        }
        menuObservers.append(contentsOf: [space, active, wake, screensWake, policyRestored])

        if let up = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.dragEnded() }
        }) { monitors.append(up) }

        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self else { return event }
            let code = event.keyCode
            let number = event.window?.windowNumber
            let characters = event.charactersIgnoringModifiers ?? ""
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let handled = MainActor.assumeIsolated {
                if self.ideaBinPaste(code: code, flags: flags) { return true }
                if self.editingCommand(code: code, flags: flags) { return true }
                let closePreview = code == 13
                    && flags.subtracting([.command, .control]).isEmpty
                    && (flags.contains(.control) || flags.contains(.command))
                if closePreview, FileTools.closeQuickLook() { return true }
                if code == 53, let number, self.escapePressed(inWindow: number) { return true }
                if self.commandKey(code: code, characters: characters, flags: flags, window: number) { return true }
                return self.snippetKey(characters, flags: flags, window: number)
            }
            return handled ? nil : event
        }) { monitors.append(keys) }
    }

    private func escapePressed(inWindow number: Int) -> Bool {
        guard number == panel.windowNumber else { return false }
        if model.paletteOpen { model.paletteOpen = false } else { model.collapse() }
        return true
    }

    /// Two-finger swipe over the island: up collapses, down expands.
    private func swipeIsland(deltaY: CGFloat, deltaX: CGFloat) -> Bool {
        guard !hiddenForFullscreen else { return false }
        guard hoverRect.contains(NSEvent.mouseLocation) else { return false }
        guard abs(deltaY) > 10, abs(deltaY) > abs(deltaX) * 1.2 else { return false }
        // A list scroll in Clipboard is the same gesture as swipe-up. Leave that scroll alone.
        if deltaY < 0, model.isExpanded, model.tab == .clipboard || model.tab == .ideaBin { return false }
        if deltaY < 0 {
            guard model.isExpanded, !model.pinned, !model.menuTracking else { return false }
            model.collapse()
            if model.prefs.hapticFeedback { hapticHover() }
            return true
        }
        guard !model.isExpanded else { return false }
        model.expand()
        if model.prefs.hapticFeedback { hapticHover() }
        return true
    }

    /// Idea Bin keeps image and plain-text pastes in the content field. The Edit-menu paste below would drop the image.
    private func ideaBinPaste(code: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard code == 9, flags == .command || flags == .control else { return false }
        guard model.tab == .ideaBin, model.ideas.contentFocused else { return false }
        return model.ideas.pasteFromGeneralPasteboard(clipboard: model.clipboard)
    }

    /// Cmd-V, Cmd-C, Cmd-X and Cmd-A. An agent app has no Edit menu, so text fields never receive these on their own.
    private func editingCommand(code: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard flags.contains(.command), flags.isDisjoint(with: [.control, .option]) else { return false }
        let action: Selector
        switch code {
        case 9: action = #selector(NSText.paste(_:))
        case 8: action = #selector(NSText.copy(_:))
        case 7: action = #selector(NSText.cut(_:))
        case 0: action = #selector(NSText.selectAll(_:))
        default: return false
        }
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        guard responder is NSTextView || responder is NSTextField else { return false }
        return NSApp.sendAction(action, to: nil, from: nil)
    }

    private func commandKey(code: UInt16, characters: String, flags: NSEvent.ModifierFlags, window: Int?) -> Bool {
        guard window == panel.windowNumber, panel.isKeyWindow else { return false }
        let command = flags.contains(.command)
        let control = flags.contains(.control)
        guard command || control else { return false }
        let letter = characters.lowercased()
        if letter == "w" || code == 13 {
            model.collapse()
            return true
        }
        if letter == "q" || code == 12 {
            NSApp.terminate(nil)
            return true
        }
        if command, code == 43 || letter == "," {
            model.collapse()
            model.openSettings?()
            return true
        }
        return false
    }

    private func focusIsland() {
        rememberFrontApp()
        panel.makeKey()
    }

    func applySharing() {
        panel.sharingType = model.prefs.hideIslandFromScreenshots ? .none : .readWrite
    }

    /// Keys 1–9 paste clipboard snippets while that tab is open. 1 is the newest copy.
    private func snippetKey(_ characters: String, flags: NSEvent.ModifierFlags, window: Int?) -> Bool {
        guard window == panel.windowNumber else { return false }
        guard model.isExpanded, model.tab == .clipboard, !model.paletteOpen else { return false }
        if panel.firstResponder is NSTextView { return false }
        guard flags.isDisjoint(with: [.command, .control, .option]) else { return false }
        guard characters.count == 1, let slot = Int(characters), (1 ... 9).contains(slot) else { return false }
        model.pasteClipboard(slot: slot)
        return true
    }

    private func rememberFrontApp() {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier != Bundle.main.bundleIdentifier
        else { return }
        model.previousFrontApp = front
    }

    private func pointerMoved(dragging: Bool) {
        let point = NSEvent.mouseLocation
        applyFullscreen()
        if hiddenForFullscreen {
            openWork?.cancel()
            openWork = nil
            panel.ignoresMouseEvents = true
            return
        }
        if !panel.isOnActiveSpace { showOnEverySpace(force: true) }
        let followPointer = (model.prefs.followPointerDisplay || model.prefs.islandScreen == .all)
            && !(model.prefs.gazeCursorFollow && !model.prefs.gazeIslandFollowsCursor)
        if followPointer, !model.isExpanded, let screen, !NSMouseInRect(point, screen.frame, false) {
            place(refreshFullscreen: true)
        }
        updateClickThrough(point)
        if dragging { detectFileDrag(at: point) }

        if openHoverRect.contains(point), model.alert?.persistsUntilHover == true {
            model.dismissAlert()
        }
        if model.isExpanded, hoverRect.contains(point) {
            cancelClose()
            pointerVisited = true
            resetIdleTimer()
        } else if openHoverRect.contains(point), model.prefs.openOnHover, !dragging {
            cancelClose()
            if openWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.openWork = nil
                    self.applyFullscreen(refresh: true)
                    guard !self.hiddenForFullscreen else { return }
                    guard self.openHoverRect.contains(NSEvent.mouseLocation), !self.model.isExpanded else { return }
                    self.pointerVisited = true
                    self.model.expand()
                    if self.model.prefs.hapticFeedback { hapticHover() }
                }
                openWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + model.prefs.hoverDelay, execute: work)
            }
        } else if hoverRect.contains(point) {
            // The pointer is on the alert banner or dragging over it. Keep Reveal and Dismiss clickable.
            openWork?.cancel()
            openWork = nil
            cancelClose()
        } else if menuWindowOpen() {
            model.menuTracking = true
            cancelClose()
        } else {
            openWork?.cancel()
            openWork = nil
            scheduleCloseIfNeeded()
        }
    }

    private func menuWindowOpen() -> Bool {
        NSApp.windows.contains { window in
            guard window.isVisible else { return false }
            let name = window.className
            return name.contains("NSMenu") || name.contains("ContextMenu")
        }
    }

    private func scheduleCloseIfNeeded() {
        guard model.tab != .ideaBin else { return }
        guard model.isExpanded, pointerVisited, model.prefs.closeOnMouseExit, !model.pinned, !model.paletteOpen, !model.fileDragActive, !model.menuTracking, closeWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.closeWork = nil
            guard !self.model.menuTracking, !self.hoverRect.contains(NSEvent.mouseLocation), !self.model.pinned, !self.model.paletteOpen, !self.panel.isKeyWindow || !self.model.wantsKeyboard else { return }
            self.model.collapse()
        }
        closeWork = work
        let away = model.prefs.idleTimeoutAway
        let delay = away > 0 ? away : model.prefs.closeDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelClose() {
        closeWork?.cancel()
        closeWork = nil
    }

    private func resetIdleTimer() {
        idleWork?.cancel()
        idleWork = nil
        guard model.tab != .ideaBin else { return }
        let timeout = model.prefs.idleTimeout
        guard timeout > 0, model.isExpanded, !model.pinned, !model.menuTracking else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.model.isExpanded, !self.model.pinned, !self.model.menuTracking else { return }
            self.model.collapse()
        }
        idleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    /// Clicks in other apps arrive here; a click outside the open island closes it unless it's pinned.
    private func clickedOutside() {
        dragChangeCount = NSPasteboard(name: .drag).changeCount
        guard model.tab != .ideaBin else { return }
        guard model.isExpanded, !model.pinned, !model.menuTracking, !islandRect.contains(NSEvent.mouseLocation) else { return }
        model.collapse()
    }

    private func detectFileDrag(at point: NSPoint) {
        guard model.prefs.openShelfOnFileDrag, !model.fileDragActive else { return }
        let pasteboard = NSPasteboard(name: .drag)
        guard pasteboard.changeCount != dragChangeCount,
              pasteboard.types?.contains(.fileURL) == true,
              islandRect.insetBy(dx: -40, dy: -30).contains(point)
        else { return }
        model.fileDragActive = true
        pointerVisited = true
        model.expand(tab: .shelf)
    }

    private func dragEnded() {
        guard model.fileDragActive else { return }
        model.fileDragActive = false
        dragChangeCount = NSPasteboard(name: .drag).changeCount
        if !hoverRect.contains(NSEvent.mouseLocation) { scheduleCloseIfNeeded() }
    }

    // MARK: Model

    private func observeModel() {
        model.$isExpanded
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] expanded in self?.expansionChanged(expanded) }
            .store(in: &bag)

        model.$focusRequest
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.model.isExpanded else { return }
                self.rememberFrontApp()
                self.panel.makeKey()
            }
            .store(in: &bag)

        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.updateClickThrough(NSEvent.mouseLocation) }
            .store(in: &bag)

        model.$alert
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.applyFullscreen(refresh: true)
                if !self.hiddenForFullscreen {
                    self.showOnEverySpace(force: true)
                }
            }
            .store(in: &bag)

        model.$tab
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] tab in
                guard let self, self.model.isExpanded else { return }
                if tab == .ideaBin {
                    self.cancelClose()
                    self.idleWork?.cancel()
                    self.idleWork = nil
                }
                guard tab == .clipboard || tab == .ideaBin else { return }
                self.rememberFrontApp()
                self.panel.makeKey()
            }
            .store(in: &bag)

        model.$prefs
            .map { ($0.followPointerDisplay, $0.islandScreen) }
            .removeDuplicates { $0 == $1 }
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.place() }
            .store(in: &bag)

        model.$prefs
            .map(\.hideIslandFromScreenshots)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applySharing() }
            .store(in: &bag)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.place(refreshFullscreen: true) }
            .store(in: &bag)
    }

    static let spaceSyncNotification = Notification.Name("dev.mochy.spaceSync")

    private func spaceChanged() {
        fullscreenChecked = .distantPast
        place(refreshFullscreen: true)
        verifySpaceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.verifySpaceWork = nil
            self.applyFullscreen(refresh: true)
            guard !self.hiddenForFullscreen else { return }
            if !self.panel.isVisible || !self.panel.isOnActiveSpace {
                self.reattachToActiveSpace(bypassCooldown: true)
            }
        }
        verifySpaceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        scheduleFullscreenRecheck(after: 0.85)
    }

    private func scheduleFullscreenRecheck(after delay: TimeInterval) {
        fullscreenRecheckWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.fullscreenRecheckWork = nil
                self.applyFullscreen(refresh: true)
            }
        }
        fullscreenRecheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func expansionChanged(_ expanded: Bool) {
        cancelClose()
        openWork?.cancel()
        openWork = nil
        if expanded {
            applyFullscreen(refresh: true)
            if hiddenForFullscreen {
                model.collapse()
                return
            }
            if let target = chooseScreen(), target.frame != screen?.frame {
                place(refreshFullscreen: false)
            }
            if !panel.isOnActiveSpace {
                reattachToActiveSpace(bypassCooldown: true)
            } else {
                showOnEverySpace(force: true)
            }
            if model.wantsKeyboard || model.tab == .clipboard || model.tab == .ideaBin {
                rememberFrontApp()
                panel.makeKey()
            }
            if hoverRect.contains(NSEvent.mouseLocation) { pointerVisited = true }
            resetIdleTimer()
        } else {
            pointerVisited = false
            idleWork?.cancel()
            idleWork = nil
            if panel.isKeyWindow {
                // Ordering out here dropped the panel off every desktop except the one it was closed on.
                panel.resignKey()
                if NSApp.isActive, !model.keepApplicationFocus, let front = model.previousFrontApp, front.bundleIdentifier != Bundle.main.bundleIdentifier {
                    front.activate()
                }
            }
        }
        if hiddenForFullscreen {
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            return
        }
        updateClickThrough(NSEvent.mouseLocation)
    }
}
