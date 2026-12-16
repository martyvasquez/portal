import AppKit
import AVFoundation
import SwiftUI

/// Settings › Dictation: on/off, sounds, the speech model, apps where Right Option is left
/// alone, and your vocabulary (saved to Application Support/Portal/vocabulary.txt, the file
/// dictation reads, so editing it by hand works too).
struct DictationPage: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject private var dictation = DictationController.shared
    @StateObject private var editor = VocabularyEditor()
    @State private var selectedTerms = Set<VocabularyEditor.TermRow.ID>()
    @State private var selectedRules = Set<VocabularyEditor.ReplacementRow.ID>()
    @State private var accessibility = Permissions.accessibilityGranted
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var confirmRemove = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Dictation", subtitle: "Hold Right Option anywhere, speak, and let go. Transcribed on this Mac; audio never leaves it.")
            Form {
                Section {
                    Toggle("Hold Right Option to dictate", isOn: $settings.values.dictationEnabled)
                    Toggle("Play sounds", isOn: $settings.values.dictationTones)
                } footer: {
                    Text("Double-tap Right Option to keep listening hands-free, and press it again to finish. esc cancels. The text is pasted where you're typing and stays on the clipboard. Dictation never presses Return.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if !accessibility || microphone == .denied || microphone == .restricted {
                    Section("Permissions") {
                        if !accessibility {
                            LabeledContent("Accessibility") {
                                Button("Open Settings…") { Permissions.openAccessibilitySettings() }
                            }
                        }
                        if microphone == .denied || microphone == .restricted {
                            LabeledContent("Microphone") {
                                Button("Open Settings…") {
                                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                                }
                            }
                        }
                    }
                }

                Section {
                    modelRow
                } header: {
                    Text("Speech Model")
                } footer: {
                    Text("Parakeet TDT 0.6B v2 by NVIDIA (CC BY 4.0), English. Fetched once (copied from Toasty when it's installed), then dictation works offline. Needs a Mac with Apple silicon.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section {
                    ForEach(settings.values.dictationOffBundleIDs, id: \.self) { id in
                        HStack {
                            if let icon = IconCache.appIcon(bundleID: id) {
                                Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                            }
                            Text(SharedSettings.appName(bundleID: id))
                            Spacer()
                            Button { settings.values.dictationOffBundleIDs.removeAll { $0 == id } } label: {
                                Image(systemName: "minus.circle.fill")
                            }
                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                    Button("Add App…", action: addOffApp)
                } header: {
                    Text("Off in These Apps")
                } footer: {
                    Text("Right Option is left alone there, for apps with their own dictation, like Toasty.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section {
                    Table($editor.terms, selection: $selectedTerms) {
                        TableColumn("Term") { $row in
                            TextField("Name", text: $row.text).labelsHidden()
                                .overlay(alignment: .trailing) {
                                    if let warning = VocabularyEditor.warning(for: row) {
                                        Image(systemName: "exclamationmark.triangle")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .help(warning)
                                    }
                                }
                        }
                        TableColumn("Sounds like") { $row in
                            TextField("Optional", text: $row.soundsLike).labelsHidden()
                        }
                        TableColumn("Fix case") { $row in
                            Toggle("", isOn: $row.fixCase).labelsHidden()
                                .help("Also fix the capitals of an ordinary English word (e.g. Codex).")
                        }
                        .width(56)
                    }
                    .frame(height: 150)
                    AddRemove(add: { editor.terms.append(.init()) },
                              remove: { editor.terms.removeAll { selectedTerms.contains($0.id) } },
                              canRemove: !selectedTerms.isEmpty)
                } header: {
                    Text("Terms")
                } footer: {
                    Text("Names the speech engine should favour when the audio fits. Prefer longer names: “Claude Code”, not “Claude”.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section {
                    Table($editor.replacements, selection: $selectedRules) {
                        TableColumn("When I say") { $row in TextField("nimblest", text: $row.from).labelsHidden() }
                        TableColumn("Write") { $row in TextField("Nimbalyst", text: $row.to).labelsHidden() }
                    }
                    .frame(height: 110)
                    AddRemove(add: { editor.replacements.append(.init()) },
                              remove: { editor.replacements.removeAll { selectedRules.contains($0.id) } },
                              canRemove: !selectedRules.isEmpty)
                } header: {
                    Text("Replacements")
                } footer: {
                    Text("Always applied to the text, for names the speech engine can't produce.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section {
                    DisclosureGroup("Built in · \(DevVocabulary.catalogue.entries.count) names") {
                        Text(DevVocabulary.catalogue.entries.map(\.term.text).joined(separator: " · "))
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack {
                        Text(Vocabulary.globalURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Show in Finder") {
                            editor.flushSave()
                            NSWorkspace.shared.activateFileViewerSelecting([Vocabulary.globalURL])
                        }
                        .controlSize(.small)
                    }
                } header: {
                    Text("Portal Adds by Itself")
                } footer: {
                    Text("Common developer names, plus, in Ghostty or Terminal, names from the project you're in: its files, recent commits, and package. A project can add its own words in .portal/vocabulary.txt.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .onAppear { refresh() }
        .onDisappear { editor.flushSave() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
    }

    @ViewBuilder private var modelRow: some View {
        switch dictation.model {
        case .installed:
            LabeledContent("Installed") {
                HStack {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(SpeechModels.installedBytes), countStyle: .file))
                        .foregroundStyle(.secondary)
                    Button("Remove…") { confirmRemove = true }
                        .confirmationDialog("Remove the speech model? Dictation fetches it again the next time you use it.",
                                            isPresented: $confirmRemove) {
                            Button("Remove", role: .destructive) { dictation.removeModel() }
                        }
                }
            }
        case .installing(let fraction):
            LabeledContent("Getting it ready") {
                HStack {
                    ProgressView(value: fraction).tint(Theme.accent).frame(width: 140)
                    Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        case .missing:
            LabeledContent("Not installed") {
                Button(SpeechModels.toastyFolder != nil ? "Copy from Toasty" : "Download (730 MB)") { dictation.installModel() }
            }
        case .failed(let reason):
            LabeledContent {
                Button("Try Again") { dictation.installModel() }
            } label: {
                Text("Couldn't install")
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func refresh() {
        accessibility = Permissions.accessibilityGranted
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        editor.load()
    }

    private func addOffApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier, !settings.values.dictationOffBundleIDs.contains(id) {
                settings.values.dictationOffBundleIDs.append(id)
            }
        }
    }
}

/// The vocabulary file as editable rows. The comment block at its top is kept as written.
@MainActor
final class VocabularyEditor: ObservableObject {
    struct TermRow: Identifiable, Equatable {
        let id = UUID()
        var text = ""
        var soundsLike = ""
        var fixCase = false
    }

    struct ReplacementRow: Identifiable, Equatable {
        let id = UUID()
        var from = ""
        var to = ""
    }

    @Published var terms: [TermRow] = [] { didSet { if !loading { scheduleSave() } } }
    @Published var replacements: [ReplacementRow] = [] { didSet { if !loading { scheduleSave() } } }

    private var header = ""
    private var loading = false
    private var saveWork: DispatchWorkItem?

    /// Re-reads the file (it may have been edited by hand meanwhile).
    func load() {
        flushSave()
        loading = true
        defer { loading = false }
        let text = (try? String(contentsOf: Vocabulary.ensureGlobalFile(), encoding: .utf8)) ?? ""
        let lines = text.components(separatedBy: "\n")
        let headerEnd = lines.firstIndex { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("#")
        } ?? lines.count
        header = lines[..<headerEnd].joined(separator: "\n").trimmingCharacters(in: .newlines)
        let file = Vocabulary.parse(text)
        let newTerms = file.terms.map { TermRow(text: $0.text, soundsLike: $0.soundsLike.joined(separator: ", "), fixCase: $0.forced) }
        let newRules = file.replacements.map { ReplacementRow(from: $0.from, to: $0.to) }
        // Keep row identities (and the table's selection) when nothing changed.
        if newTerms.map(\.text) != terms.map(\.text) || newTerms.map(\.soundsLike) != terms.map(\.soundsLike)
            || newTerms.map(\.fixCase) != terms.map(\.fixCase) { terms = newTerms }
        if newRules.map(\.from) != replacements.map(\.from) || newRules.map(\.to) != replacements.map(\.to) {
            replacements = newRules
        }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { self.save() } }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func flushSave() {
        if let work = saveWork { work.cancel(); saveWork = nil; save() }
    }

    private func save() {
        let url = Vocabulary.globalURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Self.serialize(header: header, terms: terms, replacements: replacements)
            .write(to: url, atomically: true, encoding: .utf8)
    }

    /// The file text: the kept comment header, terms, then replacements.
    nonisolated static func serialize(header: String, terms: [TermRow], replacements: [ReplacementRow]) -> String {
        var lines: [String] = []
        if !header.isEmpty { lines.append(header); lines.append("") }
        for row in terms {
            let text = row.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            let spellings = row.soundsLike.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            lines.append(text + (row.fixCase ? "!" : "") + (spellings.isEmpty ? "" : " = " + spellings.joined(separator: ", ")))
        }
        let rules = replacements.filter { !$0.from.trimmingCharacters(in: .whitespaces).isEmpty }
        if !rules.isEmpty {
            lines.append("")
            for rule in rules {
                lines.append(rule.from.trimmingCharacters(in: .whitespaces) + " -> " + rule.to.trimmingCharacters(in: .whitespaces))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// A short note when a term may swap ordinary speech.
    static func warning(for row: TermRow) -> String? {
        let text = row.text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if DevVocabulary.catalogue.entries.contains(where: { $0.term.text.caseInsensitiveCompare(text) == .orderedSame }) {
            return nil
        }
        return Vocabulary.parse(text).warnings.first
    }
}

/// The macOS +/− pair under a table.
private struct AddRemove: View {
    let add: () -> Void
    let remove: () -> Void
    let canRemove: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button(action: add) { Image(systemName: "plus").frame(width: 22, height: 18) }
                .help("Add")
            Button(action: remove) { Image(systemName: "minus").frame(width: 22, height: 18) }
                .disabled(!canRemove)
                .help("Remove Selected")
            Spacer()
        }
        .buttonStyle(.borderless)
    }
}
