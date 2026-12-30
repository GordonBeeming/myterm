import Foundation
import MyTermCore

/// An image pasted into the message being written. The text says where it goes, and an image whose
/// placeholder is not in the text is not part of the message.
public struct ConversationAttachedImage: Hashable, Sendable, Identifiable {
    /// A number is used again once its image is removed, and a copy still being written must not
    /// land in the image that has it next.
    public let id = UUID()
    public let number: Int
    /// nil until its copy has been written.
    public internal(set) var path: String?

    public var name: String { "Image \(number)" }
    var placeholder: String { Self.placeholder(name) }

    static func placeholder(_ name: String) -> String { "[\(name)]" }
}

extension ConversationViewModel {
    static let imageLimit = 10
    static let tooManyImages = "A message can have up to \(imageLimit) images."

    /// The images the message has now.
    public var draftImages: [ConversationAttachedImage] {
        attachedImages.isEmpty ? [] : attachedImages.filter { draft.contains($0.placeholder) }
    }

    var isPreparingImages: Bool { draftImages.contains { $0.path == nil } }

    var sendableImages: [ConversationImage] {
        draftImages.compactMap { image in image.path.map { ConversationImage(name: image.name, path: $0) } }
    }

    /// Takes the images and returns the text that stands for them, to be typed at the cursor. Nil
    /// when they cannot be taken. Their copies are written in the background.
    func attach(_ sources: [ConversationImageFiles.Source]) -> String? {
        guard let imageFiles, !sources.isEmpty else { return nil }
        guard draftImages.count + sources.count <= Self.imageLimit else {
            actionError = Self.tooManyImages
            return nil
        }
        var text = ""
        for source in sources {
            let image = ConversationAttachedImage(number: nextImageNumber)
            attachedImages.append(image)
            text += image.placeholder + " "
            Task { await prepare(image, from: source, in: imageFiles) }
        }
        return text
    }

    private var nextImageNumber: Int { (attachedImages.map(\.number).max() ?? 0) + 1 }

    private func prepare(_ image: ConversationAttachedImage, from source: ConversationImageFiles.Source,
                         in files: ConversationImageFiles) async {
        do {
            let path = try await files.save(source).path
            let holder = holder(of: image)
            guard let index = holder.attachedImages.firstIndex(where: { $0.id == image.id }) else { return }
            holder.attachedImages[index].path = path
        } catch {
            let holder = holder(of: image)
            guard holder.attachedImages.contains(where: { $0.id == image.id }) else { return }
            holder.removeImage(image)
            holder.actionError = "\(image.name) could not be added. \(error.localizedDescription)"
        }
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

    /// Takes over the message another pane state was being written in, with its images. A copy
    /// still being made is finished by the pane state that started it, for this one.
    public func takeDraft(from other: ConversationViewModel) {
        draft = other.draft
        attachedImages = other.draftImages
        for image in attachedImages where image.path == nil { other.imageHeirs[image.id] = self }
        other.attachedImages = []
        other.draft = ""
    }

    /// Attaches a message's images again, and returns its text with any renamed whose name the
    /// message being written has since used.
    func reattach(_ images: [ConversationImage], to text: String) -> String {
        guard imageFiles != nil else { return text }
        var text = text
        var next = max(nextImageNumber, (images.compactMap(Self.imageNumber).max() ?? 0) + 1)
        for image in images {
            var number = Self.imageNumber(image)
            if number == nil || attachedImages.contains(where: { $0.number == number }) {
                number = next
                next += 1
            }
            guard let number else { continue }
            let attached = ConversationAttachedImage(number: number, path: image.path)
            text = text.replacingOccurrences(
                of: ConversationAttachedImage.placeholder(image.name), with: attached.placeholder)
            attachedImages.append(attached)
        }
        return text
    }

    private static func imageNumber(_ image: ConversationImage) -> Int? {
        guard image.name.hasPrefix("Image ") else { return nil }
        return Int(image.name.dropFirst("Image ".count)).flatMap { $0 > 0 ? $0 : nil }
    }
}
