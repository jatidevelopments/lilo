import AppKit

@MainActor
final class JanisNoteView: NSView, NSTextViewDelegate {
    private struct Draft: Codable {
        let base: JanisNotes.Snapshot?
        let text: String
    }

    private let store: JanisNotes
    private let path: String
    private let drafts: UserDefaults
    private let draftKey: String
    private let openLink: (String) -> Void
    private var base: JanisNotes.Snapshot?
    private let editor = NSTextView()
    private let preview = NSTextView()
    private let status = NSTextField(labelWithString: "")
    private let saveButton = NSButton(title: "Save Note".localized, target: nil, action: nil)

    init(store: JanisNotes, path: String, tabId: UUID, drafts: UserDefaults = .standard, openLink: @escaping (String) -> Void) {
        self.store = store
        self.path = path
        self.drafts = drafts
        self.openLink = openLink
        draftKey = "janisNoteDraft.\(tabId.uuidString)"
        super.init(frame: .zero)

        let draft = drafts.data(forKey: draftKey).flatMap { try? JSONDecoder().decode(Draft.self, from: $0) }
        let current = try? store.read(path)
        base = draft == nil ? current : draft?.base
        editor.string = draft?.text ?? current?.text ?? ""
        editor.isRichText = false
        editor.isEditable = draft != nil || current != nil
        editor.delegate = self
        preview.isEditable = false
        preview.delegate = self
        preview.isAutomaticLinkDetectionEnabled = false

        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.isEnabled = editor.isEditable
        let controls = NSStackView(views: [saveButton, status])
        let content = NSStackView(views: [controls, scroll(editor), scroll(preview)])
        content.orientation = .vertical
        content.alignment = .leading
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16)
        ])
        for pane in content.arrangedSubviews.dropFirst() {
            pane.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        if draft != nil && base != current { showConflict() } else if current == nil { status.stringValue = "Choose an available note.".localized }
        updatePreview()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func scroll(_ text: NSTextView) -> NSScrollView {
        let view = NSScrollView()
        view.hasVerticalScroller = true
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        unsafe text.textContainer?.widthTracksTextView = true
        view.documentView = text
        return view
    }

    private func updatePreview() {
        let text = NSMutableAttributedString(string: editor.string)
        let matches = text.string.matches(of: #/\[\[([^\]\n]+)\]\]/#)
        for match in matches {
            let name = match.1.split(separator: "|").first.map(String.init) ?? ""
            let range = NSRange(match.range, in: text.string)
            text.addAttribute(.link, value: name, range: range)
        }
        unsafe preview.textStorage?.setAttributedString(text)
    }

    func textDidChange(_ notification: Notification) {
        let draft = Draft(base: base, text: editor.string)
        drafts.set(try? JSONEncoder().encode(draft), forKey: draftKey)
        updatePreview()
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let name = link as? String, let path = store.resolveLink(name, from: path) else {
            status.stringValue = "Choose an available note.".localized
            return true
        }
        openLink(path)
        return true
    }

    private func showConflict() {
        status.stringValue = "conflict · " + "Choose the version to save.".localized
    }

    private func offerRecovery() {
        showConflict()
        guard let window = unsafe window else { return }
        let alert = NSAlert()
        alert.messageText = "Choose the version to save.".localized
        alert.addButton(withTitle: "Keep Draft".localized)
        alert.addButton(withTitle: "Save as New Note".localized)
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            do {
                let recovered = try self.store.recover(self.editor.string, from: self.path)
                self.drafts.removeObject(forKey: self.draftKey)
                self.editor.isEditable = false
                self.saveButton.isEnabled = false
                self.status.stringValue = recovered
                self.openLink(recovered)
            } catch {
                self.showConflict()
            }
        }
    }

    @objc private func save() {
        guard let base else { offerRecovery(); return }
        do {
            self.base = try store.save(editor.string, path: path, base: base)
            drafts.removeObject(forKey: draftKey)
            status.stringValue = ""
        } catch {
            showConflict()
            guard let current = try? store.read(path) else { offerRecovery(); return }
            guard let window = unsafe window else { return }
            let alert = NSAlert()
            alert.messageText = "Choose the version to save.".localized
            alert.addButton(withTitle: "Keep Draft".localized)
            alert.addButton(withTitle: "Use File Version".localized)
            alert.addButton(withTitle: "Save Draft Over File".localized)
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response != .alertFirstButtonReturn,
                      let latest = try? self.store.read(self.path), latest == current else { return }
                self.base = latest
                if response == .alertThirdButtonReturn {
                    self.save()
                    return
                }
                self.editor.string = latest.text
                self.drafts.removeObject(forKey: self.draftKey)
                self.status.stringValue = ""
                self.updatePreview()
            }
        }
    }
}

extension MainWindowController {
    func openNote(path: String) {
        guard let spaceId = tabManager.currentSpaceId, context.spaceManager?.space(with: spaceId)?.isPrivate == false,
              let reference = JanisNotes.reference(path), (try? JanisNotes().read(path)) != nil else { return }
        let title = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let tab = Tab(url: reference, title: title, spaceId: spaceId, kind: .document)
        guard (try? applyBrowserCommand(.createTab(spaceId: spaceId, tab: tab, activate: true))) != nil else { return }
        tabManager.activateTabRuntime(id: tab.id)
    }
}
