import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
import UIKit
#endif

extension ConversationImageFiles.Source {
    /// A picked or dropped file: images are shown and sent as images, everything else as a file.
    public init(picked file: URL) {
        let type = UTType(filenameExtension: file.pathExtension)
        self = type?.conforms(to: .image) == true ? .file(file) : .document(file)
    }
}

extension ConversationViewModel {
    /// Attaches and puts the placeholders at the end of the message.
    public func addAttachments(_ sources: [ConversationImageFiles.Source]) {
        guard let text = attach(sources) else { return }
        let gap = draft.isEmpty || draft.last?.isWhitespace == true ? "" : " "
        draft += gap + text
    }
}

/// Every way of adding an attachment that is not a paste or a drop.
struct ConversationAttachMenu: View {
    let model: ConversationViewModel
    @State private var choosesFiles = false
    #if os(iOS)
    @State private var choosesPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var usesCamera = false
    #endif

    var body: some View {
        Menu {
            #if os(iOS)
            Button("Photo Library", systemImage: "photo.on.rectangle") { choosesPhotos = true }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Take Photo", systemImage: "camera") { usesCamera = true }
            }
            if UIPasteboard.general.hasImages {
                Button("Paste Image", systemImage: "doc.on.clipboard") { pasteImages() }
            }
            #endif
            Button("Files", systemImage: "folder") { choosesFiles = true }
        } label: {
            ConversationChipLabel(caption: nil, value: "Attach")
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityIdentifier("conversation-attach")
        .accessibilityLabel("Attach images or files")
        .fileImporter(isPresented: $choosesFiles, allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let files): attachScoped(files)
            case .failure(let error):
                model.actionError = "The files could not be added. \(error.localizedDescription)"
            }
        }
        #if os(iOS)
        .photosPicker(isPresented: $choosesPhotos, selection: $picked,
                      maxSelectionCount: ConversationViewModel.imageLimit, matching: .images)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { await add(items) }
        }
        .fullScreenCover(isPresented: $usesCamera) {
            ConversationCamera { image in
                usesCamera = false
                guard let image else { return }
                guard let data = image.jpegData(compressionQuality: 0.9) else {
                    model.actionError = "The photo could not be added."
                    return
                }
                model.addAttachments([.data(data)])
            }
            .ignoresSafeArea()
        }
        #endif
    }

    /// The picker's access has to be held while the files are copied.
    private func attachScoped(_ files: [URL]) {
        let scoped = files.filter { $0.startAccessingSecurityScopedResource() }
        defer { for file in scoped { file.stopAccessingSecurityScopedResource() } }
        // Images are read in the background, so they are read now while access is held.
        var sources: [ConversationImageFiles.Source] = []
        for file in files {
            let source = ConversationImageFiles.Source(picked: file)
            guard case .file = source else {
                sources.append(source)
                continue
            }
            do { sources.append(.data(try Data(contentsOf: file, options: .mappedIfSafe))) }
            catch {
                model.actionError = "\(file.lastPathComponent) could not be added. \(error.localizedDescription)"
            }
        }
        model.addAttachments(sources)
    }

    #if os(iOS)
    private func pasteImages() {
        model.addAttachments((UIPasteboard.general.images ?? []).compactMap { $0.pngData().map { .data($0) } })
    }

    private func add(_ items: [PhotosPickerItem]) async {
        var sources: [ConversationImageFiles.Source] = []
        do {
            for item in items {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw ConversationImageFiles.Problem.notAnImage
                }
                sources.append(.data(data))
            }
        } catch {
            model.actionError = "The photos could not be added. \(error.localizedDescription)"
            return
        }
        model.addAttachments(sources)
    }
    #endif
}

#if os(iOS)
private struct ConversationCamera: UIViewControllerRepresentable {
    let finish: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let finish: (UIImage?) -> Void

        init(finish: @escaping (UIImage?) -> Void) { self.finish = finish }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }
    }
}
#endif
