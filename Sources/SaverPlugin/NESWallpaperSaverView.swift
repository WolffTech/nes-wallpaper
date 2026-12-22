// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import ScreenSaver
import NESWallpaperCore

/// A tile slot whose frame file could not be mapped; renders as a black
/// cell, same as a dead tile does on the wallpaper.
private struct EmptyTile: TileFrameSource {
    var frameCount: UInt32 { 0 }
    func withFrontBuffer<R>(_ body: (UnsafeRawPointer, _ bytesPerRow: Int) -> R)
        -> (frameCount: UInt32, result: R)? { nil }
}

/// The screensaver half of the wallpaper: a thin read-only client of the
/// frame files the app's helpers are already writing. It spawns nothing and
/// composites the same grid with the same Metal renderer, inside the
/// sandboxed legacyScreenSaver host. Coordination with the app is entirely
/// file-based (see SharedFrames): the manifest tells us what to map, and our
/// heartbeat tells the app to keep emulating while the screen is locked.
@objc(NESWallpaperSaverView)
public final class NESWallpaperSaverView: ScreenSaverView {
    private var context: MetalContext?
    private var metalView: WallpaperMetalView?
    private var renderer: TileGridRenderer?
    private var tiles: [any TileFrameSource] = []
    private var tilePaths: [String] = []
    private var gridShape: (columns: Int, rows: Int, width: Int, height: Int, filter: VideoFilter)?
    /// Whether the renderer currently has a shuffled layout. Each display
    /// gets its own saver instance, so each shuffles independently.
    private var layoutShuffled = false
    /// Heartbeat + manifest polling; runs only between start/stopAnimation.
    private var pollTimer: Timer?
    private let manifestReader = SharedFrames.ManifestReader()
    private let statusLabel = NSTextField(labelWithString: "")
    /// Heartbeat transport: loopback UDP to the port from the manifest.
    /// (The app cannot read files we write — our container is TCC-protected
    /// even against same-user processes — but network-client is entitled.)
    private var beatSocket: Int32 = -1
    private var beatPort: UInt16 = 0
    /// Stamped by animateOneFrame; the heartbeat stops when animation
    /// stops, however that happens — dismissal the OS never delivered,
    /// display sleep — so a lingering instance can't pin the emulators
    /// awake, and they pause seconds after frames stop being consumed.
    private var lastAnimatedAt = Date.distantPast
    private var sentInitialBeat = false
    private var manifestRetryWork: DispatchWorkItem?

    public override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        animationTimeInterval = Self.animationInterval(lowPowerMode: false)
        setupStatusLabel()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        animationTimeInterval = Self.animationInterval(lowPowerMode: false)
        setupStatusLabel()
    }

    static func animationInterval(lowPowerMode: Bool) -> TimeInterval {
        lowPowerMode ? (1.0 / 30.0) : (1.0 / 60.0)
    }

    @discardableResult
    func applyLowPowerCadence(_ lowPowerMode: Bool) -> Bool {
        let interval = Self.animationInterval(lowPowerMode: lowPowerMode)
        guard animationTimeInterval != interval else { return false }
        animationTimeInterval = interval
        return true
    }

    // MARK: - Lifecycle

    public override func startAnimation() {
        super.startAnimation()
        sentInitialBeat = false
        manifestRetryWork?.cancel()
        manifestRetryWork = nil
        reloadManifest()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.pollTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        pollTick()
    }

    public override func stopAnimation() {
        super.stopAnimation()
        sentInitialBeat = false
        manifestRetryWork?.cancel()
        manifestRetryWork = nil
        pollTimer?.invalidate()
        pollTimer = nil
        if beatSocket >= 0 {
            close(beatSocket)
            beatSocket = -1
        }
        // Sonoma+ is known to leave the host process (and sometimes the
        // saver instance) alive after dismissal, which would keep burning
        // GPU time. Exiting is the community workaround (see XScreenSaver
        // 6.08). The System Settings preview must not kill its host.
        if !isPreview { exit(0) }
    }

    public override func animateOneFrame() {
        lastAnimatedAt = Date()
        if !sentInitialBeat, beatPort != 0 {
            sentInitialBeat = true
            sendBeat()
            scheduleFastManifestReload(remainingAttempts: 10)
        }
        if let renderer { renderer.draw(tiles: tiles, range: 0..<tiles.count) }
    }

    private func scheduleFastManifestReload(remainingAttempts: Int) {
        manifestRetryWork?.cancel()
        manifestRetryWork = nil
        guard remainingAttempts > 0, isAnimating else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isAnimating else { return }
            self.reloadManifest()
            let needsMore = self.tiles.isEmpty
                || self.tiles.contains(where: { !($0 is MappedTile) })
            if needsMore {
                self.scheduleFastManifestReload(remainingAttempts: remainingAttempts - 1)
            }
        }
        manifestRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    // MARK: - Heartbeat

    private func pollTick() {
        sendBeat()
        reloadManifest()
    }

    private func sendBeat() {
        // Beat only while frames are actually being consumed; see
        // lastAnimatedAt. The app pauses within its freshness window (4s)
        // of the last beat.
        guard beatPort != 0, isAnimating,
              Date().timeIntervalSince(lastAnimatedAt) < 2 else { return }
        if beatSocket < 0 {
            beatSocket = socket(AF_INET, SOCK_DGRAM, 0)
            guard beatSocket >= 0 else { return }
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = beatPort.bigEndian
        var payload: UInt8 = 1
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(beatSocket, &payload, 1, 0, sa,
                       socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    // MARK: - Manifest / tile mapping

    private func reloadManifest() {
        guard let manifest = manifestReader.read(),
              kill(manifest.pid, 0) == 0 || errno != ESRCH else {
            // No wallpaper app behind the manifest (not running, or it
            // crashed and left a stale file): show why the screen is empty.
            tearDownRenderer()
            statusLabel.stringValue = "NES Wallpaper is not running"
            statusLabel.isHidden = false
            return
        }
        beatPort = UInt16(clamping: manifest.heartbeatPort)
        let lowPower = manifest.lowPowerMode ?? false
        applyLowPowerCadence(lowPower)

        if manifest.tiles.isEmpty {
            tearDownRenderer()
            statusLabel.stringValue = manifest.playbackState == .unavailable
                ? "NES Wallpaper could not start"
                : "Starting NES Wallpaper\u{2026}"
            statusLabel.isHidden = false
            return
        }
        statusLabel.isHidden = true

        let filter = manifest.videoFilter ?? .none
        let shape = (manifest.columns, manifest.rows,
                     manifest.tileWidth, manifest.tileHeight, filter)
        if renderer == nil || gridShape ?? (0, 0, 0, 0, .none) != shape {
            rebuildRenderer(manifest: manifest)
        }
        guard let renderer else { return }
        metalView?.lowPowerMode = lowPower

        // Like the wallpaper, the main display keeps the grid order; other
        // displays shuffle. Instances can't see each other's layouts, so a
        // shuffle only avoids the main display's order.
        let shuffle = (manifest.shuffleDisplays ?? false) && !isPreview
            && !isOnPrimaryDisplay
        if shuffle != layoutShuffled {
            let identity = TileLayout.identity(count: manifest.columns * manifest.rows)
            renderer.layout = shuffle
                ? .shuffled(count: identity.count, avoiding: [identity])
                : identity
            layoutShuffled = shuffle
        }

        // Remap tiles whose path changed (rotation), and keep retrying
        // slots that never mapped (helper still starting, or tile dead).
        for (index, path) in manifest.tiles.enumerated()
        where index < tiles.count {
            let mapped = tiles[index] is MappedTile
            guard !mapped || tilePaths[index] != path else { continue }
            tiles[index] = MappedTile(path: path) ?? EmptyTile()
            tilePaths[index] = path
            // A fresh mapping restarts frame_count; never trust a
            // coincidental match with the previous occupant.
            renderer.invalidateTile(index)
        }
    }

    private func rebuildRenderer(manifest: SharedFrames.Manifest) {
        tearDownRenderer()
        do {
            let context = try self.context ?? MetalContext()
            self.context = context
            let view = WallpaperMetalView(
                frame: bounds, device: context.device,
                lowPowerMode: manifest.lowPowerMode ?? false)
            view.autoresizingMask = [.width, .height]
            addSubview(view, positioned: .below, relativeTo: statusLabel)
            let filter = manifest.videoFilter ?? .none
            renderer = try TileGridRenderer(
                context: context, view: view,
                columns: manifest.columns, rows: manifest.rows,
                tileWidth: manifest.tileWidth, tileHeight: manifest.tileHeight,
                filter: filter)
            metalView = view
            gridShape = (manifest.columns, manifest.rows,
                         manifest.tileWidth, manifest.tileHeight, filter)
            let slots = manifest.columns * manifest.rows
            tiles = Array(repeating: EmptyTile(), count: slots)
            tilePaths = Array(repeating: "", count: slots)
        } catch {
            tearDownRenderer()
            statusLabel.stringValue = "NES Wallpaper: no Metal device"
            statusLabel.isHidden = false
        }
    }

    private func tearDownRenderer() {
        metalView?.removeFromSuperview()
        metalView = nil
        renderer = nil
        gridShape = nil
        layoutShuffled = false
        tiles = []
        tilePaths = []
    }

    /// NSScreen.screens.first is the display with the menu bar.
    private var isOnPrimaryDisplay: Bool {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = window?.screen,
              let primary = NSScreen.screens.first else { return true }
        return (screen.deviceDescription[key] as? NSNumber)
            == (primary.deviceDescription[key] as? NSNumber)
    }

    // MARK: - Fallback

    private func setupStatusLabel() {
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: isPreview ? 11 : 24, weight: .medium)
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        statusLabel.isHidden = true
    }

    public override func draw(_ rect: NSRect) {
        // Black behind the Metal view (and alone, when there is no grid).
        NSColor.black.setFill()
        rect.fill()
    }
}
