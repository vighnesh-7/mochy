import AppKit
import Foundation
import UniformTypeIdentifiers

struct IdeaItem: Identifiable, Equatable, Codable {
    var id = UUID()
    var title: String
    var stars: Int
    var content: String?
    var imageFileName: String?
    var created = Date()
}

@MainActor
final class IdeaStore: ObservableObject {
    @Published private(set) var items: [IdeaItem] = []
    @Published var draftTitle = ""
    @Published var draftStars = 0
    @Published var draftContent = ""
    @Published var draftImage: NSImage?
    /// True while the content field, not the title, owns the keyboard.
    @Published var contentFocused = false
    var onAdded: (() -> Void)?

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.dateFormat = "MMM d, yyyy"
        return formatter
    }()

    private var supportDirectory: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mochy", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private var databaseURL: URL { supportDirectory.appendingPathComponent("idea_bin.json") }

    private var mediaDirectory: URL {
        let directory = supportDirectory.appendingPathComponent("IdeaBinMedia", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func load() {
        guard let data = try? Data(contentsOf: databaseURL),
              let decoded = try? JSONDecoder().decode([IdeaItem].self, from: data) else { return }
        items = decoded
    }

    func imageURL(for item: IdeaItem) -> URL? {
        guard let name = item.imageFileName else { return nil }
        let url = mediaDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func formattedDate(_ date: Date) -> String {
        Self.dateFormatter.string(from: date)
    }

    var hasDraft: Bool {
        !draftTitle.isEmpty || draftStars > 0 || !draftContent.isEmpty || draftImage != nil
    }

    func clearDraft() {
        draftTitle = ""
        draftStars = 0
        draftContent = ""
        draftImage = nil
    }

    func setStars(_ star: Int) {
        draftStars = draftStars == star ? 0 : min(max(star, 0), 5)
    }

    /// Image data wins over styled text. A string paste is stored as plain text.
    func pasteFromGeneralPasteboard(clipboard: ClipboardService) -> Bool {
        let board = NSPasteboard.general
        if let image = Self.image(on: board) ?? Self.image(from: clipboard, matching: board) {
            draftImage = image
            return true
        }
        guard let text = board.string(forType: .string) else { return false }
        let plain = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: " ")
        draftContent += plain
        return true
    }

    func submit() {
        let title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let note = draftContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = UUID()
        let stars = min(max(draftStars, 0), 5)
        let encoded = draftImage.flatMap(Self.encoded)
        draftTitle = ""
        draftStars = 0
        draftContent = ""
        draftImage = nil
        let fileName = encoded.map { "\(id.uuidString).\($0.fileExtension)" }
        let directory = mediaDirectory
        let payload = encoded?.data
        Task { [weak self] in
            if let fileName, let payload {
                try? payload.write(to: directory.appendingPathComponent(fileName), options: .atomic)
            }
            await MainActor.run {
                guard let self else { return }
                let item = IdeaItem(
                    id: id,
                    title: title,
                    stars: stars,
                    content: note.isEmpty ? nil : note,
                    imageFileName: fileName,
                    created: Date()
                )
                self.items.insert(item, at: 0)
                self.persist()
                self.onAdded?()
            }
        }
    }

    func delete(_ item: IdeaItem) {
        let removed = items.contains { $0.id == item.id }
        items.removeAll { $0.id == item.id }
        guard removed else { return }
        persist()
        if let name = item.imageFileName {
            try? FileManager.default.removeItem(at: mediaDirectory.appendingPathComponent(name))
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: databaseURL, options: .atomic)
    }

    private static func image(on board: NSPasteboard) -> NSImage? {
        for type in [NSPasteboard.PasteboardType.tiff, .png] {
            if let data = board.data(forType: type), let image = NSImage(data: data), image.size.width > 0 {
                return image
            }
        }
        guard let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return nil }
        return urls.compactMap(imageFile).first
    }

    /// Clipboard history keeps file paths, not image bytes. Use the newest one when it is the thing just copied.
    private static func image(from clipboard: ClipboardService, matching board: NSPasteboard) -> NSImage? {
        guard let latest = clipboard.items.max(by: { $0.copiedAt < $1.copiedAt }), latest.kind == .file else { return nil }
        let paths = latest.text.split(separator: "\n").map(String.init)
        guard let path = paths.first else { return nil }
        let pasted = board.string(forType: .string)
        guard pasted == nil || pasted == path || pasted == latest.text else { return nil }
        return imageFile(URL(fileURLWithPath: path))
    }

    private static func imageFile(_ url: URL) -> NSImage? {
        guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) else { return nil }
        guard let image = NSImage(contentsOf: url), image.size.width > 0 else { return nil }
        return image
    }

    private static func encoded(_ image: NSImage) -> (data: Data, fileExtension: String)? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let maxEdge = 1600.0
        let scale = min(1, maxEdge / Double(max(source.width, source.height)))
        let width = max(1, Int((Double(source.width) * scale).rounded()))
        let height = max(1, Int((Double(source.height) * scale).rounded()))
        let alpha: Bool = {
            switch source.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: return false
            default: return true
            }
        }()
        let info: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: info.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: scaled)
        if alpha, let png = rep.representation(using: .png, properties: [:]) {
            return (png, "png")
        }
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) {
            return (jpeg, "jpg")
        }
        return nil
    }
}
