import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
  private let note = UITextView()
  private let status = UILabel()
  private let save = UIButton(type: .system)
  private let cancel = UIButton(type: .system)
  private var attachments: [NSItemProvider] {
    (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
  }
  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    let title = UILabel()
    title.text = "Save to fesReview"
    title.font = .preferredFont(forTextStyle: .headline)
    title.adjustsFontForContentSizeCategory = true
    status.numberOfLines = 0
    status.text = "\(attachments.count) shared · Add an optional note"
    note.font = .preferredFont(forTextStyle: .body)
    note.adjustsFontForContentSizeCategory = true
    note.backgroundColor = .secondarySystemBackground
    note.layer.cornerRadius = 10
    note.accessibilityLabel = "Optional note"
    save.configuration = .filled()
    save.setTitle("Save to Inbox", for: .normal)
    cancel.setTitle("Cancel", for: .normal)
    cancel.addAction(UIAction { [weak self] _ in
      self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }, for: .touchUpInside)
    save.addAction(UIAction { [weak self] _ in Task { await self?.store() } }, for: .touchUpInside)
    let buttons = UIStackView(arrangedSubviews: [cancel,save])
    buttons.distribution = .fillEqually
    let stack = UIStackView(arrangedSubviews: [title,status,note,buttons])
    stack.axis = .vertical
    stack.spacing = 12
    view.addSubview(stack)
    stack.translatesAutoresizingMaskIntoConstraints = false
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: 20),
      stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20),
      stack.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
      buttons.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
    ])
  }
  private func store() async {
    guard save.isEnabled else { return }
    save.isEnabled = false
    cancel.isEnabled = false
    note.resignFirstResponder()
    note.isEditable = false
    do {
      guard let inbox = CaptureBatch.incoming else { throw IdeaFailure.storage }
      let batch = try CaptureBatch(inbox, origin: "iOS Share")
      let providers = attachments
      for (i, provider) in providers.enumerated() {
        status.text = "Saving \(i + 1) of \(providers.count)…"
        try await CaptureBatch.copy(provider, into: batch, note: note.text)
      }
      if providers.isEmpty { try batch.add(note: note.text) }
      try batch.commit()
      extensionContext?.completeRequest(returningItems: nil)
    } catch {
      status.text = error.localizedDescription
      save.isEnabled = true
      cancel.isEnabled = true
      note.isEditable = true
    }
  }
}
