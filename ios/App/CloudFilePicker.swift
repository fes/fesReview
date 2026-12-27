import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let fesReviewPackage = UTType(exportedAs: "com.feslabs.fesreview.review-package", conformingTo: .data)
}

struct FileRequest: Identifiable {
    enum Action {
        case library, movie, link, copy
        case export(SharedArchive)
    }
    let action: Action
    let id = UUID()
    init(_ action: Action) { self.action = action }
}

// An import by copy also works with providers that don't implement open-in-place.
struct CloudFilePicker: UIViewControllerRepresentable {
    let request: FileRequest
    let completion: (URL?) -> Void

    func makeCoordinator() -> Delegate { Delegate(completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker: UIDocumentPickerViewController
        switch request.action {
        case .export(let archive):
            picker = UIDocumentPickerViewController(forExporting: [archive.url], asCopy: true)
        case .library:
            picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [.movie, .fesReviewPackage, .zip], asCopy: true)
        case .movie:
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [.movie], asCopy: true)
        case .link:
            picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [.fesReviewPackage, .zip], asCopy: false)
        case .copy:
            picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [.fesReviewPackage, .zip], asCopy: true)
        }
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Delegate: NSObject, UIDocumentPickerDelegate {
        let complete: (URL?) -> Void
        init(_ complete: @escaping (URL?) -> Void) { self.complete = complete }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(nil) }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            complete(urls.first)
        }
    }
}

// Ask Files for a persistent directory grant or a downloaded copy. The latter
// works even when the provider doesn't support editing/opening in place.
struct ReviewFilePicker: UIViewControllerRepresentable {
    enum Mode: String, Identifiable {
        case folder, libraryAudio, individual
        var id: String { rawValue }
    }
    let mode: Mode
    let library: String?
    let completion: (URL?) -> Void

    func makeCoordinator() -> CloudFilePicker.Delegate { .init(completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType]
        switch mode {
        case .folder: types = [.folder]
        case .libraryAudio: types = [.zip]
        case .individual: types = [.zip, .wav]
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: mode != .folder)
        picker.directoryURL = ReviewLibraryFolder.startingLocation(library)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
