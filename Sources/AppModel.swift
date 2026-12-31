import AppKit
import Foundation

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    // MARK: Settings

    @Published private(set) var launchAtLogin: Bool
    @Published private(set) var statusText: String = "Ready."
    @Published private(set) var lastRestoreAt: Date?
    @Published private(set) var lastRestoreName: String?
    @Published private(set) var lastErrorText: String?
    @Published private(set) var rememberedSummary: String?
    @Published private(set) var rememberedCapturedAt: Date?
    @Published private(set) var corporateSummary: String?
    @Published private(set) var corporateCapturedAt: Date?

    // MARK: State

    private enum Keys {
        static let lastRestoreAt = "lastRestoreAt"
        static let lastRestoreName = "lastRestoreName"
        // Keys written by earlier versions, read for a smooth upgrade.
        static let legacyLastAppliedAt = "lastAppliedAt"
        static let legacyLastAppliedName = "lastAppliedName"
        static let legacyDelaySeconds = "delaySeconds"
        static let legacyChangeOnWake = "changeOnWake"
    }

    /// Minimum time between two automatic restores, so an aggressive corporate
    /// policy cannot make MacBack restart the wallpaper engine in a tight loop.
    static let autoRestoreCooldown: TimeInterval = 60

    private let defaults: UserDefaults
    private var restoreInProgress = false
    /// Latest kind requested while a restore is running; run right after.
    private var pendingKind: SnapshotKind?
    private var lastAutoRestoreAt: Date?
    private var rememberingTask: Task<Void, Never>?

    /// The wallpaper the user has chosen to keep in place: their own by
    /// default, the company's until they say otherwise. This is a setting in
    /// its own right — the menu's tick shows *this*, not what happens to be on
    /// screen, and it survives a reboot. Only the menu (or the command line)
    /// changes it; nothing the system or the company's software does to the
    /// visible wallpaper moves it.
    ///
    /// Read from preferences on every use, so a change made by another process
    /// (the `--restore-corporate` flag, say) is picked up straight away, the
    /// same way it was before there was a choice to speak of.
    var wallpaperChoice: SnapshotKind {
        get {
            guard let raw = defaults.string(forKey: SystemWallpaper.wallpaperChoiceDefaultsKey),
                  let choice = SnapshotKind(rawValue: raw) else {
                return .user
            }
            return choice
        }
        set {
            defaults.set(newValue.rawValue, forKey: SystemWallpaper.wallpaperChoiceDefaultsKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        launchAtLogin = LaunchAgent.isInstalled
        lastRestoreAt = (defaults.object(forKey: Keys.lastRestoreAt) as? Date)
            ?? (defaults.object(forKey: Keys.legacyLastAppliedAt) as? Date)
        lastRestoreName = defaults.string(forKey: Keys.lastRestoreName)
            ?? defaults.string(forKey: Keys.legacyLastAppliedName)

        // Earlier versions recorded the choice as a flag set when the corporate
        // wallpaper was asked for. A copy of that version may still be the one
        // running while an update lands, so while that flag is present it wins;
        // then it is dropped and the choice stands on its own.
        if defaults.object(forKey: SystemWallpaper.legacySuppressAutoRestoreDefaultsKey) != nil {
            let legacyCorporate = defaults.bool(
                forKey: SystemWallpaper.legacySuppressAutoRestoreDefaultsKey
            )
            wallpaperChoice = legacyCorporate ? .corporate : .user
            defaults.removeObject(forKey: SystemWallpaper.legacySuppressAutoRestoreDefaultsKey)
        }

        // Timing settings are gone; reactive watching replaced them.
        defaults.removeObject(forKey: Keys.legacyDelaySeconds)
        defaults.removeObject(forKey: Keys.legacyChangeOnWake)

        let snapshot = SystemWallpaper.loadSnapshot(kind: .user)
        rememberedSummary = snapshot?.summary
        rememberedCapturedAt = snapshot?.capturedAt
        let corporate = SystemWallpaper.loadSnapshot(kind: .corporate)
        corporateSummary = corporate?.summary
        corporateCapturedAt = corporate?.capturedAt
    }

    var hasRememberedWallpaper: Bool {
        SystemWallpaper.loadSnapshot(kind: .user) != nil
    }

    // MARK: Restoring

    /// Changes which wallpaper the user wants to keep — what the two menu
    /// entries stand for — and puts it in place. The choice is remembered
    /// across launches, so a reboot keeps showing the wallpaper that was
    /// chosen.
    func select(kind: SnapshotKind, reason: String = "menu") {
        if wallpaperChoice != kind {
            wallpaperChoice = kind
            Log.write("Wallpaper choice set to the \(kind.title) wallpaper [\(reason)].")
        }
        restoreNow(kind: kind, reason: reason)
    }

    /// Restores the remembered wallpaper of the given kind now. Works for
    /// still images, dynamic wallpapers and aerial videos alike: the remembered
    /// wallpaper is written onto the connected displays of macOS's own store
    /// and the wallpaper engine is restarted, which can make the desktop redraw
    /// once.
    func restoreNow(kind: SnapshotKind = .user, reason: String = "manual") {
        if restoreInProgress {
            // A restore usually takes a couple of seconds. When the user
            // switches quickly between the two wallpapers, don't swallow the
            // click: queue the latest kind and run it when the current
            // restore finishes.
            if pendingKind != kind {
                Log.write("Restore of \(kind.title) wallpaper queued [\(reason)]; one already in progress.")
                pendingKind = kind
            }
            return
        }
        runRestore(kind: kind, reason: reason)
    }

    private func runRestore(kind: SnapshotKind, reason: String) {
        guard let snapshot = SystemWallpaper.loadSnapshot(kind: kind) else {
            statusText = "No \(kind.title) wallpaper remembered yet. Set it in System Settings; MacBack saves it automatically."
            Log.write("Nothing to restore yet [\(reason)]: no \(kind.title) snapshot exists.")
            return
        }

        restoreInProgress = true
        statusText = "Restoring \(kind.title) wallpaper \(snapshot.summary)…"
        Log.write("Restoring \(kind.title) wallpaper '\(snapshot.summary)' (provider \(snapshot.provider)) [\(reason)]")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var result: SystemWallpaperRestoreResult?
            var failure: Error?

            // A fast WallpaperAgent respawn can rewrite the store right under
            // a restore, which makes one attempt fail transiently; retrying
            // after a short pause is enough. This mirrors what the user would
            // otherwise do by hand.
            let maxAttempts = 3
            for attempt in 1...maxAttempts {
                do {
                    result = try SystemWallpaper.restoreSnapshot(kind: kind)
                    failure = nil
                    break
                } catch {
                    failure = error
                    Log.write("Restore attempt \(attempt)/\(maxAttempts) failed: \(error.localizedDescription)"
                        + (attempt < maxAttempts ? "; retrying in 2 s." : "; giving up."))
                    if attempt < maxAttempts { Thread.sleep(forTimeInterval: 2) }
                }
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.restoreInProgress = false
                switch (result, failure) {
                case (let result?, _):
                    self.lastErrorText = nil
                    switch result {
                    case .restored:
                        self.finishRestore(kind: kind, name: snapshot.summary, reason: reason)
                    case .alreadyCurrent:
                        self.statusText = "\(kind.title.capitalized) wallpaper \(snapshot.summary) is already showing."
                        Log.write("\(kind.title.capitalized) wallpaper '\(snapshot.summary)' already current [\(reason)]")
                    }
                case (nil, let failure?):
                    self.lastErrorText = failure.localizedDescription
                    self.statusText = "Could not restore the \(kind.title) wallpaper: \(failure.localizedDescription)"
                    Log.write("ERROR [\(reason)]: \(failure.localizedDescription)")
                case (nil, nil):
                    break
                }

                if let pending = self.pendingKind {
                    self.pendingKind = nil
                    self.runRestore(kind: pending, reason: reason)
                }
            }
        }
    }

    private func finishRestore(kind: SnapshotKind, name: String, reason: String) {
        let now = Date()
        lastRestoreAt = now
        lastRestoreName = name
        lastErrorText = nil
        statusText = "Restored \(kind.title) wallpaper \(name)."
        defaults.set(now, forKey: Keys.lastRestoreAt)
        defaults.set(name, forKey: Keys.lastRestoreName)
        Log.write("Restored \(kind.title) wallpaper '\(name)' [\(reason)]")
    }

    /// Restores the saved user wallpaper if the company wallpaper is showing.
    /// Runs at most once per cooldown period, and only for as long as the user
    /// still wants their own wallpaper.
    private func maybeAutoRestore(reason: String) {
        guard !restoreInProgress else { return }
        guard wallpaperChoice == .user else { return }
        if let last = lastAutoRestoreAt,
           Date().timeIntervalSince(last) < Self.autoRestoreCooldown {
            return
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let needed = SystemWallpaper.wallpaperNeedsRestore()
            DispatchQueue.main.async { [weak self] in
                guard needed, let self else { return }
                Log.write("Company wallpaper detected; restoring the user wallpaper.")
                self.lastAutoRestoreAt = Date()
                self.restoreNow(kind: .user, reason: reason)
            }
        }
    }

    // MARK: Automatic watching

    /// Watches the wallpaper for MacBack's whole lifetime. Each tick:
    /// - remembers the current wallpaper into its matching slot (user or
    ///   corporate), and
    /// - restores the user wallpaper whenever the company wallpaper is showing,
    ///   as long as that is the wallpaper the user chose, and a restore has not
    ///   just happened (cooldown).
    func startRemembering() {
        guard rememberingTask == nil else { return }

        rememberingTask = Task { [weak self] in
            // Give login-time wallpaper changes a moment to settle before the
            // first look, so a policy wallpaper applied at login is not caught
            // mid-flight.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            while !Task.isCancelled {
                self?.refreshRememberedWallpaper(reason: "automatic")
                self?.maybeAutoRestore(reason: "automatic")
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    /// Looks at the current wallpaper. If it differs from the snapshot in its
    /// matching slot (user or corporate), saves it there.
    func refreshRememberedWallpaper(reason: String) {
        guard !restoreInProgress else { return }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let changed = try SystemWallpaper.rememberIfChanged()
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard let change = changed else { return }
                    self.applyRememberedChange(kind: change.kind, snapshot: change.snapshot)
                    self.statusText = "Remembered \(change.kind.title) wallpaper \(change.snapshot.summary)."
                    Log.write("Remembered \(change.kind.title) wallpaper '\(change.snapshot.summary)' (provider \(change.snapshot.provider)) [\(reason)]")
                }
            } catch {
                // Transient failures (a store that is momentarily being
                // rewritten, no display, …) are not worth surfacing; try again
                // on the next tick.
                DispatchQueue.main.async { [weak self] in
                    self?.lastErrorText = nil
                }
                Log.write("Wallpaper check failed (\(error.localizedDescription)) [\(reason)]")
            }
        }
    }

    private func applyRememberedChange(kind: SnapshotKind, snapshot: WallpaperSnapshot) {
        switch kind {
        case .user:
            rememberedSummary = snapshot.summary
            rememberedCapturedAt = snapshot.capturedAt
        case .corporate:
            corporateSummary = snapshot.summary
            corporateCapturedAt = snapshot.capturedAt
        }
        lastErrorText = nil
    }

    // MARK: Login item

    func refreshLaunchAtLogin() {
        launchAtLogin = LaunchAgent.isInstalled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let runningFromAgent = CommandLine.arguments.contains("--login")
        do {
            if enabled {
                guard let executable = Bundle.main.executableURL else {
                    throw LaunchAgentError.missingExecutable
                }
                try LaunchAgent.install(executable: executable, runningFromAgent: runningFromAgent)
                statusText = "MacBack will start at login and keep your wallpaper in place."
            } else {
                try LaunchAgent.uninstall(runningFromAgent: runningFromAgent)
                statusText = "MacBack will no longer start at login."
            }
            launchAtLogin = LaunchAgent.isInstalled
            lastErrorText = nil
            Log.write("Login item \(launchAtLogin ? "installed" : "removed").")
        } catch {
            launchAtLogin = LaunchAgent.isInstalled
            lastErrorText = error.localizedDescription
            statusText = "Could not update the login item: \(error.localizedDescription)"
            Log.write("ERROR updating login item: \(error.localizedDescription)")
        }
    }

    /// Opens the system Wallpaper pane so the user can pick a personal
    /// wallpaper there; MacBack remembers it automatically.
    func openWallpaperSettings() {
        let deepLink = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")
        if let deepLink, NSWorkspace.shared.open(deepLink) {
            Log.write("Opened System Settings > Wallpaper.")
            return
        }

        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
        Log.write("Opened System Settings (Wallpaper deep link unavailable).")
    }
}
