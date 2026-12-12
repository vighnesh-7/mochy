import AppKit
import Foundation
import QuickLookThumbnailing
import UniformTypeIdentifiers

struct ShelfItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let added: Date
    var name: String { url.lastPathComponent }
}

struct AirDropItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let ownsFile: Bool
    var name: String { url.lastPathComponent }

    var isMedia: Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .audio)
    }
}

/// Files staged in the notch. Mochy keeps its own copy, so clearing the shelf never touches originals.
@MainActor
final class ShelfService: ObservableObject {
    @Published private(set) var items: [ShelfItem] = []
    @Published private(set) var thumbnails: [String: NSImage] = [:]
    @Published private(set) var airDropItems: [AirDropItem] = []
    @Published private(set) var airDropThumbnails: [String: NSImage] = [:]
    @Published private(set) var lastError: String?
    private var airDropSession: AirDropSession?
    private var draggedShelfMap: [URL: String] = [:]

    private var root: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mochy/Shelf", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var airDropStageRoot: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mochy/AirDropStage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func load() {
        let fm = FileManager.default
        if airDropItems.isEmpty {
            try? fm.removeItem(at: airDropStageRoot)
        }
        let slots = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
        items = slots.compactMap { slot -> ShelfItem? in
            guard let file = (try? fm.contentsOfDirectory(at: slot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?.first else { return nil }
            let created = (try? slot.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return ShelfItem(id: slot.lastPathComponent, url: file, added: created)
        }
        .sorted { $0.added > $1.added }
        items.forEach(makeThumbnail)
    }

    @discardableResult
    func add(_ urls: [URL]) -> Int {
        var added = 0
        for url in urls where url.isFileURL && !FileTools.isDragStagingURL(url) {
            let slot = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: slot.appendingPathComponent(url.lastPathComponent))
                added += 1
            } catch {
                try? FileManager.default.removeItem(at: slot)
                lastError = "Couldn’t add \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
        load()
        return added
    }

    func remove(_ item: ShelfItem) {
        try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent())
        thumbnails[item.id] = nil
        load()
    }

    func prune(lifetime: ShelfLifetime) {
        guard let seconds = lifetime.seconds else { return }
        let cutoff = Date().addingTimeInterval(-seconds)
        let stale = items.filter { $0.added < cutoff }
        guard !stale.isEmpty else { return }
        for item in stale {
            try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent())
            thumbnails[item.id] = nil
        }
        load()
    }

    func clear() {
        items.forEach { try? FileManager.default.removeItem(at: $0.url.deletingLastPathComponent()) }
        thumbnails.removeAll()
        load()
    }

    func open(_ item: ShelfItem) { NSWorkspace.shared.open(item.url) }
    func reveal(_ item: ShelfItem) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
    func report(_ message: String) { lastError = message }

    func registerShelfDrag(stagedURL: URL, itemID: String) {
        draggedShelfMap[stagedURL.standardizedFileURL] = itemID
    }

    func shelfItemID(forDragURL url: URL) -> String? {
        draggedShelfMap[url.standardizedFileURL]
    }

    func unregisterShelfDrag(stagedURL: URL) {
        let key = stagedURL.standardizedFileURL
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.draggedShelfMap.removeValue(forKey: key)
        }
    }

    /// Stages external files directly inside the AirDrop queue without adding them to the shelf.
    func stageForAirDrop(_ urls: [URL]) {
        var existing = Set(airDropItems.map { $0.url.standardizedFileURL })
        var added: [AirDropItem] = []
        for url in urls where url.isFileURL && !FileTools.isDragStagingURL(url) {
            let clean = url.standardizedFileURL
            guard FileManager.default.fileExists(atPath: clean.path), existing.insert(clean).inserted else { continue }
            added.append(AirDropItem(id: UUID().uuidString, url: clean, ownsFile: false))
        }
        guard !added.isEmpty else { return }
        airDropItems.append(contentsOf: added)
        added.forEach(makeAirDropThumbnail)
    }

    /// Moves a shelf item into the AirDrop queue so it leaves the shelf while keeping its file on disk until sent.
    func moveShelfItemToAirDrop(_ itemID: String) {
        guard let item = items.first(where: { $0.id == itemID }) else { return }
        let stageID = UUID().uuidString
        let slot = airDropStageRoot.appendingPathComponent(stageID, isDirectory: true)
        let dest = slot.appendingPathComponent(item.name)
        do {
            try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
            do {
                try FileManager.default.moveItem(at: item.url, to: dest)
            } catch {
                try FileManager.default.copyItem(at: item.url, to: dest)
            }
        } catch {
            try? FileManager.default.removeItem(at: slot)
            lastError = "Couldn’t move \(item.name) to AirDrop: \(error.localizedDescription)"
            return
        }
        let existingThumb = thumbnails[item.id]
        remove(item)
        let staged = AirDropItem(id: stageID, url: dest.standardizedFileURL, ownsFile: true)
        airDropItems.append(staged)
        if let existingThumb {
            airDropThumbnails[staged.id] = existingThumb
        } else {
            makeAirDropThumbnail(staged)
        }
    }

    func removeAirDropItem(_ item: AirDropItem) {
        if item.ownsFile {
            try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent())
        }
        airDropItems.removeAll { $0.id == item.id }
        airDropThumbnails[item.id] = nil
    }

    func clearAirDrop() {
        for item in airDropItems where item.ownsFile {
            try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent())
        }
        airDropItems.removeAll()
        airDropThumbnails.removeAll()
    }

    var canAirDrop: Bool {
        NSSharingService(named: .sendViaAirDrop)?.canPerform(withItems: items.map(\.url)) ?? false
    }

    /// Opens the system AirDrop picker for the given files.
    func airDrop(_ urls: [URL], completion: ((Bool) -> Void)? = nil) {
        lastError = nil
        let fileURLs = urls
            .filter(\.isFileURL)
            .map(\.standardizedFileURL)
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !fileURLs.isEmpty, let service = NSSharingService(named: .sendViaAirDrop) else {
            lastError = "AirDrop isn’t available on this Mac."
            completion?(false)
            return
        }
        guard service.canPerform(withItems: fileURLs) else {
            lastError = "Turn on Wi-Fi and Bluetooth to use AirDrop."
            completion?(false)
            return
        }
        airDropSession?.tearDown()
        let session = AirDropSession(service: service) { [weak self] sent, errorMessage in
            Task { @MainActor in
                if let errorMessage { self?.lastError = errorMessage }
                self?.airDropSession = nil
                completion?(sent)
            }
        }
        airDropSession = session
        session.perform(with: fileURLs)
    }

    private func makeThumbnail(_ item: ShelfItem) {
        guard thumbnails[item.id] == nil else { return }
        generateThumbnail(for: item.url, size: 224) { [weak self] image in
            self?.thumbnails[item.id] = image
        }
    }

    private func makeAirDropThumbnail(_ item: AirDropItem) {
        guard airDropThumbnails[item.id] == nil else { return }
        generateThumbnail(for: item.url, size: 120) { [weak self] image in
            self?.airDropThumbnails[item.id] = image
        }
    }

    private func generateThumbnail(for url: URL, size: CGFloat, assign: @escaping @MainActor (NSImage) -> Void) {
        assign(NSWorkspace.shared.icon(forFile: url.path))
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: size, height: size),
            scale: NSScreen.main?.backingScaleFactor ?? 2,
            representationTypes: .thumbnail
        )
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            guard let image = representation?.nsImage else { return }
            Task { @MainActor in assign(image) }
        }
    }
}

/// Watches the screenshot folder so new captures can land on the shelf.
@MainActor
final class ScreenshotWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var known = Set<String>()
    private var knownIDs: Set<FileIdentity> = []
    var onScreenshot: ((URL) -> Void)?

    var folder: URL {
        let configured = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
        if let configured, !configured.isEmpty {
            return URL(fileURLWithPath: (configured as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    func start() {
        stop()
        let initial = listing()
        known = Set(initial)
        knownIDs.removeAll()
        for name in initial where !name.hasPrefix(".") {
            let path = folder.appendingPathComponent(name).path
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
               let id = FileIdentity.of(path)
            {
                knownIDs.insert(id)
            }
        }
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in Task { @MainActor in self?.scan() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    private func listing() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    private func scan() {
        let now = listing()
        for name in now where !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            let isNewName = !known.contains(name)
            let isNewFile = FileIdentity.of(url.path).map { knownIDs.insert($0).inserted } ?? true
            guard isNewName && isNewFile else { continue }
            let lower = name.lowercased()
            guard lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".heic") || lower.hasSuffix(".mov") else { continue }
            guard lower.hasPrefix("screenshot") || lower.hasPrefix("screen shot") || lower.hasPrefix("screen recording") else { continue }
            onScreenshot?(url)
        }
        known = Set(now)
    }
}

private final class AirDropHostWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Hosts AirDrop with a real key window and temporary regular activation so macOS device discovery works from an accessory app.
@MainActor
private final class AirDropSession: NSObject, NSSharingServiceDelegate {
    private let service: NSSharingService
    private let hostWindow: AirDropHostWindow
    private let onFinish: (Bool, String?) -> Void
    private var previousPolicy: NSApplication.ActivationPolicy?
    private var completed = false

    init(service: NSSharingService, onFinish: @escaping (Bool, String?) -> Void) {
        self.service = service
        self.onFinish = onFinish
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let size = NSSize(width: 420, height: 320)
        let frame = NSRect(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        let window = AirDropHostWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        self.hostWindow = window
        super.init()
        service.delegate = self
    }

    func perform(with urls: [URL]) {
        previousPolicy = NSApp.activationPolicy()
        if previousPolicy != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        hostWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Run after the island collapse and activation policy change settle on the main run loop.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.completed else { return }
            self.hostWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.service.perform(withItems: urls)
        }
    }

    func tearDown() {
        guard !completed else { return }
        completed = true
        service.delegate = nil
        hostWindow.orderOut(nil)
        if let previousPolicy, NSApp.activationPolicy() != previousPolicy {
            NSApp.setActivationPolicy(previousPolicy)
            NotificationCenter.default.post(name: IslandController.spaceSyncNotification, object: nil)
        }
        previousPolicy = nil
    }

    private func finish(sent: Bool, errorMessage: String?) {
        guard !completed else { return }
        tearDown()
        onFinish(sent, errorMessage)
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, sourceWindowForShareItems items: [Any], sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>) -> NSWindow? {
        sharingContentScope.pointee = .item
        return MainActor.assumeIsolated { hostWindow }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        Task { @MainActor in self.finish(sent: true, errorMessage: nil) }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        let nsError = error as NSError
        let cancelled = nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
        let message = cancelled ? nil : error.localizedDescription
        Task { @MainActor in self.finish(sent: false, errorMessage: message) }
    }
}
