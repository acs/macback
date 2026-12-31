import AppKit
import CoreGraphics
import Foundation

/// A saved copy of macOS's wallpaper store, plus the wallpaper choice itself.
///
/// `desktop` is the part that is restored — the `Desktop` dictionary for the
/// remembered wallpaper (its provider, configuration and files). `storeData` is
/// the whole store as captured, kept for snapshots written by earlier versions
/// and as the place the remembered choice is looked up in when `desktop` is
/// missing.
struct WallpaperSnapshot: Codable {
    var version: Int
    var capturedAt: Date
    var storeData: Data
    var displayUUID: String
    var provider: String
    var configuration: Data
    var summary: String
    var imagePath: String?
    var looksManaged: Bool
    /// The remembered wallpaper in macOS's own form — the `Desktop` dictionary,
    /// as a binary plist. The same dictionary is written into both of a store
    /// section's slots: `Desktop` and `Idle` (the lock screen). Absent in
    /// snapshots written before version 2.
    var desktop: Data?
}

enum SystemWallpaperError: LocalizedError {
    case storeUnreadable(String)
    case noWallpaperFound
    case displayNotFound
    case snapshotMissing
    case snapshotUnreadable
    case backupFailed(String)
    case agentRestartFailed
    case restoreRejected

    var errorDescription: String? {
        switch self {
        case .storeUnreadable(let path):
            return "macOS's wallpaper store could not be read at \(path)."
        case .noWallpaperFound:
            return "macOS did not report a wallpaper choice for this display."
        case .displayNotFound:
            return "Could not identify the current display."
        case .snapshotMissing:
            return "No wallpaper of this kind is remembered yet. Show it in System Settings; MacBack saves it automatically."
        case .snapshotUnreadable:
            return "The remembered wallpaper could not be read. Set your wallpaper in System Settings so MacBack can save it again."
        case .backupFailed(let reason):
            return "Could not back up the current wallpaper store: \(reason)"
        case .agentRestartFailed:
            return "macOS's wallpaper engine did not restart."
        case .restoreRejected:
            return "macOS rejected the remembered wallpaper and kept the current one. Set the wallpaper in System Settings and remember it again."
        }
    }
}

enum SystemWallpaperRestoreResult {
    case restored
    case alreadyCurrent
}

/// Which wallpaper slot a snapshot belongs to. The user wallpaper is the
/// personal one; the corporate wallpaper is the company-managed one. Both are
/// saved automatically as the watcher sees them.
enum SnapshotKind: String {
    case user
    case corporate

    var title: String {
        switch self {
        case .user: return "user"
        case .corporate: return "corporate"
        }
    }
}

/// Reads and restores `~/Library/Application Support/com.apple.wallpaper/Store/Index.plist`.
///
/// This is not a documented Apple interface. Restoring a remembered wallpaper
/// writes the saved store back and restarts WallpaperAgent, which is what makes
/// it work for every wallpaper kind — still images, dynamic wallpapers and
/// aerial videos — without Apple-supported APIs to read the store.
enum SystemWallpaper {
    struct Choice {
        let provider: String
        let configuration: Data
        let imageURL: URL?
        let summary: String
        let sectionPath: String
        let lastSet: Date?
        let lastUse: Date?
        /// The `Desktop` dictionary this choice came from: the wallpaper in the
        /// exact form macOS stores it, so it can be re-applied elsewhere.
        let desktop: [String: Any]
    }

    // MARK: Locations

    // Defaults key: which wallpaper the user has chosen to keep in place —
    // `SnapshotKind.user` for their own wallpaper (the default) or
    // `SnapshotKind.corporate` for the company one. It is a setting in its own
    // right: it survives a reboot and only changes when the user changes it.
    static let wallpaperChoiceDefaultsKey = "wallpaperChoice"

    // Defaults key used by earlier versions: a flag set when the user asked for
    // the corporate wallpaper. Read once, to carry the choice over.
    static let legacySuppressAutoRestoreDefaultsKey = "suppressAutoRestore"

    static var storeURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
    }

    static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacBack", isDirectory: true)
    }

    static var snapshotURL: URL {
        supportDirectory.appendingPathComponent("WallpaperSnapshot.plist")
    }

    static var corporateSnapshotURL: URL {
        supportDirectory.appendingPathComponent("CorporateWallpaperSnapshot.plist")
    }

    private static var backupURL: URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("Index.plist.macback-backup")
    }

    // MARK: Public API

    static func displayUUID(for screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(CGDirectDisplayID(number.uint32Value))?.takeRetainedValue()
        else {
            return nil
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    static func currentChoice(for screen: NSScreen) throws -> Choice {
        let data = try storeData()
        let store = try parseStore(data)
        guard let displayUUID = displayUUID(for: screen) else {
            throw SystemWallpaperError.displayNotFound
        }
        return try effectiveChoice(in: store, displayUUID: displayUUID)
    }

    private static func rememberCurrent(for screen: NSScreen) throws -> (kind: SnapshotKind, snapshot: WallpaperSnapshot) {
        let data = try storeData()
        let store = try parseStore(data)
        guard let displayUUID = displayUUID(for: screen) else {
            throw SystemWallpaperError.displayNotFound
        }

        let choice = try effectiveChoice(in: store, displayUUID: displayUUID)
        let kind: SnapshotKind = isManaged(choice) ? .corporate : .user

        let snapshot = WallpaperSnapshot(
            version: 2,
            capturedAt: Date(),
            storeData: data,
            displayUUID: displayUUID,
            provider: choice.provider,
            configuration: choice.configuration,
            summary: choice.summary,
            imagePath: choice.imageURL?.path,
            looksManaged: kind == .corporate,
            desktop: try? PropertyListSerialization.data(
                fromPropertyList: choice.desktop,
                format: .binary,
                options: 0
            )
        )
        try save(snapshot, kind: kind)
        return (kind, snapshot)
    }

    /// The wallpaper choice that is effective for each connected display right
    /// now, for either the desktop picture (`key: "Desktop"`) or the lock screen
    /// (`key: "Idle"`). Reading every connected display — rather than trusting
    /// the display UUID frozen into a snapshot — is what keeps MacBack working
    /// when monitors are plugged in or out: a snapshot taken on the built-in
    /// display must not make the app blind to the corporate wallpaper that
    /// management software puts on an external one.
    private static func currentChoices(for key: String = "Desktop") -> [Choice] {
        guard let data = try? Data(contentsOf: storeURL),
              let store = try? parseStore(data) else {
            return []
        }
        return NSScreen.screens.compactMap { screen in
            guard let uuid = displayUUID(for: screen) else { return nil }
            return try? effectiveChoice(in: store, displayUUID: uuid, key: key)
        }
    }

    /// True when every connected display currently shows the wallpaper saved in
    /// the given slot — on the desktop *and* on the lock screen. Requiring the
    /// lock screen too is what makes a restore pin it, instead of reporting
    /// "already showing" while the lock screen still holds the company
    /// wallpaper.
    static func isWallpaperCurrent(kind: SnapshotKind) -> Bool {
        guard let snapshot = loadSnapshot(kind: kind) else { return false }
        guard shownOnAllDisplays(snapshot: snapshot) else { return false }

        // Only when the lock-screen choice can be read at all: a store with no
        // idle entries must not make every restore look necessary.
        let idle = currentChoices(for: "Idle")
        return idle.isEmpty || idle.allSatisfy { matches(snapshot: snapshot, choice: $0) }
    }

    /// True when every connected display currently shows the wallpaper on one
    /// slot of the store. Used for verification, so it stays on the desktop
    /// picture: a lock screen macOS refuses to update must not make a good
    /// desktop restore look failed.
    private static func shownOnAllDisplays(
        snapshot: WallpaperSnapshot,
        key: String = "Desktop"
    ) -> Bool {
        let choices = currentChoices(for: key)
        guard !choices.isEmpty else { return false }
        return choices.allSatisfy { matches(snapshot: snapshot, choice: $0) }
    }

    /// Which slot the wallpaper currently on the connected displays belongs to,
    /// for the desktop picture (`key: "Desktop"`) or the lock screen
    /// (`key: "Idle"`). The corporate slot wins when any display is showing a
    /// company-managed wallpaper.
    static func currentShowingKind(for key: String = "Desktop") -> SnapshotKind? {
        let choices = currentChoices(for: key)
        guard !choices.isEmpty else { return nil }
        return choices.contains(where: isManaged) ? .corporate : .user
    }

    /// True when any connected display is showing a company-managed wallpaper
    /// that is not the remembered user wallpaper — i.e. the user wallpaper
    /// should be put back automatically.
    static func wallpaperNeedsRestore() -> Bool {
        guard let snapshot = loadSnapshot(kind: .user) else { return false }
        return currentChoices().contains { choice in
            isManaged(choice) && !matches(snapshot: snapshot, choice: choice)
        }
    }

    /// Saves the current wallpaper into its matching slot (user or corporate)
    /// unless it already matches the snapshot that lives there. Returns the new
    /// snapshot when one was saved, nil when there was nothing to do.
    static func rememberIfChanged(for screen: NSScreen? = nil) throws -> (kind: SnapshotKind, snapshot: WallpaperSnapshot)? {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else {
            return nil
        }

        let data = try storeData()
        let store = try parseStore(data)
        guard let displayUUID = displayUUID(for: screen) else { return nil }
        let choice = try effectiveChoice(in: store, displayUUID: displayUUID)

        // One slot per wallpaper kind, so the corporate wallpaper can never
        // overwrite the user snapshot and vice versa. Compare the wallpaper
        // itself rather than the display it sits on: which display a wallpaper
        // was captured on must not decide whether it needs saving again.
        // A snapshot without the wallpaper's own record (written by an earlier
        // version) is saved again, which also drops the stale store it carried.
        let kind: SnapshotKind = isManaged(choice) ? .corporate : .user

        if let snapshot = loadSnapshot(kind: kind),
           snapshot.desktop != nil,
           matches(snapshot: snapshot, choice: choice) {
            return nil
        }

        return try rememberCurrent(for: screen)
    }

    static func loadSnapshot(kind: SnapshotKind = .user) -> WallpaperSnapshot? {
        let url = snapshotURL(for: kind)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(WallpaperSnapshot.self, from: data)
    }

    /// The UUIDs of the displays connected right now.
    private static func connectedDisplayUUIDs() -> [String] {
        var uuids: [String] = []
        for screen in NSScreen.screens {
            guard let uuid = displayUUID(for: screen), !uuids.contains(uuid) else { continue }
            uuids.append(uuid)
        }
        return uuids
    }

    /// The remembered wallpaper as macOS stores it: the `Desktop` dictionary
    /// that can be written into a display's section of the store, for the
    /// desktop picture and the lock screen alike. Snapshots from version 2
    /// carry it directly; older ones are searched for the choice they recorded.
    private static func wallpaper(of snapshot: WallpaperSnapshot) -> [String: Any]? {
        if let data = snapshot.desktop,
           let wallpaper = try? PropertyListSerialization.propertyList(
               from: data,
               options: [],
               format: nil
           ) as? [String: Any] {
            return wallpaper
        }
        guard let store = try? parseStore(snapshot.storeData) else { return nil }
        return wallpaper(in: store, matching: snapshot)
    }

    private static func wallpaper(
        in store: [String: Any],
        matching snapshot: WallpaperSnapshot
    ) -> [String: Any]? {
        var sections: [[String: Any]] = []

        for (_, value) in store["Spaces"] as? [String: Any] ?? [:] {
            guard let space = value as? [String: Any] else { continue }
            for (_, display) in space["Displays"] as? [String: Any] ?? [:] {
                if let display = display as? [String: Any] { sections.append(display) }
            }
            if let fallback = space["Default"] as? [String: Any] { sections.append(fallback) }
        }
        for (_, display) in store["Displays"] as? [String: Any] ?? [:] {
            if let display = display as? [String: Any] { sections.append(display) }
        }
        if let systemDefault = store["SystemDefault"] as? [String: Any] {
            sections.append(systemDefault)
        }

        for section in sections {
            guard let picture = section["Desktop"] as? [String: Any],
                  let choice = makeChoice(from: picture, path: "snapshot"),
                  matches(snapshot: snapshot, choice: choice) else { continue }
            return picture
        }
        return nil
    }

    /// A copy of the given store with the wallpaper written onto every display
    /// in `displayUUIDs` — as the desktop picture *and* as the lock-screen
    /// (idle) picture, so the lock screen cannot go on showing the company
    /// wallpaper — plus the fallback entries so a display with no section of
    /// its own still gets it. Everything else — other displays, other Spaces,
    /// macOS's own bookkeeping — is left as it is.
    private static func applying(
        wallpaper: [String: Any],
        to store: [String: Any],
        displayUUIDs: [String]
    ) -> [String: Any] {
        var store = store
        store["Spaces"] = applying(wallpaper: wallpaper, toSpace: store["Spaces"], displayUUIDs: displayUUIDs)

        if var legacy = store["Displays"] as? [String: Any] {
            for uuid in displayUUIDs {
                legacy[uuid] = picturing(legacy[uuid] as? [String: Any] ?? [:], with: wallpaper)
            }
            store["Displays"] = legacy
        }

        store["SystemDefault"] = picturing(
            store["SystemDefault"] as? [String: Any] ?? [:],
            with: wallpaper
        )

        // `AllSpacesAndDisplays` holds the "show on all Spaces" choice. Only its
        // idle (lock screen) entry is set: adding a desktop entry there would
        // outrank every per-display choice on the next look.
        if var allSpaces = store["AllSpacesAndDisplays"] as? [String: Any] {
            allSpaces["Idle"] = wallpaper
            store["AllSpacesAndDisplays"] = allSpaces
        }

        return store
    }

    private static func applying(
        wallpaper: [String: Any],
        toSpace spacesValue: Any?,
        displayUUIDs: [String]
    ) -> [String: Any] {
        var spaces = spacesValue as? [String: Any] ?? [:]
        var currentSpace = spaces[""] as? [String: Any] ?? [:]

        var displays = currentSpace["Displays"] as? [String: Any] ?? [:]
        for uuid in displayUUIDs {
            displays[uuid] = picturing(displays[uuid] as? [String: Any] ?? [:], with: wallpaper)
        }
        currentSpace["Displays"] = displays
        currentSpace["Default"] = picturing(
            currentSpace["Default"] as? [String: Any] ?? [:],
            with: wallpaper
        )

        spaces[""] = currentSpace
        return spaces
    }

    /// The section with both of its wallpaper slots set to the given wallpaper.
    private static func picturing(
        _ section: [String: Any],
        with wallpaper: [String: Any]
    ) -> [String: Any] {
        var section = section
        section["Desktop"] = wallpaper
        section["Idle"] = wallpaper
        return section
    }

    static func restoreSnapshot(kind: SnapshotKind = .user) throws -> SystemWallpaperRestoreResult {
        guard let snapshot = loadSnapshot(kind: kind) else {
            throw SystemWallpaperError.snapshotMissing
        }

        // The wallpaper itself, in macOS's own form. Restoring writes this onto
        // the displays that are connected *now* — as the desktop picture and as
        // the lock-screen picture — instead of putting back the whole store
        // captured earlier, which would drag whatever company wallpaper another
        // display happened to be showing at capture time back with it.
        guard let wallpaper = wallpaper(of: snapshot) else {
            throw SystemWallpaperError.snapshotUnreadable
        }

        guard let currentData = try? Data(contentsOf: storeURL), !currentData.isEmpty else {
            throw SystemWallpaperError.storeUnreadable(storeURL.path)
        }
        let currentStore = try parseStore(currentData)

        // "Already current" must mean the wanted wallpaper is showing on every
        // connected display — desktop and lock screen alike — not merely that
        // the snapshot's own display entry matches: a company wallpaper on
        // another display still needs putting back.
        if isWallpaperCurrent(kind: kind) {
            return .alreadyCurrent
        }

        let targets = connectedDisplayUUIDs()
        let restoredStore = applying(
            wallpaper: wallpaper,
            to: currentStore,
            displayUUIDs: targets.isEmpty ? [snapshot.displayUUID] : targets
        )
        let restoredData: Data
        do {
            restoredData = try PropertyListSerialization.data(
                fromPropertyList: restoredStore,
                format: .binary,
                options: 0
            )
        } catch {
            throw SystemWallpaperError.storeUnreadable(storeURL.path)
        }

        do {
            try currentData.write(to: backupURL, options: .atomic)
        } catch {
            throw SystemWallpaperError.backupFailed(error.localizedDescription)
        }

        try restoredData.write(to: storeURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: storeURL.path
        )

        guard restartAgent() else {
            try? currentData.write(to: storeURL, options: .atomic)
            _ = restartAgent()
            throw SystemWallpaperError.agentRestartFailed
        }

        if waitForMatch(snapshot: snapshot, timeout: 10) {
            Log.write("Restored \(kind.title) wallpaper '\(snapshot.summary)' (provider \(snapshot.provider)).")
            return .restored
        }

        // The wallpaper agent rewrote the store or management software put the
        // corporate wallpaper back. Roll back so the user is not left with a
        // half-written store, then report the failure.
        try? currentData.write(to: storeURL, options: .atomic)
        _ = restartAgent()
        Log.write("ERROR: macOS rejected the \(kind.title) wallpaper '\(snapshot.summary)'; rolled the store back.")
        throw SystemWallpaperError.restoreRejected
    }

    // MARK: Store parsing

    private static func storeData() throws -> Data {
        guard let data = try? Data(contentsOf: storeURL) else {
            throw SystemWallpaperError.storeUnreadable(storeURL.path)
        }
        return data
    }

    private static func parseStore(_ data: Data) throws -> [String: Any] {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any] else {
            throw SystemWallpaperError.storeUnreadable(storeURL.path)
        }
        return plist
    }

    static func snapshotURL(for kind: SnapshotKind) -> URL {
        kind == .user ? snapshotURL : corporateSnapshotURL
    }

    private static func save(_ snapshot: WallpaperSnapshot, kind: SnapshotKind) throws {
        try FileManager.default.createDirectory(
            at: supportDirectory,
            withIntermediateDirectories: true
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(snapshot)
        try data.write(to: snapshotURL(for: kind), options: .atomic)
    }

    /// The choice effective for a display, for either of the store's two
    /// wallpaper slots: `Desktop` (the desktop picture) or `Idle` (the lock
    /// screen / screen saver).
    private static func effectiveChoice(
        in store: [String: Any],
        displayUUID: String,
        key: String = "Desktop"
    ) throws -> Choice {
        // Sections are consulted in the same order the system uses:
        // "Show on all Spaces", the current Space's per-display choice, the
        // current Space's fallback, the legacy top-level display entry, and
        // finally SystemDefault. The top-level `Displays` section can be stale
        // while a per-Space section holds the wallpaper that is actually shown,
        // so it must not win merely because it has a newer timestamp.
        var fallback: Choice?

        func consider(_ section: Any?, path: String) -> Choice? {
            guard let choice = makeChoice(from: section as? [String: Any] ?? [:], path: path) else {
                return nil
            }
            if choice.provider == "default" {
                if fallback == nil { fallback = choice }
                return nil
            }
            return choice
        }

        // "Show on all Spaces" lives in AllSpacesAndDisplays and takes precedence.
        if let all = store["AllSpacesAndDisplays"] as? [String: Any],
           let choice = consider(all[key], path: "AllSpacesAndDisplays.\(key)") {
            return choice
        }

        // The empty-string Space is the live/current Space section maintained
        // by WallpaperAgent and NSWorkspace.
        if let currentSpace = (store["Spaces"] as? [String: Any])?[""] as? [String: Any] {
            if let displays = currentSpace["Displays"] as? [String: Any],
               let display = displays[displayUUID] as? [String: Any],
               let choice = consider(
                   display[key],
                   path: "Spaces[].Displays[\(displayUUID)].\(key)"
               ) {
                return choice
            }
            if let fallbackSection = currentSpace["Default"] as? [String: Any],
               let choice = consider(
                   fallbackSection[key],
                   path: "Spaces[].Default.\(key)"
               ) {
                return choice
            }
        }

        if let displays = store["Displays"] as? [String: Any],
           let display = displays[displayUUID] as? [String: Any],
           let choice = consider(
               display[key],
               path: "Displays[\(displayUUID)].\(key)"
           ) {
            return choice
        }

        if let systemDefault = store["SystemDefault"] as? [String: Any],
           let choice = consider(
               systemDefault[key],
               path: "SystemDefault.\(key)"
           ) {
            return choice
        }

        // Last resort for stores that do not have the current-Space alias:
        // pick whichever named Space was changed most recently.
        var candidates: [Choice] = []
        if let spaces = store["Spaces"] as? [String: Any] {
            for (spaceID, value) in spaces where spaceID != "" {
                guard let space = value as? [String: Any] else { continue }

                if let displays = space["Displays"] as? [String: Any],
                   let display = displays[displayUUID] as? [String: Any],
                   let choice = makeChoice(
                       from: display[key] as? [String: Any] ?? [:],
                       path: "Spaces[\(spaceID)].Displays[\(displayUUID)].\(key)"
                   ),
                   choice.provider != "default" {
                    candidates.append(choice)
                }

                if let fallbackSection = space["Default"] as? [String: Any],
                   let choice = makeChoice(
                       from: fallbackSection[key] as? [String: Any] ?? [:],
                       path: "Spaces[\(spaceID)].Default.\(key)"
                   ),
                   choice.provider != "default" {
                    candidates.append(choice)
                }
            }
        }

        if let best = candidates.max(by: { lhs, rhs in
            let lhsDate = lhs.lastSet ?? lhs.lastUse ?? .distantPast
            let rhsDate = rhs.lastSet ?? rhs.lastUse ?? .distantPast
            if lhsDate != rhsDate { return lhsDate < rhsDate }
            let lhsUse = lhs.lastUse ?? .distantPast
            let rhsUse = rhs.lastUse ?? .distantPast
            return lhsUse < rhsUse
        }) {
            return best
        }

        if let fallback {
            return fallback
        }

        throw SystemWallpaperError.noWallpaperFound
    }

    private static func makeChoice(from section: [String: Any], path: String) -> Choice? {
        guard let content = section["Content"] as? [String: Any],
              let choices = content["Choices"] as? [Any],
              let first = choices.first as? [String: Any]
        else {
            return nil
        }

        let provider = first["Provider"] as? String ?? ""
        guard !provider.isEmpty else { return nil }

        let configuration = configurationData(from: first)
        let description = describe(provider: provider, configuration: configuration)

        return Choice(
            provider: provider,
            configuration: configuration,
            imageURL: description.imageURL,
            summary: description.summary,
            sectionPath: path,
            lastSet: section["LastSet"] as? Date,
            lastUse: section["LastUse"] as? Date,
            desktop: section
        )
    }

    private static func configurationData(from choice: [String: Any]) -> Data {
        if let data = choice["Configuration"] as? Data {
            return data
        }
        if let string = choice["Configuration"] as? String {
            return Data(string.utf8)
        }
        return Data()
    }

    private static func describe(
        provider: String,
        configuration: Data
    ) -> (summary: String, imageURL: URL?) {
        if provider == "com.apple.wallpaper.choice.image" {
            if let url = imageURL(from: configuration) {
                return (url.lastPathComponent, url)
            }
            return ("Image wallpaper", nil)
        }
        if provider.localizedCaseInsensitiveContains("aerials") {
            return ("Aerial wallpaper", nil)
        }
        if provider.localizedCaseInsensitiveContains("dynamic") {
            return ("Dynamic wallpaper", nil)
        }
        if provider.localizedCaseInsensitiveContains("NeptuneOne") {
            return ("macOS default wallpaper", nil)
        }
        if provider == "default" {
            return ("System default wallpaper", nil)
        }
        if provider.localizedCaseInsensitiveContains("photos") {
            return ("Photos wallpaper", nil)
        }
        if provider.localizedCaseInsensitiveContains("screen-saver") {
            return ("Screen saver wallpaper", nil)
        }
        return ("macOS wallpaper", nil)
    }

    private static func imageURL(from configuration: Data) -> URL? {
        guard !configuration.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(
                from: configuration,
                options: [],
                format: nil
              ) as? [String: Any]
        else {
            return nil
        }

        if let url = plist["url"] as? [String: Any], let relative = url["relative"] as? String {
            return URL(string: relative) ?? URL(fileURLWithPath: relative)
        }
        if let relative = plist["url"] as? String {
            return URL(string: relative) ?? URL(fileURLWithPath: relative)
        }
        if let relative = plist["relative"] as? String {
            return URL(string: relative) ?? URL(fileURLWithPath: relative)
        }
        return nil
    }

    private static func isManaged(_ choice: Choice) -> Bool {
        let provider = choice.provider.lowercased()
        return provider.contains("hexnode")
            || provider.contains("mdm")
            || choice.imageURL.map { looksManaged(path: $0.path) } == true
    }

    private static func looksManaged(path: String) -> Bool {
        let lower = path.lowercased()
        if lower.contains("mdm") || lower.contains("hexnode") || lower.contains("corporate") {
            return true
        }
        if lower.hasPrefix("/library/application support/"),
           !lower.hasPrefix("/library/application support/com.apple") {
            return true
        }
        return false
    }

    private static func matches(snapshot: WallpaperSnapshot, choice: Choice) -> Bool {
        guard choice.provider == snapshot.provider else { return false }

        if snapshot.provider == "com.apple.wallpaper.choice.image",
           let savedURL = imageURL(from: snapshot.configuration),
           let currentURL = choice.imageURL {
            return savedURL.standardizedFileURL == currentURL.standardizedFileURL
        }

        return configurationsEqual(snapshot.configuration, choice.configuration)
    }

    private static func configurationsEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        if lhs == rhs { return true }
        guard let left = try? PropertyListSerialization.propertyList(
            from: lhs,
            options: [],
            format: nil
        ) as? NSDictionary,
        let right = try? PropertyListSerialization.propertyList(
            from: rhs,
            options: [],
            format: nil
        ) as? NSDictionary
        else {
            return false
        }
        return left == right
    }

    // MARK: WallpaperAgent

    private static func restartAgent() -> Bool {
        let oldPID = agentPID()

        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        kill.arguments = ["WallpaperAgent"]
        do {
            try kill.run()
            kill.waitUntilExit()
        } catch {
            Log.write("ERROR: Could not run killall WallpaperAgent: \(error.localizedDescription)")
            return false
        }

        if kill.terminationStatus != 0 && oldPID != nil {
            let force = Process()
            force.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            force.arguments = ["-9", "WallpaperAgent"]
            try? force.run()
            force.waitUntilExit()
        }

        // launchd respawns the agent. Wait for a new PID so verification does
        // not read the store before the agent has had a chance to rewrite it.
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 0.25)
            if let pid = agentPID(), pid != oldPID {
                Thread.sleep(forTimeInterval: 1.0)
                return true
            }
        }

        // If the agent was not running when we started, any PID is a success.
        if oldPID == nil, agentPID() != nil {
            Thread.sleep(forTimeInterval: 1.0)
            return true
        }

        return false
    }

    private static func agentPID() -> Int32? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "WallpaperAgent"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return nil }
        let firstLine = output.split(whereSeparator: { $0.isNewline }).first
        return firstLine.flatMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    private static func waitForMatch(snapshot: WallpaperSnapshot, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var lastData: Data?
        var stableSince: Date?

        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)

            guard let data = try? Data(contentsOf: storeURL) else { continue }

            if data == lastData {
                if stableSince == nil {
                    stableSince = Date()
                }
                if let stableDate = stableSince, Date().timeIntervalSince(stableDate) >= 0.75 {
                    if shownOnAllDisplays(snapshot: snapshot) {
                        return true
                    }
                    // The store is stable but still does not match. Keep
                    // waiting in case the agent is about to rewrite it again.
                    stableSince = nil
                }
            } else {
                lastData = data
                stableSince = nil
            }
        }

        // Verify against every connected display, so a display whose UUID the
        // snapshot did not capture cannot make a real restore look failed.
        return shownOnAllDisplays(snapshot: snapshot)
    }
}
