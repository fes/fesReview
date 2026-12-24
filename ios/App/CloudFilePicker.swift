import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let fesReviewPackage = UTType(exportedAs: "com.feslabs.fesreview.review-package", conformingTo: .data)
}

struct FileRequest: Identifiable {
    enum Action {
        case movie, link, copy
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
