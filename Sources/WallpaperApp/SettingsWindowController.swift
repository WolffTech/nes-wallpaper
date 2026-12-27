// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import AppKit
import ServiceManagement
import Sparkle
import SwiftUI
import NESWallpaperCore

/// Backing model for the settings form. Edits stay local until `apply()`
/// commits them to UserDefaults and notifies the menu-bar controller.
final class SettingsModel: ObservableObject {
    @Published var romsDir: String?
    @Published var moviesDir: String?
    @Published var columns = 3
    @Published var rows = 2
    @Published var rotationMinutes = 10
    @Published var includeROMsWithoutMovies = true
    @Published var videoFilter = VideoFilter.none
    @Published var showDockIcon = false
    @Published var showDesktopWallpaper = true
    @Published var shuffleDisplays = false

    var onApply: (() -> Void)?
    var onShuffleDisplaysChanged: (() -> Void)?

    func load() {
        let settings = WallpaperSettings.load()
        romsDir = settings.romsDir
        moviesDir = settings.moviesDir
        columns = settings.columns
        rows = settings.rows
        rotationMinutes = settings.rotationMinutes
        includeROMsWithoutMovies = settings.includeROMsWithoutMovies
        videoFilter = settings.videoFilter
        showDockIcon = settings.showDockIcon
        showDesktopWallpaper = settings.showDesktopWallpaper
        shuffleDisplays = settings.shuffleDisplays
    }

    /// Saved immediately rather than via Apply: only the layout changes,
    /// so the running grid needs no restart.
    func setShuffleDisplays(_ enabled: Bool) {
        shuffleDisplays = enabled
        var settings = WallpaperSettings.load()
        settings.shuffleDisplays = enabled
        settings.save()
        onShuffleDisplaysChanged?()
    }

    func apply() {
        var settings = WallpaperSettings.load()
        settings.romsDir = romsDir
        settings.moviesDir = moviesDir
        settings.columns = columns
        settings.rows = rows
        settings.rotationMinutes = max(0, rotationMinutes)
        settings.includeROMsWithoutMovies = includeROMsWithoutMovies
        settings.videoFilter = videoFilter
        settings.showDockIcon = showDockIcon
        settings.showDesktopWallpaper = showDesktopWallpaper
        settings.save()
        onApply?()
    }
}

/// Login-item state, applied immediately rather than via the Apply button:
/// the system (SMAppService), not UserDefaults, is the source of truth.
final class LoginItemModel: ObservableObject {
    @Published var enabled = false
    @Published var lastError: String?

    /// SMAppService can only register an installed .app bundle, not the
    /// bare SwiftPM executable used during development.
    let available = Bundle.main.bundleURL.pathExtension == "app"

    func load() {
        guard available else { return }
        enabled = SMAppService.mainApp.status == .enabled
        lastError = nil
    }

    func set(_ wantEnabled: Bool) {
        guard available else { return }
        do {
            if wantEnabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        enabled = SMAppService.mainApp.status == .enabled
    }
}

enum SaverInstallState {
    case notInstalled, outdated, current
}

/// Installs the bundled screensaver into ~/Library/Screen Savers. Like the
/// login item, this needs the installed .app (the bare SwiftPM executable
/// has no Resources to copy from).
final class SaverInstallModel: ObservableObject {
    @Published var state = SaverInstallState.notInstalled
    @Published var lastError: String?

    static let revisionInfoKey = "NESWallpaperSaverRevision"
    static let promptedRevisionKey = "PromptedSaverRevision"

    private static let defaultBundledURL = Bundle.main
        .url(forResource: "NES Wallpaper", withExtension: "saver")
    private static let defaultDestinationURL = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Screen Savers/NES Wallpaper.saver")
    static let systemSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension")

    private let bundledURL: URL?
    private let destinationURL: URL
    private let defaults: UserDefaults
    private let openURL: (URL) -> Void

    init(
        bundledURL: URL? = SaverInstallModel.defaultBundledURL,
        destinationURL: URL = SaverInstallModel.defaultDestinationURL,
        defaults: UserDefaults = .standard,
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.bundledURL = bundledURL
        self.destinationURL = destinationURL
        self.defaults = defaults
        self.openURL = openURL
    }

    var available: Bool { bundledURL != nil }
    var installed: Bool { state != .notInstalled }

    var shouldPromptForUpdate: Bool {
        state == .outdated
            && defaults.integer(forKey: Self.promptedRevisionKey) < bundledRevision
    }

    func recordUpdatePrompt() {
        defaults.set(bundledRevision, forKey: Self.promptedRevisionKey)
    }

    private var bundledRevision: Int { bundledURL.map(Self.revision) ?? 0 }

    private static func revision(of saver: URL) -> Int {
        let info = NSDictionary(
            contentsOf: saver.appendingPathComponent("Contents/Info.plist"))
        return info?[revisionInfoKey] as? Int ?? 0
    }

    private func refreshState() {
        if !FileManager.default.fileExists(atPath: destinationURL.path) {
            state = .notInstalled
        } else if Self.revision(of: destinationURL) < bundledRevision {
            state = .outdated
        } else {
            state = .current
        }
    }

    func statusSubtitle(loginItemAvailable: Bool, loginItemEnabled: Bool) -> String {
        guard installed else { return "Not installed" }
        if state == .outdated { return "Update available" }
        if loginItemAvailable && !loginItemEnabled {
            return "Installed \u{00B7} Launch at Login off"
        }
        return "Installed"
    }

    func load() {
        refreshState()
        lastError = nil
    }

    func install() {
        guard let bundledURL else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            // Replace, not merge: stale Contents must never survive.
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.copyItem(at: bundledURL, to: destinationURL)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        refreshState()
    }

    func uninstall() {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        refreshState()
    }

    // The ScreenSaver pane moved under Wallpaper in macOS 26; the old URL still resolves.
    func openSystemSettings() {
        guard let url = Self.systemSettingsURL else { return }
        openURL(url)
    }
}

/// Sparkle update preferences, applied immediately rather than via the Apply
/// button: Sparkle's own user defaults, not WallpaperSettings, are the source
/// of truth. Like the login item, this only functions from the installed
/// .app bundle (see UpdaterController.available).
final class UpdatesModel: ObservableObject {
    @Published var automaticallyChecks = false
    @Published var canCheckNow = false

    let available = UpdaterController.available
    let versionText: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "Version \(version) (\(build))"
    }()

    private weak var updater: SPUUpdater?
    private var canCheckObservation: NSKeyValueObservation?

    func attach(_ updater: SPUUpdater) {
        self.updater = updater
        canCheckObservation = updater.observe(
            \.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            self?.canCheckNow = updater.canCheckForUpdates
        }
        load()
    }

    /// Reloaded on show(): Sparkle's own permission prompt can flip the
    /// automatic-checks preference behind the window's back.
    func load() {
        automaticallyChecks = updater?.automaticallyChecksForUpdates ?? false
    }

    func setAutomaticallyChecks(_ enabled: Bool) {
        updater?.automaticallyChecksForUpdates = enabled
        load()
    }

    func checkNow() {
        updater?.checkForUpdates()
    }
}

/// Panes of the settings window. Splitting the form across tabs keeps every
/// pane short enough to fit without scrolling at the window's fixed size.
enum SettingsTab: Hashable {
    case library, display, controls, general
}

/// View-local UI state. An ObservableObject rather than `@State` so the app
/// still builds with the Command Line Tools toolchain, which has no SwiftUI
/// macro plugin (`@State` is a macro; `@Published`/`@ObservedObject` are not).
final class SettingsTabModel: ObservableObject {
    @Published var tab = SettingsTab.library
    @Published var showingSaverSetup = false
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var loginItem: LoginItemModel
    @ObservedObject var saverInstall: SaverInstallModel
    @ObservedObject var controls: ControlsModel
    @ObservedObject var updates: UpdatesModel
    @ObservedObject var tabModel: SettingsTabModel

    // Header strip, pane, footer strip. A TabView would nest its own bordered
    // panel inside the window, leaving three competing background shades; the
    // segmented picker keeps the pane flush so the window reads as one surface.
    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $tabModel.tab) {
                Text("Library").tag(SettingsTab.library)
                Text("Display").tag(SettingsTab.display)
                Text("Controls").tag(SettingsTab.controls)
                Text("General").tag(SettingsTab.general)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 380)
            .padding(12)

            Divider()
            selectedPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack {
                Spacer()
                Button("Apply") {
                    NSApp.keyWindow?.makeFirstResponder(nil) // commit an in-progress field edit
                    model.apply()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 520, height: 480)
        .sheet(isPresented: $tabModel.showingSaverSetup) {
            ScreenSaverSetupSheet(
                saverInstall: saverInstall,
                loginItem: loginItem,
                onDismiss: { tabModel.showingSaverSetup = false })
        }
    }

    @ViewBuilder private var selectedPane: some View {
        switch tabModel.tab {
        case .library: libraryTab
        case .display: displayTab
        case .controls: ControlsPane(model: controls)
        case .general: generalTab
        }
    }

    private var libraryTab: some View {
        Form {
            Section {
                folderRow(title: "ROM Folder", path: model.romsDir) {
                    model.romsDir = $0
                }
                folderRow(title: "Movies Folder", path: model.moviesDir) {
                    model.moviesDir = $0
                }
                Toggle("Include games without movies",
                       isOn: $model.includeROMsWithoutMovies)
            }
        }
        .formStyle(.grouped)
    }

    private var displayTab: some View {
        Form {
            Section {
                Picker("Columns", selection: $model.columns) {
                    ForEach(1..<9, id: \.self) { Text("\($0)").tag($0) }
                }
                Picker("Rows", selection: $model.rows) {
                    ForEach(1..<7, id: \.self) { Text("\($0)").tag($0) }
                }
                Toggle("Shuffle tiles on each display", isOn: Binding(
                    get: { model.shuffleDisplays },
                    set: { model.setShuffleDisplays($0) }))
            }
            Section {
                Picker("Video Filter", selection: $model.videoFilter) {
                    ForEach(VideoFilter.allCases, id: \.self) {
                        Text($0.displayName).tag($0)
                    }
                }
                LabeledContent("Rotate Every") {
                    TextField("Minutes", value: $model.rotationMinutes, format: .number)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 50)
                        .labelsHidden()
                    Text(model.rotationMinutes == 1 ? "minute" : "minutes")
                        .foregroundStyle(.secondary)
                    Stepper("Minutes", value: $model.rotationMinutes, in: 0...1440)
                        .labelsHidden()
                }
            }
            Section("While Playing") {
                Toggle("Enlarge game to full screen",
                       isOn: Binding(
                           get: { controls.fullscreenTakeover },
                           set: { controls.setFullscreenTakeover($0) }))
            }
        }
        .formStyle(.grouped)
    }

    private var generalTab: some View {
        Form {
            Section {
                Toggle("Show App Icon in Dock", isOn: $model.showDockIcon)
                Toggle("Show Wallpaper on Desktop",
                       isOn: $model.showDesktopWallpaper)
                Toggle("Launch at Login", isOn: Binding(
                    get: { loginItem.enabled },
                    set: { loginItem.set($0) }))
                    .disabled(!loginItem.available)
            } footer: {
                if let error = loginItem.lastError {
                    note(Text(error).foregroundStyle(.red))
                }
            }
            Section {
                LabeledContent {
                    Button(saverInstall.installed ? "Manage\u{2026}" : "Set Up\u{2026}") {
                        saverInstall.load()
                        loginItem.load()
                        tabModel.showingSaverSetup = true
                    }
                    .disabled(!saverInstall.installed && !saverInstall.available)
                } label: {
                    Text("Screen Saver")
                    Text(saverInstall.statusSubtitle(
                        loginItemAvailable: loginItem.available,
                        loginItemEnabled: loginItem.enabled))
                }
            } footer: {
                if let error = saverInstall.lastError {
                    note(Text(error).foregroundStyle(.red))
                }
            }
            Section {
                LabeledContent {
                    Button("Check Now") { updates.checkNow() }
                        .disabled(!updates.available || !updates.canCheckNow)
                } label: {
                    Text("Software Updates")
                    Text(updates.versionText)
                }
                Toggle("Check for Updates Automatically", isOn: Binding(
                    get: { updates.automaticallyChecks },
                    set: { updates.setAutomaticallyChecks($0) }))
                    .disabled(!updates.available)
            }
        }
        .formStyle(.grouped)
    }

    /// Section footers default to trailing alignment inside a grouped form's
    /// LabeledContent rows; explanatory text reads better flush left.
    private func note(_ text: Text) -> some View {
        text
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func folderRow(title: String, path: String?,
                           onChoose: @escaping (String) -> Void) -> some View {
        LabeledContent {
            Button("Choose") {
                if let picked = Self.chooseFolder(title: "Choose \(title)", current: path) {
                    onChoose(picked)
                }
            }
        } label: {
            Text(title)
            Text(path ?? "Not set")
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private static func chooseFolder(title: String, current: String?) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if let current {
            panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }
}

struct ScreenSaverSetupSheet: View {
    @ObservedObject var saverInstall: SaverInstallModel
    @ObservedObject var loginItem: LoginItemModel
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Screen Saver")
                    .font(.headline)
                Text("Plays the grid as your screen saver, including on the lock screen.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 16)

            VStack(spacing: 0) {
                setupStep(
                    number: 1,
                    completed: saverInstall.state == .current,
                    title: "Install Screen Saver",
                    subtitle: "Copies NES Wallpaper.saver into ~/Library/Screen Savers.",
                    error: saverInstall.lastError
                ) {
                    switch saverInstall.state {
                    case .current:
                        Text("Installed")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    case .outdated:
                        Button("Update") {
                            saverInstall.install()
                        }
                    case .notInstalled:
                        Button("Install") {
                            saverInstall.install()
                        }
                        .disabled(!saverInstall.available)
                    }
                }

                Divider()
                    .padding(.leading, 48)

                setupStep(
                    number: 2,
                    completed: loginItem.enabled,
                    title: "Launch at Login",
                    subtitle: "Keeps the menu-bar app running so the screen saver receives live frames.",
                    error: loginItem.lastError
                ) {
                    Toggle("Launch at Login", isOn: Binding(
                        get: { loginItem.enabled },
                        set: { loginItem.set($0) }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .disabled(!loginItem.available)
                }

                Divider()
                    .padding(.leading, 48)

                setupStep(
                    number: 3,
                    completed: false,
                    title: "Choose \u{201C}NES Wallpaper\u{201D} in System Settings",
                    subtitle: "Pick \u{201C}NES Wallpaper\u{201D} under Wallpaper \u{2192} Screen Saver.",
                    error: nil
                ) {
                    Button("Open System Settings") {
                        saverInstall.openSystemSettings()
                    }
                    .disabled(!saverInstall.installed)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .padding(.horizontal, 20)

            Divider()
                .padding(.top, 20)

            HStack(spacing: 8) {
                if saverInstall.installed {
                    Button("Reinstall") {
                        saverInstall.install()
                    }
                    .disabled(!saverInstall.available)
                    Button("Uninstall", role: .destructive) {
                        saverInstall.uninstall()
                    }
                }
                Spacer()
                Button("Done") {
                    onDismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 480)
    }

    private func setupStep<Control: View>(
        number: Int,
        completed: Bool,
        title: String,
        subtitle: String,
        error: String?,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            stepBadge(number: number, completed: completed)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            control()
                .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func stepBadge(number: Int, completed: Bool) -> some View {
        if completed {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(.green)
                .frame(width: 22, height: 22)
        } else {
            Circle()
                .fill(Color.secondary.opacity(0.18))
                .frame(width: 20, height: 20)
                .overlay(
                    Text("\(number)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                )
                .frame(width: 22, height: 22)
        }
    }
}

/// Settings window for menu-bar mode. The content is a SwiftUI grouped form;
/// values are committed to UserDefaults by the Apply button, and closing the
/// window just hides it.
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let model = SettingsModel()
    private let loginItem = LoginItemModel()
    private let saverInstall: SaverInstallModel
    private let controls = ControlsModel()
    private let updates = UpdatesModel()
    private let tabModel = SettingsTabModel()

    init(menuBar: MenuBarController, saverInstall: SaverInstallModel) {
        self.saverInstall = saverInstall
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = "NES Wallpaper Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        model.onApply = { [weak menuBar] in menuBar?.settingsApplied() }
        model.onShuffleDisplaysChanged = { [weak menuBar] in
            menuBar?.displayLayoutChanged()
        }
        controls.onChanged = { [weak menuBar] in menuBar?.controlsChanged() }
        controls.onShortcutChanged = { [weak menuBar] shortcut in
            menuBar?.changeTakeoverShortcut(shortcut)
                ?? "Global shortcuts aren\u{2019}t available right now."
        }
        controls.onShortcutRecordingChanged = { [weak menuBar] recording in
            menuBar?.shortcutRecordingChanged(recording)
        }
        if let updater = menuBar.updaterController?.updater {
            updates.attach(updater)
        }
        window.contentViewController = NSHostingController(
            rootView: SettingsView(model: model, loginItem: loginItem,
                                   saverInstall: saverInstall, controls: controls,
                                   updates: updates, tabModel: tabModel))
        window.delegate = self
        model.load()
        loginItem.load()
        saverInstall.load()
        controls.load()
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        model.load()
        loginItem.load() // may have changed in System Settings meanwhile
        saverInstall.load() // user may have deleted the installed saver
        controls.load()
        updates.load() // Sparkle's permission prompt may have flipped it
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // Hide instead of tearing anything down; the controller is reused.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        tabModel.showingSaverSetup = false
        controls.cancelAllRecording()
        sender.orderOut(nil)
        return false
    }
}
