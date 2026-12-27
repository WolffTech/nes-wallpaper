// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import AppKit
import NESWallpaperCore

/// Menu-bar mode settings, persisted in UserDefaults (for this unbundled
/// executable the defaults domain is the executable name, "nes-wallpaper").
struct WallpaperSettings {
    static let romsDirKey = "RomsDirectory"
    static let moviesDirKey = "MoviesDirectory"
    static let columnsKey = "GridColumns"
    static let rowsKey = "GridRows"
    static let rotationMinutesKey = "RotationMinutes"
    static let includeROMsWithoutMoviesKey = "IncludeROMsWithoutMovies"
    static let videoFilterKey = "VideoFilter"
    static let lowPowerModeKey = "LowPowerMode"
    static let takeoverControlsKey = "TakeoverControls"
    static let takeoverShortcutKey = "TakeoverShortcut"
    static let showDockIconKey = "ShowDockIcon"
    static let showDesktopWallpaperKey = "ShowDesktopWallpaper"
    static let fullscreenTakeoverKey = "FullscreenTakeover"
    static let shuffleDisplaysKey = "ShuffleDisplays"

    static let persistedKeys: Set<String> = [
        romsDirKey, moviesDirKey, columnsKey, rowsKey, rotationMinutesKey,
        includeROMsWithoutMoviesKey, videoFilterKey, lowPowerModeKey,
        takeoverControlsKey, takeoverShortcutKey, showDockIconKey,
        showDesktopWallpaperKey, fullscreenTakeoverKey, shuffleDisplaysKey,
    ]

    var romsDir: String?
    var moviesDir: String?
    var columns: Int
    var rows: Int
    var rotationMinutes: Int // 0 = never rotate
    var includeROMsWithoutMovies: Bool
    var videoFilter: VideoFilter
    var lowPowerMode: Bool
    var showDockIcon: Bool
    var showDesktopWallpaper: Bool
    /// Takeover key overrides, button name → keyCode; empty = all defaults
    /// (see TakeoverKeymap.init(buttonAssignments:)).
    var takeoverControls: [String: Int]
    /// nil means the user explicitly disabled the global shortcut. A missing
    /// preference uses GlobalShortcut.defaultTakeover.
    var takeoverShortcut: GlobalShortcut?
    /// Fill the takeover display with the played tile during live play.
    var fullscreenTakeover: Bool
    /// Show the same games in a different order on each extra display.
    var shuffleDisplays: Bool

    var rotationInterval: TimeInterval? {
        rotationMinutes > 0 ? TimeInterval(rotationMinutes) * 60 : nil
    }

    static func load(defaults: UserDefaults = .standard) -> WallpaperSettings {
        let shortcut: GlobalShortcut?
        if defaults.object(forKey: takeoverShortcutKey) == nil {
            shortcut = .defaultTakeover
        } else if let stored = defaults.dictionary(forKey: takeoverShortcutKey),
                  stored.isEmpty {
            shortcut = nil
        } else if let stored = defaults.dictionary(forKey: takeoverShortcutKey) {
            shortcut = GlobalShortcut(storedValue: stored) ?? .defaultTakeover
        } else {
            shortcut = .defaultTakeover
        }
        return WallpaperSettings(
            romsDir: defaults.string(forKey: romsDirKey),
            moviesDir: defaults.string(forKey: moviesDirKey),
            columns: (defaults.object(forKey: columnsKey) as? Int ?? 3).clamped(to: 1...8),
            rows: (defaults.object(forKey: rowsKey) as? Int ?? 2).clamped(to: 1...6),
            rotationMinutes: max(0, defaults.object(forKey: rotationMinutesKey) as? Int ?? 10),
            includeROMsWithoutMovies: defaults.object(
                forKey: includeROMsWithoutMoviesKey) as? Bool ?? true,
            videoFilter: VideoFilter(
                rawValue: defaults.string(forKey: videoFilterKey) ?? "") ?? .none,
            lowPowerMode: defaults.bool(forKey: lowPowerModeKey),
            showDockIcon: defaults.bool(forKey: showDockIconKey),
            showDesktopWallpaper: defaults.object(forKey: showDesktopWallpaperKey)
                as? Bool ?? true,
            takeoverControls: defaults.dictionary(forKey: takeoverControlsKey)?
                .compactMapValues { $0 as? Int } ?? [:],
            takeoverShortcut: shortcut,
            fullscreenTakeover: defaults.bool(forKey: fullscreenTakeoverKey),
            shuffleDisplays: defaults.bool(forKey: shuffleDisplaysKey))
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(romsDir, forKey: Self.romsDirKey)
        defaults.set(moviesDir, forKey: Self.moviesDirKey)
        defaults.set(columns, forKey: Self.columnsKey)
        defaults.set(rows, forKey: Self.rowsKey)
        defaults.set(rotationMinutes, forKey: Self.rotationMinutesKey)
        defaults.set(includeROMsWithoutMovies, forKey: Self.includeROMsWithoutMoviesKey)
        defaults.set(videoFilter.rawValue, forKey: Self.videoFilterKey)
        defaults.set(lowPowerMode, forKey: Self.lowPowerModeKey)
        defaults.set(showDockIcon, forKey: Self.showDockIconKey)
        defaults.set(showDesktopWallpaper, forKey: Self.showDesktopWallpaperKey)
        defaults.set(takeoverControls, forKey: Self.takeoverControlsKey)
        defaults.set(takeoverShortcut?.storedValue ?? [:],
                     forKey: Self.takeoverShortcutKey)
        defaults.set(fullscreenTakeover, forKey: Self.fullscreenTakeoverKey)
        defaults.set(shuffleDisplays, forKey: Self.shuffleDisplaysKey)
    }
}

extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

/// Playback exists while either presentation needs it. Desktop demand also
/// controls whether the running grid owns wallpaper windows.
struct PlaybackDemand: Equatable {
    var desktop = true {
        didSet {
            // Stopping wallpaper ends its pause intent, even if the saver
            // keeps the current playback controller alive.
            if !desktop { userPaused = false }
        }
    }
    var saver = false
    /// Survives screen lock and playback rebuilds until wallpaper is stopped.
    var userPaused = false

    var needsPlayback: Bool { desktop || saver }

    mutating func applyDesktopSetting(_ showDesktopWallpaper: Bool) {
        desktop = desktop && showDesktopWallpaper
    }
}

/// Owns the status item and the wallpaper lifecycle in menu-bar mode.
final class MenuBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var controller: WallpaperController?
    private var settingsWindow: SettingsWindowController?
    private var browserWindow: TASBrowserWindowController?
    private var takeoverHotKey: GlobalHotKey?
    private(set) var updaterController: UpdaterController?
    private var saverBridge: SaverBridge?
    private let saverInstall = SaverInstallModel()
    private var demand = PlaybackDemand()
    private let libraryQueue = DispatchQueue(label: "content-library-scan", qos: .userInitiated)
    private var startGeneration: UInt64 = 0
    private var startInFlight = false
    private var pendingInteractiveStart = false

    private let startStopItem = NSMenuItem()
    private let pauseItem = NSMenuItem()
    private let lowPowerItem = NSMenuItem()
    private let takeoverItem = NSMenuItem()
    private let updateSaverItem = NSMenuItem()

    override init() {
        super.init()

        do {
            let hotKey = try GlobalHotKey { [weak self] in self?.selectGameByClicking() }
            takeoverHotKey = hotKey
            try hotKey.setShortcut(WallpaperSettings.load().takeoverShortcut)
        } catch {
            log("global takeover shortcut unavailable: \(error.localizedDescription)")
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = MenuBarIcon.makeImage()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self

        // Games first: playing one and finding more, ordered by use.
        takeoverItem.target = self
        menu.addItem(takeoverItem)

        let browserItem = NSMenuItem(title: "Browse Tool-Assisted Speedruns",
                                     action: #selector(openBrowser), keyEquivalent: "")
        browserItem.target = self
        menu.addItem(browserItem)

        // Wallpaper/emulation state, the most drastic action last.
        menu.addItem(.separator())
        pauseItem.target = self
        pauseItem.action = #selector(togglePause)
        menu.addItem(pauseItem)

        lowPowerItem.title = "Low Power Mode"
        lowPowerItem.target = self
        lowPowerItem.action = #selector(toggleLowPowerMode)
        menu.addItem(lowPowerItem)

        startStopItem.target = self
        startStopItem.action = #selector(toggleWallpaper)
        menu.addItem(startStopItem)

        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings",
                                      action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        updateSaverItem.title = "Update Screen Saver"
        updateSaverItem.target = self
        updateSaverItem.action = #selector(updateSaver)
        menu.addItem(updateSaverItem)

        // KVO on canCheckForUpdates owns this item's enabled state, so it
        // needs no refreshMenuTitles() handling.
        if UpdaterController.available {
            let updater = UpdaterController()
            let checkItem = NSMenuItem(title: "Check for Updates",
                                       action: nil, keyEquivalent: "")
            updater.bind(menuItem: checkItem)
            menu.addItem(checkItem)
            updaterController = updater
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit NES Wallpaper",
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        item.menu = menu
        statusItem = item
        let settings = WallpaperSettings.load()
        demand.desktop = settings.showDesktopWallpaper
        let bridge = SaverBridge(configuration: Self.saverConfiguration(settings))
        bridge.onActivityChanged = { [weak self] active in
            self?.demand.saver = active
            self?.reconcilePlayback(interactive: false)
        }
        saverBridge = bridge
        saverInstall.load()
        refreshMenuTitles()

        // Desktop demand starts enabled for backward compatibility.
        reconcilePlayback(interactive: false)

        RunLoop.main.perform { [weak self] in self?.promptForSaverUpdate() }
    }

    func menuWillOpen(_ menu: NSMenu) {
        saverInstall.load()
        refreshMenuTitles()
    }

    private func refreshMenuTitles() {
        startStopItem.title = demand.desktop ? "Stop Wallpaper" : "Start Wallpaper"
        pauseItem.title = demand.userPaused ? "Resume" : "Pause"
        pauseItem.isEnabled = controller != nil
        lowPowerItem.state = WallpaperSettings.load().lowPowerMode ? .on : .off
        updateSaverItem.isHidden = saverInstall.state != .outdated
        refreshTakeoverItem()
    }

    /// "Take Over Game ▸" submenu (click-to-select plus the games on the
    /// grid), or a plain "Stop Playing <game>" / "Cancel Game Selection"
    /// item while one of those is running.
    private func refreshTakeoverItem() {
        if let title = controller?.takeoverGameTitle {
            takeoverItem.title = "Stop Playing \(title)"
            takeoverItem.submenu = nil
            takeoverItem.action = #selector(stopTakeover)
            takeoverItem.isEnabled = true
            return
        }
        if controller?.tileSelectionActive == true {
            takeoverItem.title = "Cancel Game Selection"
            takeoverItem.submenu = nil
            takeoverItem.action = #selector(cancelTileSelection)
            takeoverItem.isEnabled = true
            return
        }
        takeoverItem.title = "Take Over Game"
        takeoverItem.action = nil
        guard demand.desktop, let controller, !demand.userPaused else {
            takeoverItem.submenu = nil
            takeoverItem.isEnabled = false
            return
        }
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        var clickTitle = "Click a Game on Screen"
        if let shortcut = WallpaperSettings.load().takeoverShortcut {
            clickTitle += " (\(shortcut.displayName))"
        }
        let clickItem = NSMenuItem(title: clickTitle,
                                   action: #selector(selectGameByClicking), keyEquivalent: "")
        clickItem.target = self
        submenu.addItem(clickItem)
        submenu.addItem(.separator())
        for game in controller.currentGames() {
            let item = NSMenuItem(title: game.title,
                                  action: #selector(takeOverGame(_:)), keyEquivalent: "")
            item.target = self
            item.tag = game.tileIndex
            submenu.addItem(item)
        }
        takeoverItem.submenu = submenu
        takeoverItem.isEnabled = true
    }

    @objc private func takeOverGame(_ sender: NSMenuItem) {
        controller?.beginTakeover(tileIndex: sender.tag)
        refreshMenuTitles()
    }

    @objc private func selectGameByClicking() {
        controller?.beginTileSelection()
        refreshMenuTitles()
    }

    @objc private func cancelTileSelection() {
        controller?.cancelTileSelection()
        refreshMenuTitles()
    }

    @objc private func stopTakeover() {
        controller?.endTakeover()
        refreshMenuTitles()
    }

    @objc private func toggleWallpaper() {
        demand.desktop.toggle()
        reconcilePlayback(interactive: demand.desktop)
    }

    @objc private func togglePause() {
        demand.userPaused.toggle()
        controller?.userPaused = demand.userPaused
        refreshMenuTitles()
    }

    @objc private func toggleLowPowerMode() {
        var settings = WallpaperSettings.load()
        settings.lowPowerMode.toggle()
        settings.save()
        controller?.lowPowerMode = settings.lowPowerMode
        saverBridge?.updateConfiguration(Self.saverConfiguration(settings))
        refreshMenuTitles()
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(
                menuBar: self, saverInstall: saverInstall)
        }
        settingsWindow?.show()
    }

    private func promptForSaverUpdate() {
        guard saverInstall.shouldPromptForUpdate else { return }
        let alert = NSAlert()
        alert.messageText = "Update Your Screen Saver"
        alert.informativeText = """
            The installed NES Wallpaper screen saver is from an older version \
            and may not display correctly. You can also update it later from \
            the NES Wallpaper menu.
            """
        alert.addButton(withTitle: "Update Screen Saver")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        saverInstall.recordUpdatePrompt()
        if response == .alertFirstButtonReturn { updateSaver() }
    }

    @objc private func updateSaver() {
        saverInstall.install()
        refreshMenuTitles()
        guard let error = saverInstall.lastError else { return }
        let alert = NSAlert()
        alert.messageText = "Could Not Update Screen Saver"
        alert.informativeText = error
        alert.alertStyle = .critical
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc func openBrowser() {
        if browserWindow == nil {
            browserWindow = TASBrowserWindowController()
        }
        browserWindow?.show()
    }

    /// Called by the settings window's Apply button after it has saved the
    /// new values. A running grid restarts so every helper uses them; a
    /// stopped wallpaper stays stopped.
    func settingsApplied() {
        let settings = WallpaperSettings.load()
        NSApp.setActivationPolicy(settings.showDockIcon ? .regular : .accessory)
        demand.applyDesktopSetting(settings.showDesktopWallpaper)
        stopPlayback()
        saverBridge?.updateConfiguration(Self.saverConfiguration(settings))
        reconcilePlayback(interactive: demand.desktop)
    }

    /// Called by the Controls tab after each saved change: a keymap swap
    /// needs no restart, only a fresh map for the next takeover (an active
    /// session keeps the one it started with), and the fullscreen toggle
    /// applies live to the running controller.
    func controlsChanged() {
        let settings = WallpaperSettings.load()
        controller?.takeoverKeymap =
            TakeoverKeymap(buttonAssignments: settings.takeoverControls)
        controller?.fullscreenTakeover = settings.fullscreenTakeover
    }

    /// Called by the Display tab's shuffle toggle after it has saved: the
    /// layout applies live to the wallpaper and, via the manifest, the saver.
    func displayLayoutChanged() {
        let settings = WallpaperSettings.load()
        controller?.shuffleDisplays = settings.shuffleDisplays
        saverBridge?.updateConfiguration(Self.saverConfiguration(settings))
    }

    /// Suspend registration while the recorder has focus so the old shortcut
    /// reaches the settings window, then restore the persisted assignment.
    func shortcutRecordingChanged(_ recording: Bool) {
        do {
            try takeoverHotKey?.setShortcut(
                recording ? nil : WallpaperSettings.load().takeoverShortcut)
        } catch {
            log("global takeover shortcut unavailable: \(error.localizedDescription)")
        }
    }

    /// Register first and persist only after success. GlobalHotKey restores
    /// the previous registration if the new chord is unavailable.
    func changeTakeoverShortcut(_ shortcut: GlobalShortcut?) -> String? {
        guard let takeoverHotKey else {
            return "Global shortcuts aren\u{2019}t available right now."
        }
        do {
            try takeoverHotKey.setShortcut(shortcut)
            var settings = WallpaperSettings.load()
            settings.takeoverShortcut = shortcut
            settings.save()
            refreshMenuTitles()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Build a tile source from a scanned library: each tile plays a
    /// random pick from the library (same policy as the CLI's library mode).
    /// Returns nil when the library yields nothing playable.
    private static func makeTileSource(library: ContentLibrary, includeROMs: Bool)
        -> ((Set<String>, TileSelectionOccasion) -> TileSpec?)?
    {
        guard library.randomTileSpec(includeROMsWithoutMovies: includeROMs) != nil else {
            return nil
        }
        // The library is immutable; exclusions may temporarily exhaust it.
        // Startup tiles play from power-on so the grid appears immediately;
        // random mid-movie starts are reserved for rotations, where the old
        // tile covers the fast-forward.
        return { excludedROMs, occasion in
            library.randomTileSpec(
                includeROMsWithoutMovies: includeROMs,
                excludingROMs: excludedROMs,
                randomizedStart: occasion == .rotation)
        }
    }

    private static func saverConfiguration(_ settings: WallpaperSettings)
        -> SaverConfiguration
    {
        SaverConfiguration(
            columns: settings.columns, rows: settings.rows,
            tileWidth: settings.videoFilter.publishedSize.width,
            tileHeight: settings.videoFilter.publishedSize.height,
            lowPowerMode: settings.lowPowerMode,
            shuffleDisplays: settings.shuffleDisplays,
            videoFilter: settings.videoFilter)
    }

    private func reconcilePlayback(interactive: Bool) {
        demand.saver = saverBridge?.saverActive ?? false
        guard demand.needsPlayback else {
            stopPlayback()
            return
        }
        if let controller {
            controller.userPaused = demand.userPaused
            do {
                try controller.setDesktopPresentationEnabled(demand.desktop)
                controller.saverActivityChanged()
            } catch {
                log("\(error)")
                if interactive { showStartError(error) }
            }
            refreshMenuTitles()
            return
        }
        if startInFlight {
            pendingInteractiveStart = pendingInteractiveStart || interactive
            refreshMenuTitles()
            return
        }
        startPlayback(interactive: interactive)
    }

    private func startPlayback(interactive: Bool) {
        let settings = WallpaperSettings.load()
        guard let romsDir = settings.romsDir, !romsDir.isEmpty,
              let moviesDir = settings.moviesDir, !moviesDir.isEmpty else {
            handleNothingToPlay(interactive: interactive)
            return
        }
        startGeneration &+= 1
        let generation = startGeneration
        startInFlight = true
        pendingInteractiveStart = interactive
        let romsURL = URL(fileURLWithPath: romsDir, isDirectory: true)
        let moviesURL = URL(fileURLWithPath: moviesDir, isDirectory: true)
        libraryQueue.async { [weak self] in
            let library = ContentLibrary(
                romsDir: romsURL, moviesDir: moviesURL, cache: .shared)
            DispatchQueue.main.async {
                guard let self, self.startGeneration == generation else { return }
                self.startInFlight = false
                let isInteractive = self.pendingInteractiveStart
                self.pendingInteractiveStart = false
                self.finishStartPlayback(library: library, interactive: isInteractive)
            }
        }
        refreshMenuTitles()
    }

    private func finishStartPlayback(library: ContentLibrary, interactive: Bool) {
        demand.saver = saverBridge?.saverActive ?? false
        guard demand.needsPlayback, controller == nil, let saverBridge else {
            refreshMenuTitles()
            return
        }
        let settings = WallpaperSettings.load()
        guard let tileSource = Self.makeTileSource(
            library: library, includeROMs: settings.includeROMsWithoutMovies) else {
            handleNothingToPlay(interactive: interactive)
            return
        }
        do {
            let controller = try WallpaperController(
                tileSource: tileSource,
                rotationInterval: settings.rotationInterval,
                columns: settings.columns, rows: settings.rows,
                filter: settings.videoFilter,
                lowPowerMode: settings.lowPowerMode,
                desktopPresentationEnabled: demand.desktop,
                saverBridge: saverBridge)
            controller.userPaused = demand.userPaused
            controller.takeoverKeymap =
                TakeoverKeymap(buttonAssignments: settings.takeoverControls)
            controller.fullscreenTakeover = settings.fullscreenTakeover
            controller.shuffleDisplays = settings.shuffleDisplays
            controller.onTakeoverEnded = { [weak self] in self?.refreshMenuTitles() }
            self.controller = controller
        } catch {
            log("\(error)")
            saverBridge.markPlaybackUnavailable()
            if interactive { showStartError(error) }
        }
        refreshMenuTitles()
    }

    private func handleNothingToPlay(interactive: Bool) {
        log("no configured rom/movie matches; playback not started")
        saverBridge?.markPlaybackUnavailable()
        if interactive {
            let alert = NSAlert()
            alert.messageText = "Nothing to Play"
            alert.informativeText = """
                Set a ROM folder and a Movies folder in Settings. Movies \
                (.fm2) are matched to ROMs (.nes) by the checksum in \
                their header. With "Include games without movies" on, \
                ROMs alone are enough; otherwise at least one movie must \
                match a ROM.
                """
            alert.alertStyle = .warning
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            openSettings()
        }
        refreshMenuTitles()
    }

    private func showStartError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could Not Start Wallpaper"
        alert.informativeText = "\(error)"
        alert.alertStyle = .critical
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func stopPlayback() {
        startGeneration &+= 1
        startInFlight = false
        pendingInteractiveStart = false
        controller?.shutdown()
        controller = nil
        refreshMenuTitles()
    }

    func shutdown() {
        stopPlayback()
        saverBridge?.shutdown()
        saverBridge = nil
    }

    private func log(_ msg: String) {
        FileHandle.standardError.write(Data("nes-wallpaper: \(msg)\n".utf8))
    }
}
