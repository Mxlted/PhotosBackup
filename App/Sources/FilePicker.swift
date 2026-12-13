import SwiftUI
import UniformTypeIdentifiers

/// Files arrive as local copies. Folders must be opened in place so the app
/// can show a preview before copying the selected media.
struct FilePicker: UIViewControllerRepresentable {
    enum Mode: String, Identifiable {
        case files, folder
        var id: String { rawValue }
    }
    let mode: Mode
    var onPicked: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = mode == .folder ? [.folder] : [.image, .movie]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: mode == .files)
        picker.allowsMultipleSelection = mode == .files
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPicked: ([URL]) -> Void
        init(onPicked: @escaping ([URL]) -> Void) { self.onPicked = onPicked }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPicked(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onPicked([]) }
    }
}
