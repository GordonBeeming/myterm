import ImageIO
import MyTermCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// The images of the message being written, above its text.
struct ConversationDraftImages: View {
    let model: ConversationViewModel

    var body: some View {
        ConversationFlowLayout(spacing: Theme.Spacing.sm) {
            ForEach(model.draftImages) { image in
                HStack(spacing: Theme.Spacing.sm) {
                    ConversationThumbnail(path: image.path, size: 40)
                    Text(image.name)
                        .conversationFont(ConversationMetrics.small)
                        .foregroundStyle(Theme.textSecondary)
                    Button { model.removeImage(image) } label: {
                        Image(systemName: "xmark")
                            .imageScale(.small)
                            .foregroundStyle(Theme.textSecondary)
                            .frame(minWidth: ConversationMetrics.target, minHeight: ConversationMetrics.target)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(image.name)")
                }
                .padding(Theme.Spacing.xs)
                .conversationCard(radius: Theme.Radius.control, border: Theme.hairline)
            }
        }
    }
}

/// The images that went with a message. Away from the server's computer there is only their name.
struct ConversationMessageImages: View {
    let model: ConversationViewModel
    let images: [ConversationImage]
    var size: CGFloat = 96

    var body: some View {
        // Wrapping takes the full width, which would pull a few images away from their message.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.sm) { thumbnails }
            ConversationFlowLayout(spacing: Theme.Spacing.sm) { thumbnails }
        }
    }

    private var thumbnails: some View {
        ForEach(images, id: \.self) { image in
            if model.imageFiles == nil {
                Label(image.name, systemImage: "photo")
                    .conversationFont(ConversationMetrics.small)
                    .foregroundStyle(Theme.textSecondary)
            } else if let openFile = model.openFile {
                Button { openFile(image.path) } label: { ConversationThumbnail(path: image.path, size: size) }
                    .buttonStyle(.plain)
                    .help(image.name)
                    .accessibilityLabel("Open \(image.name)")
            } else {
                ConversationThumbnail(path: image.path, size: size).accessibilityLabel(image.name)
            }
        }
    }
}

struct ConversationThumbnail: View {
    /// nil while the file is still being written.
    let path: String?
    let size: CGFloat
    @State private var image: CGImage?
    @State private var isMissing = false

    var body: some View {
        ZStack {
            Theme.controlFill
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else if isMissing {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(Theme.textTertiary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.chip))
        .contentShape(Rectangle())
        .task(id: path) {
            guard let path else { return }
            // Three pixels to the point covers every screen, and the longer side is the one cut off.
            let edge = Int(size * 3)
            image = await Task.detached(priority: .userInitiated) {
                CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
                    .flatMap { ConversationImageFiles.thumbnail(of: $0, edge: edge) }
            }.value
            isMissing = image == nil
        }
    }
}

#if os(macOS)
/// Takes a paste of images before the text field, which would put in a file's path or nothing.
struct ConversationImagePaste: ViewModifier {
    let model: ConversationViewModel
    let isFocused: Bool

    func body(content: Content) -> some View {
        content.background(ConversationPasteWatcher(model: model, isFocused: isFocused))
    }

    /// What a paste would attach; empty when it is an ordinary paste.
    static func images(on pasteboard: NSPasteboard) -> [ConversationImageFiles.Source] {
        let files = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty {
            return files.allSatisfy(isImage) ? files.map { .file($0) } : []
        }
        // Text copied from a document can come with a picture of itself. An image copied from a
        // web page can come with its address.
        if let text = pasteboard.string(forType: .string), text != pasteboard.string(forType: .URL) { return [] }
        let types = [UTType.png, .jpeg, .tiff, .heic].map { NSPasteboard.PasteboardType($0.identifier) }
        guard let type = pasteboard.availableType(from: types), let data = pasteboard.data(forType: type) else {
            return []
        }
        return [.data(data)]
    }

    private static func isImage(_ file: URL) -> Bool {
        let type = (try? file.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: file.pathExtension)
        return type?.conforms(to: .image) == true
    }

    /// False leaves the paste to the text field.
    @MainActor
    static func paste(from pasteboard: NSPasteboard, into field: NSTextView, model: ConversationViewModel) -> Bool {
        guard model.imageFiles != nil, field.isEditable else { return false }
        let images = images(on: pasteboard)
        guard !images.isEmpty else { return false }
        if let text = model.attach(images) {
            field.insertText(text, replacementRange: field.selectedRange())
        }
        return true
    }
}

/// The menu's Paste takes the key before the field is offered it, so it is watched for.
private struct ConversationPasteWatcher: NSViewRepresentable {
    let model: ConversationViewModel
    let isFocused: Bool

    func makeNSView(context: Context) -> WatchingView { WatchingView() }

    func updateNSView(_ view: WatchingView, context: Context) {
        view.model = model
        view.isWatching = isFocused
    }

    static func dismantleNSView(_ view: WatchingView, coordinator: ()) {
        view.isWatching = false
    }

    final class WatchingView: NSView {
        var model: ConversationViewModel?
        private var monitor: Any?

        var isWatching = false {
            didSet {
                guard isWatching != oldValue else { return }
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = !isWatching ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    self?.takes(event) == true ? nil : event
                }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func takes(_ event: NSEvent) -> Bool {
            guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "v",
                  let window, event.window === window, let model,
                  let field = window.firstResponder as? NSTextView else { return false }
            return ConversationImagePaste.paste(from: .general, into: field, model: model)
        }
    }
}
#endif
