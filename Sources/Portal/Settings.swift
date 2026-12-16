import Foundation
import AppKit
import Combine
import Carbon.HIToolbox
import SystemConfiguration

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    static let appSupport: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Portal", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let iCloudDrive = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    static let defaultSyncFolder = iCloudDrive.appendingPathComponent("Portal", isDirectory: true)

    static var iCloudDriveAvailable: Bool {
        FileManager.default.fileExists(atPath: iCloudDrive.path)
    }

    static func expand(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    }

    static func abbreviate(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

struct KeyCombo: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32 // Carbon modifier mask
    var display: String

    static let launcherDefault = KeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey), display: "⌘Space")
    static let clipboardDefault = KeyCombo(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | shiftKey), display: "⇧⌘V")
}

/// A named link to a folder or URL that opens in a chosen app (like Raycast Quicklinks).
struct Quicklink: Codable, Equatable, Identifiable, Scoped {
    var id = UUID()
    var name: String
    var link: String            // folder path (stored with ~) or URL; may contain {query}
    var appPath: String?        // nil = system default app
    var hotKey: KeyCombo?
    /// Where it shows in the launcher (and its hotkey works). Neither = everywhere but the exclusions.
    var apps: [String] = []
    var sites: [String] = []
    var excludedApps: [String] = []
    var excludedSites: [String] = []

    static let placeholder = "{query}"

    init(name: String, link: String, appPath: String? = nil, hotKey: KeyCombo? = nil) {
        self.name = name
        self.link = link
        self.appPath = appPath
        self.hotKey = hotKey
    }

    // Quicklinks saved before scopes existed must still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        link = try c.decode(String.self, forKey: .link)
        appPath = try c.decodeIfPresent(String.self, forKey: .appPath)
        hotKey = try c.decodeIfPresent(KeyCombo.self, forKey: .hotKey)
        apps = (try? c.decodeIfPresent([String].self, forKey: .apps)) ?? []
        sites = (try? c.decodeIfPresent([String].self, forKey: .sites)) ?? []
        excludedApps = (try? c.decodeIfPresent([String].self, forKey: .excludedApps)) ?? []
        excludedSites = (try? c.decodeIfPresent([String].self, forKey: .excludedSites)) ?? []
    }

    var needsQuery: Bool { link.contains(Self.placeholder) }

    var isFolder: Bool {
        let t = link.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("/") || t.hasPrefix("~")
    }

    var appURL: URL? { appPath.map { URL(fileURLWithPath: $0) } }

    static let finderPath = "/System/Library/CoreServices/Finder.app"

    /// The app that opens this link by default: Finder for folders, the default browser for URLs.
    var defaultAppPath: String? {
        if isFolder { return Self.finderPath }
        guard let probe = URL(string: "https://example.com") else { return nil }
        return NSWorkspace.shared.urlForApplication(toOpen: probe)?.standardizedFileURL.path
    }

    /// The app that will actually open this link: the chosen one, else the default.
    var resolvedAppPath: String? {
        appPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? defaultAppPath
    }

    /// Whether "open with the default app" (⌘↩) would do something different.
    var hasAlternateApp: Bool { resolvedAppPath != defaultAppPath }

    var appName: String {
        guard let appPath else { return isFolder ? "Finder" : "Default Browser" }
        let n = FileManager.default.displayName(atPath: appPath)
        return n.hasSuffix(".app") ? String(n.dropLast(4)) : n
    }

    /// Resolves the link, substituting `{query}` (URL-encoded for URLs).
    func resolvedURL(query: String = "") -> URL? {
        let t = link.trimmingCharacters(in: .whitespaces)
        if isFolder {
            return Paths.expand(t.replacingOccurrences(of: Self.placeholder, with: query))
        }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))) ?? query
        var s = t.replacingOccurrences(of: Self.placeholder, with: encoded)
        if !s.contains("://") { s = "https://" + s }
        return URL(string: s)
    }
}

/// Settings that sync between Macs (stored as settings.json in the sync folder when sync is on).
struct SharedSettings: Codable, Equatable {
    var launcherHotKey = KeyCombo.launcherDefault
    var clipboardHotKey = KeyCombo.clipboardDefault

    var snippets: [Snippet] = []
    var quicklinks: [Quicklink] = [
        Quicklink(name: "Development", link: "~/Development", appPath: "/Applications/Ghostty.app"),
        Quicklink(name: "Development in Finder", link: "~/Development"),
        Quicklink(name: "Search GitHub", link: "https://github.com/search?q={query}",
                  appPath: "/Applications/Google Chrome.app"),
    ]
    var includeApps = true
    /// Typing math like 8*8 in the launcher shows the answer.
    var calculator = true
    var showMenuBarIcon = true
    /// Apps offered for what's selected in Finder, in order; the first is the default.
    var folderOpenWith: [String] = SharedSettings.installed([
        "/Applications/Ghostty.app", "/System/Applications/Utilities/Terminal.app", "/Applications/Sublime Text.app",
    ])
    var fileOpenWith: [String] = SharedSettings.installed([
        "/Applications/Sublime Text.app", "/System/Applications/TextEdit.app",
    ])
    /// Files of these types get their folder's apps instead of the file apps.
    var excludedFileTypes: [String] = [
        "png", "jpg", "jpeg", "gif", "heic", "webp", "pdf", "mov", "mp4", "mp3", "wav", "zip", "dmg", "pkg", "app",
    ]
    var finderSelectionHotKey: KeyCombo?

    var clipboardRetentionDays = 7
    var secretRetentionDays = 7
    var recordSecrets = true
    var maxImageMB = 5
    var maxClipsPerMac = 2000
    var pasteOnSelect = true
    var cleanTerminalCopies = true
    var unwrapTerminalLines = true
    var ignoredBundleIDs: [String] = []

    var transformers: [Transformer] = Transformer.starters
    /// What "Transform with AI" does with its result.
    var customPromptAction: TransformAction = .preview
    /// Launcher rows shown before you type, in order, whatever the context: ids of quicklinks,
    /// global snippets and transformers, apps, and commands.
    var pinned: [String] = []
    /// How many recently used rows the launcher shows before you type: when nothing matches
    /// the app, site, folder, or selection, and below the rows that do.
    var recentLimit = 8
    var recentLimitWithMatches = 3
    /// nil = the newest Luna the account offers, at Low.
    var aiModel: String?
    var aiEffort: String?

    /// Hold Right Option to dictate, anywhere.
    var dictationEnabled = true
    /// Apps where Right Option is left alone (another app dictates there, like Toasty).
    var dictationOffBundleIDs: [String] = SharedSettings.defaultDictationOff
    var dictationTones = true

    init() {}

    /// Toasty has its own Right Option dictation.
    static let defaultDictationOff = ["com.martyvasquez.toasty"]

    private enum LegacyKeys: String, CodingKey { case finderSelectionAppPath, transformerListing }

    static func installed(_ paths: [String]) -> [String] {
        paths.filter { FileManager.default.fileExists(atPath: $0) }
    }

    static func appName(_ path: String) -> String {
        let n = FileManager.default.displayName(atPath: path)
        return n.hasSuffix(".app") ? String(n.dropLast(4)) : n
    }

    /// "Mail" for com.apple.mail; the bundle ID itself when the app isn't installed on this Mac.
    static func appName(bundleID: String) -> String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { appName($0.path) } ?? bundleID
    }

    // Tolerate missing keys so older settings files keep working as fields are added.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SharedSettings()
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        launcherHotKey = v(.launcherHotKey, d.launcherHotKey)
        clipboardHotKey = v(.clipboardHotKey, d.clipboardHotKey)
        snippets = v(.snippets, d.snippets)
        quicklinks = v(.quicklinks, d.quicklinks)
        includeApps = v(.includeApps, d.includeApps)
        calculator = v(.calculator, d.calculator)
        showMenuBarIcon = v(.showMenuBarIcon, d.showMenuBarIcon)
        folderOpenWith = v(.folderOpenWith, d.folderOpenWith)
        fileOpenWith = v(.fileOpenWith, d.fileOpenWith)
        excludedFileTypes = v(.excludedFileTypes, d.excludedFileTypes)
        finderSelectionHotKey = v(.finderSelectionHotKey, d.finderSelectionHotKey)

        // Earlier versions had one app for the Finder selection; keep it as the default folder app.
        if !c.contains(.folderOpenWith),
           let legacy = try? decoder.container(keyedBy: LegacyKeys.self).decodeIfPresent(String.self, forKey: .finderSelectionAppPath) {
            folderOpenWith = [legacy] + folderOpenWith.filter { $0 != legacy }
        }
        clipboardRetentionDays = v(.clipboardRetentionDays, d.clipboardRetentionDays)
        secretRetentionDays = v(.secretRetentionDays, d.secretRetentionDays)
        recordSecrets = v(.recordSecrets, d.recordSecrets)
        maxImageMB = v(.maxImageMB, d.maxImageMB)
        maxClipsPerMac = v(.maxClipsPerMac, d.maxClipsPerMac)
        pasteOnSelect = v(.pasteOnSelect, d.pasteOnSelect)
        cleanTerminalCopies = v(.cleanTerminalCopies, d.cleanTerminalCopies)
        unwrapTerminalLines = v(.unwrapTerminalLines, d.unwrapTerminalLines)
        ignoredBundleIDs = v(.ignoredBundleIDs, d.ignoredBundleIDs)
        transformers = v(.transformers, d.transformers)
        customPromptAction = v(.customPromptAction, d.customPromptAction)
        pinned = v(.pinned, d.pinned)
        recentLimit = v(.recentLimit, d.recentLimit)
        recentLimitWithMatches = v(.recentLimitWithMatches, d.recentLimitWithMatches)
        // "Only matches" for transformers became showing nothing extra below matching rows.
        if !c.contains(.recentLimitWithMatches),
           (try? decoder.container(keyedBy: LegacyKeys.self).decodeIfPresent(String.self, forKey: .transformerListing)) == "onlyMatches" {
            recentLimitWithMatches = 0
        }
        aiModel = v(.aiModel, d.aiModel)
        aiEffort = v(.aiEffort, d.aiEffort)
        dictationEnabled = v(.dictationEnabled, d.dictationEnabled)
        dictationOffBundleIDs = v(.dictationOffBundleIDs, d.dictationOffBundleIDs)
        dictationTones = v(.dictationTones, d.dictationTones)
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    @Published var values = SharedSettings() {
        didSet { if !isLoading && values != oldValue { scheduleSave() } }
    }

    /// Per-Mac settings (UserDefaults).
    @Published var syncEnabled: Bool {
        didSet {
            guard syncEnabled != oldValue else { return }
            UserDefaults.standard.set(syncEnabled, forKey: "syncEnabled")
            adoptSettingsFileAfterLocationChange()
        }
    }
    @Published var syncFolderPath: String {
        didSet {
            guard syncFolderPath != oldValue else { return }
            UserDefaults.standard.set(syncFolderPath, forKey: "syncFolderPath")
            if syncEnabled { adoptSettingsFileAfterLocationChange() }
        }
    }

    let machineID: String
    let machineName: String

    private var isLoading = false
    private var saveWork: DispatchWorkItem?
    private var lastSeenModDate: Date?
    private var pollTimer: Timer?

    private init() {
        let d = UserDefaults.standard
        if let id = d.string(forKey: "machineID") {
            machineID = id
        } else {
            machineID = UUID().uuidString
            d.set(machineID, forKey: "machineID")
        }
        machineName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
        syncEnabled = d.object(forKey: "syncEnabled") as? Bool ?? Paths.iCloudDriveAvailable
        syncFolderPath = d.string(forKey: "syncFolderPath") ?? Paths.abbreviate(Paths.defaultSyncFolder.path)
    }

    var syncFolderURL: URL { Paths.expand(syncFolderPath) }

    var settingsFileURL: URL {
        syncEnabled ? syncFolderURL.appendingPathComponent("settings.json") : Paths.appSupport.appendingPathComponent("settings.json")
    }

    func load() {
        if FileManager.default.fileExists(atPath: settingsFileURL.path) { readSettingsFile() } else { saveNow() }
        pollTimer?.invalidate()
        // Pick up edits made on the other Mac.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfChangedOnDisk() }
        }
    }

    private func readSettingsFile() {
        let url = settingsFileURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(SharedSettings.self, from: data) else { return }
        lastSeenModDate = modDate(url)
        isLoading = true
        values = decoded
        isLoading = false
    }

    private func reloadIfChangedOnDisk() {
        guard syncEnabled, saveWork == nil else { return }
        let date = modDate(settingsFileURL)
        if let date, date != lastSeenModDate { readSettingsFile() }
    }

    private func adoptSettingsFileAfterLocationChange() {
        if FileManager.default.fileExists(atPath: settingsFileURL.path) {
            readSettingsFile()
        } else {
            saveNow()
        }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.saveWork = nil
                self?.saveNow()
            }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func saveNow() {
        let url = settingsFileURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(values).write(to: url, options: .atomic)
            lastSeenModDate = modDate(url)
        } catch {
            NSLog("Portal: failed to save settings: \(error)")
        }
    }

    private func modDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
