import Foundation
import MyTermCore

/// An image or file attached to the message being written. The text says where it goes, and one
/// whose placeholder is not in the text is not part of the message.
public struct ConversationAttachedImage: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable { case image, file }

    /// A number is used again once its attachment is removed, and a copy still being made must not
    /// land in the one that has it next.
    public let id = UUID()
    public let number: Int
    public var kind: Kind = .image
    /// nil until it is where the agent can read it.
    public internal(set) var path: String?
    /// The file's own name, to show on its chip.
    public internal(set) var fileName: String?
    /// How much has reached the server.
    public internal(set) var progress: Double = 0
    /// Why it did not get there. It stays in the message until it is retried or removed.
    public internal(set) var failure: String?
    /// Kept until the upload succeeds, for a retry.
    var source: ConversationImageFiles.Source?

    public var name: String { "\(kind == .image ? "Image" : "File") \(number)" }
    var placeholder: String { Self.placeholder(name) }

    static func placeholder(_ name: String) -> String { "[\(name)]" }
}

/// Files travel as lines at the end of a message, which every agent and server already takes.
/// Images do too on a server too old to take them from another computer.
enum ConversationFileLines {
    static func compose(_ text: String, files: [ConversationImage]) -> String {
        guard !files.isEmpty else { return text }
        return text + "\n\n" + files.map { "[\($0.name)] is \($0.path)" }.joined(separator: "\n")
    }

    struct Parts {
        var text: String
        var files: [ConversationImage] = []
        var images: [ConversationImage] { files.filter { $0.name.hasPrefix("Image ") } }
        var documents: [ConversationImage] { files.filter { $0.name.hasPrefix("File ") } }
    }

    /// The message without its attachment lines, and what they named.
    static func split(_ message: String) -> Parts {
        var lines = message.components(separatedBy: "\n")
        var files: [ConversationImage] = []
        while let line = lines.last, let file = file(line) {
            files.insert(file, at: 0)
            lines.removeLast()
        }
        guard !files.isEmpty, lines.last?.isEmpty == true else { return Parts(text: message) }
        lines.removeLast()
        return Parts(text: lines.joined(separator: "\n"), files: files)
    }

    private static func file(_ line: String) -> ConversationImage? {
        guard line.hasPrefix("["), let end = line.range(of: "] is /") else { return nil }
        let name = String(line[line.index(after: line.startIndex)..<end.lowerBound])
        let words = name.split(separator: " ")
        guard words.count == 2, words[0] == "File" || words[0] == "Image", Int(words[1]) != nil else { return nil }
        return ConversationImage(name: name, path: "/" + line[end.upperBound...])
    }
}

extension ConversationViewModel {
    static let imageLimit = 10
    /// A server with this takes, as images, paths it chose for another computer's uploads.
    static let uploadedImagesFeature = "uploadedImages"

    var sendsImagesAsText: Bool {
        imageFiles?.sendsElsewhere == true && !session.supports(Self.uploadedImagesFeature)
    }
    static let tooManyImages = "A message can have up to \(imageLimit) attachments."

    /// The attachments the message has now.
    public var draftImages: [ConversationAttachedImage] {
        attachedImages.isEmpty ? [] : attachedImages.filter { draft.contains($0.placeholder) }
    }

    var isPreparingImages: Bool { draftImages.contains { $0.path == nil } }

    var sendableImages: [ConversationImage] { sendable(.image) }

    var sendableFiles: [ConversationImage] { sendable(.file) }

    private func sendable(_ kind: ConversationAttachedImage.Kind) -> [ConversationImage] {
        draftImages.filter { $0.kind == kind }.compactMap { attachment in
            attachment.path.map { ConversationImage(name: attachment.name, path: $0) }
        }
    }

    /// Takes the attachments and returns the text that stands for them, to be typed at the cursor.
    /// Nil when they cannot be taken. Their copies are made in the background.
    public func attach(_ sources: [ConversationImageFiles.Source]) -> String? {
        guard let imageFiles, !sources.isEmpty else { return nil }
        guard draftImages.count + sources.count <= Self.imageLimit else {
            actionError = Self.tooManyImages
            return nil
        }
        var text = ""
        for var source in sources {
            var kind = ConversationAttachedImage.Kind.image
            var fileName: String?
            if case .document(let file) = source {
                kind = .file
                fileName = file.lastPathComponent
                do { source = .document(try imageFiles.stage(file)) }
                catch {
                    actionError = "\(file.lastPathComponent) could not be added. \(error.localizedDescription)"
                    continue
                }
            }
            var attachment = ConversationAttachedImage(number: nextNumber(kind), kind: kind)
            attachment.fileName = fileName
            attachment.source = source
            attachedImages.append(attachment)
            text += attachment.placeholder + " "
            start(attachment, in: imageFiles)
        }
        return text.isEmpty ? nil : text
    }

    private func nextNumber(_ kind: ConversationAttachedImage.Kind) -> Int {
        (attachedImages.filter { $0.kind == kind }.map(\.number).max() ?? 0) + 1
    }

    /// Tries one failed upload again, leaving the others and the text alone.
    public func retryAttachment(_ id: UUID) {
        guard let imageFiles, let index = attachedImages.firstIndex(where: { $0.id == id }),
              attachedImages[index].failure != nil else { return }
        attachedImages[index].failure = nil
        attachedImages[index].progress = 0
        start(attachedImages[index], in: imageFiles)
    }

    /// For when the connection is back.
    public func retryFailedAttachments() {
        for attachment in attachedImages where attachment.failure != nil { retryAttachment(attachment.id) }
    }

    private func start(_ attachment: ConversationAttachedImage, in files: ConversationImageFiles) {
        guard let source = attachment.source else { return }
        let conversation = conversationID
        Task { await prepare(attachment, from: source, conversation: conversation, in: files) }
    }

    private func prepare(_ image: ConversationAttachedImage, from source: ConversationImageFiles.Source,
                         conversation: String?, in files: ConversationImageFiles) async {
        do {
            let id = image.id
            let path = try await files.save(source, conversation: conversation) { [weak self] fraction in
                Task { @MainActor [weak self] in self?.update(id, progress: fraction) }
            }.path
            let holder = holder(of: image)
            guard let index = holder.attachedImages.firstIndex(where: { $0.id == image.id }) else { return }
            holder.attachedImages[index].path = path
            holder.attachedImages[index].source = nil
        } catch {
            let holder = holder(of: image)
            guard let index = holder.attachedImages.firstIndex(where: { $0.id == image.id }) else { return }
            // Trying again cannot help with something that is not a readable image.
            if files.sendsElsewhere, !(error is ConversationImageFiles.Problem) {
                holder.attachedImages[index].failure = error.localizedDescription
            } else {
                holder.removeImage(image)
                holder.actionError = "\(image.name) could not be added. \(error.localizedDescription)"
            }
        }
    }

    private func update(_ id: UUID, progress: Double) {
        var holder = self
        while let next = holder.imageHeirs[id] { holder = next }
        guard let index = holder.attachedImages.firstIndex(where: { $0.id == id && $0.path == nil }) else { return }
        holder.attachedImages[index].progress = progress
    }

    private func holder(of image: ConversationAttachedImage) -> ConversationViewModel {
        var holder = self
        while let next = holder.imageHeirs.removeValue(forKey: image.id) { holder = next }
        return holder
    }

    /// Takes the image, and what stands for it, out of the message.
    public func removeImage(_ image: ConversationAttachedImage) {
        caret = nil
        draft = draft
            .replacingOccurrences(of: image.placeholder + " ", with: "")
            .replacingOccurrences(of: image.placeholder, with: "")
        attachedImages.removeAll { $0.id == image.id }
    }

    /// The attachments of the draft, for an app that keeps drafts past this pane state.
    public var heldAttachments: [ConversationAttachedImage] { draftImages }

    /// Puts back what `heldAttachments` gave. What had not finished uploading is sent again.
    public func restoreAttachments(_ attachments: [ConversationAttachedImage]) {
        guard let imageFiles, attachedImages.isEmpty else { return }
        attachedImages = attachments
        for index in attachedImages.indices where attachedImages[index].path == nil {
            attachedImages[index].failure = nil
            start(attachedImages[index], in: imageFiles)
        }
    }

    /// Takes over the message another pane state was being written in, with its images. A copy
    /// still being made is finished by the pane state that started it, for this one.
    public func takeDraft(from other: ConversationViewModel) {
        draft = other.draft
        attachedImages = other.draftImages
        for image in attachedImages where image.path == nil { other.imageHeirs[image.id] = self }
        other.attachedImages = []
        other.draft = ""
    }

    /// Attaches a message's attachments again, and returns its text with any renamed whose name
    /// the message being written has since used.
    func reattach(_ images: [ConversationImage], to text: String) -> String {
        guard imageFiles != nil else { return text }
        var text = text
        for image in images {
            let kind: ConversationAttachedImage.Kind = image.name.hasPrefix("File ") ? .file : .image
            var number = Self.number(image, of: kind)
            if number == nil || attachedImages.contains(where: { $0.kind == kind && $0.number == number }) {
                let incoming = images.compactMap { Self.number($0, of: kind) }.max() ?? 0
                number = max(nextNumber(kind), incoming + 1)
            }
            guard let number else { continue }
            var attached = ConversationAttachedImage(number: number, kind: kind, path: image.path)
            if kind == .file { attached.fileName = (image.path as NSString).lastPathComponent }
            text = text.replacingOccurrences(
                of: ConversationAttachedImage.placeholder(image.name), with: attached.placeholder)
            attachedImages.append(attached)
        }
        return text
    }

    private static func number(_ image: ConversationImage, of kind: ConversationAttachedImage.Kind) -> Int? {
        let prefix = kind == .image ? "Image " : "File "
        guard image.name.hasPrefix(prefix) else { return nil }
        return Int(image.name.dropFirst(prefix.count)).flatMap { $0 > 0 ? $0 : nil }
    }
}
