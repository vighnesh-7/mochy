import AppKit
import SwiftUI

struct IdeaBinPanel: View {
    @ObservedObject var ideas: IdeaStore
    @FocusState private var focus: Field?

    private enum Field { case title, content }

    var body: some View {
        VStack(spacing: 0) {
            form
            if ideas.items.isEmpty {
                VStack(spacing: 6) {
                    CognitionMark(size: 22).foregroundStyle(Island.tertiary)
                    Text("No Ideas Yet").font(.system(size: 13, weight: .semibold)).foregroundStyle(Island.primary)
                    Text("Add a title and press Return.").font(.system(size: 11.5)).foregroundStyle(Island.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 12)
            } else {
                IdeaDivider()
                    .padding(.top, 16)
                    .padding(.bottom, 12)
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 4) {
                        ForEach(ideas.items) { IdeaCard(item: $0, ideas: ideas) }
                    }
                }
            }
        }
        .onAppear { focus = .title }
        .onChange(of: focus) { _, field in
            ideas.contentFocused = field == .content
        }
    }

    private var form: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                TextField("Title", text: $ideas.draftTitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Island.primary)
                    .lineLimit(1)
                    .focused($focus, equals: .title)
                    .onSubmit { ideas.submit() }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                StarRating(value: ideas.draftStars, interactive: true) { ideas.setStars($0) }
                    .layoutPriority(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Island.card))

            HStack(spacing: 8) {
                TextField("Note or paste", text: $ideas.draftContent)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Island.primary)
                    .lineLimit(1)
                    .focused($focus, equals: .content)
                    .onSubmit { ideas.submit() }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                if let image = ideas.draftImage {
                    DraftImageChip(image: image) { ideas.draftImage = nil }
                }
                Button("Clear") { ideas.clearDraft() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ideas.hasDraft ? Island.secondary : Island.tertiary)
                    .disabled(!ideas.hasDraft)
                    .help("Clear Form")
                    .accessibilityLabel("Clear Form")
                Button("Add") { ideas.submit() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ideas.draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Island.tertiary : Island.focus)
                    .disabled(ideas.draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Island.card))
        }
    }
}

private struct DraftImageChip: View {
    let image: NSImage
    let remove: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Island.primary, Color.black.opacity(0.72))
            }
            .buttonStyle(.plain)
            .offset(x: 5, y: -5)
            .accessibilityLabel("Remove Image")
        }
        .frame(width: 26, height: 26)
    }
}

private struct IdeaCard: View {
    let item: IdeaItem
    @ObservedObject var ideas: IdeaStore
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Island.primary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if item.imageFileName != nil {
                        IdeaMediaMark(size: 13)
                            .foregroundStyle(Island.secondary)
                    }
                    StarRating(value: item.stars, interactive: false, onSelect: { _ in })
                }
                if let content = item.content, !content.isEmpty {
                    Text(content)
                        .font(.system(size: 12))
                        .foregroundStyle(Island.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if hovering {
                IslandIconButton(symbol: "trash", label: "Delete", size: 22) { ideas.delete(item) }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? Island.cardHover : Island.card))
        .onHover { hovering = $0 }
    }
}

private struct IdeaDivider: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: geo.size.width, y: 0))
            }
            .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
        }
        .frame(height: 1)
        .padding(.horizontal, 6)
    }
}

struct CognitionMark: View {
    var size: CGFloat = 14

    var body: some View {
        Image(systemName: "brain.head.profile")
            .font(.system(size: size, weight: .semibold))
            .frame(width: size, height: size)
    }
}

struct IdeaMediaMark: View {
    var size: CGFloat = 13

    var body: some View {
        Image(systemName: "photo.on.rectangle.angled")
            .font(.system(size: size, weight: .semibold))
            .frame(width: size, height: size)
    }
}

private struct StarRating: View {
    let value: Int
    var interactive: Bool
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(1 ... 5, id: \.self) { star in
                let mark = Image(systemName: star <= value ? "star.fill" : "star")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(star <= value ? Color.yellow : Island.tertiary)
                    .frame(width: 14, height: 14)
                if interactive {
                    Button { onSelect(star) } label: { mark }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(star) Star\(star == 1 ? "" : "s")")
                } else {
                    mark.accessibilityHidden(true)
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: interactive ? .contain : .ignore)
        .accessibilityLabel(interactive ? "Rating" : "\(value) of 5 stars")
    }
}
