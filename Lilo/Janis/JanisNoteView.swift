import AppKit

@MainActor
final class JanisNoteView: NSView, NSTextViewDelegate {
    private struct Draft: Codable, Sendable {
        let base: JanisNotes.Snapshot?
        let text: String
    }

    private let store: JanisNotes
    private let path: String
    private struct DraftStore: @unchecked Sendable {
        // UserDefaults supports concurrent access. Keep the instance scoped to this draft.
        let defaults: UserDefaults
        let key: String

        func read() -> Draft? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Draft.self, from: $0) }
        }

        func write(_ draft: Draft) {
            if let data = try? JSONEncoder().encode(draft) { defaults.set(data, forKey: key) }
        }

        func clear() { defaults.removeObject(forKey: key) }
    }

    private let drafts: DraftStore
    private var draftTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private let openLink: (String) -> Void
    private var base: JanisNotes.Snapshot?
    private let editor = NSTextView()
    private let preview = NSTextView()
    private let status = NSTextField(labelWithString: "")
    private let saveButton = NSButton(title: "Save Note".localized, target: nil, action: nil)

    init(store: JanisNotes, path: String, tabId: UUID, drafts: UserDefaults = .standard, openLink: @escaping (String) -> Void) {
        self.store = store
        self.path = path
        self.drafts = DraftStore(defaults: drafts, key: "janisNoteDraft.\(tabId.uuidString)")
        self.openLink = openLink
        super.init(frame: .zero)

        editor.isRichText = false
        editor.isEditable = false
        editor.delegate = self
        preview.isEditable = false
        preview.delegate = self
        preview.isAutomaticLinkDetectionEnabled = false

        saveButton.target = self
        saveButton.action = #selector(save)
        saveButton.isEnabled = false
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
        let draftStore = self.drafts
        Task { [weak self] in
            let (draft, result) = await Task.detached {
                (draftStore.read(), Result { try store.read(path) })
            }.value
            guard let self else { return }
            let current = try? result.get()
            self.base = draft == nil ? current : draft?.base
            self.editor.string = draft?.text ?? current?.text ?? ""
            self.editor.isEditable = draft != nil || current != nil
            self.saveButton.isEnabled = self.editor.isEditable
            if draft != nil && self.base != current {
                self.showConflict()
            } else if case .failure(let error) = result {
                self.showReadError(error)
            }
            self.updatePreview()
        }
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

    nonisolated static func previewLinks(_ text: String) -> [(NSRange, String)] {
        var links: [(NSRange, String)] = []
        var fence: (Character, Int)?
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byLines, .substringNotRequired]) { _, range, _, _ in
            let line = text[range]
            let trimmed = line.drop(while: { $0 == " " })
            if line.count - trimmed.count <= 3,
               let marker = trimmed.first, marker == "`" || marker == "~" {
                let length = trimmed.prefix(while: { $0 == marker }).count
                if length >= 3 {
                    if let active = fence {
                        if active.0 == marker, length >= active.1, trimmed.dropFirst(length).allSatisfy(\.isWhitespace) {
                            fence = nil
                        }
                    } else {
                        fence = (marker, length)
                    }
                    return
                }
            }
            guard fence == nil, !line.hasPrefix("    "), !line.hasPrefix("\t") else { return }
            for match in line.matches(of: #/\[\[([^\]\n]+)\]\]/#) {
                links.append((NSRange(match.range, in: text), String(match.1)))
            }
        }
        return links
    }

    private func updatePreview() {
        previewTask?.cancel()
        let input = editor.string
        previewTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let links = await Task.detached { Self.previewLinks(input) }.value
            guard !Task.isCancelled, let self else { return }
            let text = NSMutableAttributedString(string: input)
            for (range, name) in links { text.addAttribute(.link, value: name, range: range) }
            unsafe self.preview.textStorage?.setAttributedString(text)
        }
    }

    func textDidChange(_ notification: Notification) {
        let prior = draftTask
        prior?.cancel()
        let draft = Draft(base: base, text: editor.string)
        let drafts = self.drafts
        draftTask = Task.detached {
            await prior?.value
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            drafts.write(draft)
        }
        updatePreview()
    }

    private func clearDraft() async {
        draftTask?.cancel()
        await draftTask?.value
        let drafts = self.drafts
        await Task.detached { drafts.clear() }.value
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let name = link as? String else { return true }
        let store = self.store, path = self.path
        Task { [weak self] in
            if let target = await Task.detached(operation: { store.resolveLink(name, from: path) }).value {
                self?.openLink(target)
            } else {
                self?.status.stringValue = "Choose an available note.".localized
            }
        }
        return true
    }

    private func showReadError(_ error: Error) {
        switch error as? JanisNotes.Failure {
        case .tooLarge: status.stringValue = "Choose a note smaller than 2 MB.".localized
        case .notLocal: status.stringValue = "Download the note from iCloud first.".localized
        default: status.stringValue = "Choose an available note.".localized
        }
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
            let store = self.store, path = self.path, text = self.editor.string
            self.editor.isEditable = false
            self.saveButton.isEnabled = false
            Task {
                do {
                    let recovered = try await Task.detached { try store.recover(text, from: path) }.value
                    await self.clearDraft()
                    self.status.stringValue = recovered
                    self.openLink(recovered)
                } catch {
                    self.editor.isEditable = true
                    self.saveButton.isEnabled = true
                    self.showReadError(error)
                }
            }
        }
    }

    @objc private func save() {
        guard let base else { offerRecovery(); return }
        let store = self.store, path = self.path, text = editor.string
        editor.isEditable = false
        saveButton.isEnabled = false
        Task {
            defer { editor.isEditable = true; saveButton.isEnabled = true }
            do {
                self.base = try await Task.detached { try store.save(text, path: path, base: base) }.value
                await clearDraft()
                status.stringValue = ""
            } catch JanisNotes.Failure.conflict {
                let current = await Task.detached { try? store.read(path) }.value
                offerConflict(current)
            } catch {
                showReadError(error)
            }
        }
    }

    private func offerConflict(_ current: JanisNotes.Snapshot?) {
        showConflict()
        guard let current else { offerRecovery(); return }
        guard let window = unsafe window else { return }
        let alert = NSAlert()
        alert.messageText = "Choose the version to save.".localized
        alert.addButton(withTitle: "Keep Draft".localized)
        alert.addButton(withTitle: "Use File Version".localized)
        alert.addButton(withTitle: "Save Draft Over File".localized)
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn || response == .alertThirdButtonReturn else { return }
            if response == .alertThirdButtonReturn {
                self.base = current
                self.save()
                return
            }
            self.editor.isEditable = false
            self.saveButton.isEnabled = false
            let store = self.store, path = self.path
            Task {
                defer { self.editor.isEditable = true; self.saveButton.isEnabled = true }
                let latest = await Task.detached { try? store.read(path) }.value
                guard latest == current else {
                    self.offerConflict(latest)
                    return
                }
                self.base = current
                await self.clearDraft()
                self.editor.string = current.text
                self.status.stringValue = ""
                self.updatePreview()
            }
        }
    }
}

extension MainWindowController {
    func openNote(path: String) {
        guard let spaceId = tabManager.currentSpaceId, context.spaceManager?.space(with: spaceId)?.isPrivate == false,
              let reference = JanisNotes.reference(path) else { return }
        let title = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let tab = Tab(url: reference, title: title, spaceId: spaceId, kind: .document)
        guard (try? applyBrowserCommand(.createTab(spaceId: spaceId, tab: tab, activate: true))) != nil else { return }
        tabManager.activateTabRuntime(id: tab.id)
    }
}
