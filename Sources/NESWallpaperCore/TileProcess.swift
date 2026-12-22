// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import AppKit
import CShm
import Metal

/// Anything TileGridRenderer can pull frames from: the app's live helper
/// processes, or the screensaver's read-only mappings of their frame files.
public protocol TileFrameSource {
    /// Frames published so far; the renderer skips the upload when unchanged.
    var frameCount: UInt32 { get }
    /// Runs body with the last completed buffer and its bytesPerRow,
    /// returning the frame count sampled alongside it; nil while no
    /// segment is mapped.
    func withFrontBuffer<R>(_ body: (UnsafeRawPointer, _ bytesPerRow: Int) -> R)
        -> (frameCount: UInt32, result: R)?
    func frontTexture(for device: MTLDevice)
        -> (frameCount: UInt32, texture: MTLTexture)?
}

public extension TileFrameSource {
    func frontTexture(for device: MTLDevice)
        -> (frameCount: UInt32, texture: MTLTexture)?
    {
        nil
    }
}

public enum TileTransport: Equatable, Sendable {
    case posix(name: String)
    case file(path: String)

    public var identifier: String {
        switch self {
        case .posix(let name): return name
        case .file(let path): return path
        }
    }
}

private final class MappedShmRegion {
    let shm: UnsafeMutablePointer<nes_shm_t>
    let mappedLength: Int
    let isPosix: Bool

    init(shm: UnsafeMutablePointer<nes_shm_t>, isPosix: Bool) {
        self.shm = shm
        self.mappedLength = Int(nes_shm_mapped_size(shm))
        self.isPosix = isPosix
    }

    deinit {
        if isPosix {
            nes_shm_close_posix(shm, nil, 0)
        } else {
            nes_shm_close(shm, nil, 0)
        }
    }
}

private final class ZeroCopyMetalBacking {
    let deviceID: ObjectIdentifier
    let buffer: MTLBuffer
    let textures: (MTLTexture, MTLTexture)

    init?(device: MTLDevice, region: MappedShmRegion) {
        guard device.hasUnifiedMemory else { return nil }
        let shm = region.shm
        guard shm.pointee.version == NES_SHM_VERSION_V3 else { return nil }

        let pageSize = Int(getpagesize())
        guard region.mappedLength > 0,
              region.mappedLength.isMultiple(of: pageSize) else { return nil }

        let align = max(1, device.minimumLinearTextureAlignment(for: .bgra8Unorm))
        let width = Int(shm.pointee.width)
        let height = Int(shm.pointee.height)
        let pitch = Int(shm.pointee.pitch)
        let offset0 = Int(nes_shm_pixel_offset(shm, 0))
        let offset1 = Int(nes_shm_pixel_offset(shm, 1))
        let bufBytes = Int(nes_shm_buf_bytes(shm.pointee.pitch, shm.pointee.height))

        guard pitch.isMultiple(of: align),
              offset0.isMultiple(of: align),
              offset1.isMultiple(of: align),
              offset1 + bufBytes <= region.mappedLength else { return nil }

        guard let buffer = device.makeBuffer(
            bytesNoCopy: UnsafeMutableRawPointer(shm),
            length: region.mappedLength,
            options: .storageModeShared,
            deallocator: { _, _ in
                withExtendedLifetime(region) {}
            }
        ) else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead

        guard let texture0 = buffer.makeTexture(
            descriptor: descriptor, offset: offset0, bytesPerRow: pitch),
              let texture1 = buffer.makeTexture(
            descriptor: descriptor, offset: offset1, bytesPerRow: pitch)
        else { return nil }

        self.deviceID = ObjectIdentifier(device)
        self.buffer = buffer
        self.textures = (texture0, texture1)
    }

    func texture(at index: UInt32) -> MTLTexture {
        index == 0 ? textures.0 : textures.1
    }
}

/// Read-only mapping of one tile's frame file, for readers outside the app
/// (the screensaver plugin). The writer is not our child: the mapping just
/// goes quiet when the helper dies, and the file vanishes for later opens.
public final class MappedTile: TileFrameSource {
    private let shm: UnsafeMutablePointer<nes_shm_t>
    public let path: String

    public init?(path: String) {
        guard let shm = nes_shm_open(path) else { return nil }
        self.shm = shm
        self.path = path
    }

    deinit { nes_shm_close(shm, path, 0) }

    public var frameCount: UInt32 { nes_shm_load(&shm.pointee.frame_count) }

    public var frameSize: (width: Int, height: Int) {
        (Int(shm.pointee.width), Int(shm.pointee.height))
    }

    public func withFrontBuffer<R>(_ body: (UnsafeRawPointer, _ bytesPerRow: Int) -> R)
        -> (frameCount: UInt32, result: R)?
    {
        let count = nes_shm_load(&shm.pointee.frame_count)
        let idx = nes_shm_load(&shm.pointee.front) & 1
        let result = body(nes_shm_pixels(shm, idx), Int(shm.pointee.pitch))
        return (count, result)
    }
}

/// NES controller button mask, matching the FM2/FCEUX bit order the helper
/// passes straight to fceux_set_joypad.
public struct NESButtons: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let a = NESButtons(rawValue: 1 << 0)
    public static let b = NESButtons(rawValue: 1 << 1)
    public static let select = NESButtons(rawValue: 1 << 2)
    public static let start = NESButtons(rawValue: 1 << 3)
    public static let up = NESButtons(rawValue: 1 << 4)
    public static let down = NESButtons(rawValue: 1 << 5)
    public static let left = NESButtons(rawValue: 1 << 6)
    public static let right = NESButtons(rawValue: 1 << 7)
}

/// One wallpaper tile: a nes-helper child process publishing frames into
/// shared memory (POSIX RAM or file-backed), plus the app-side reader for it.
public final class TileProcess: TileFrameSource {
    enum SharedMemoryOpenOutcome: Equatable {
        case opened
        case unavailable
        case sizeMismatch(width: Int, height: Int)
    }

    public let transport: TileTransport
    public var shmName: String { transport.identifier }
    public var saverMirrorPath: String? {
        stateLock.withLock { _saverMirrorPath }
    }

    private let process: Process
    private let stdin: FileHandle
    private let stateLock = NSLock()
    private let stdinLock = NSLock()
    private var region: MappedShmRegion?
    private var metalBacking: ZeroCopyMetalBacking?
    private var zeroCopyUnavailable = false
    private var _saverMirrorPath: String?
    private var terminationSignaled = false
    private var terminated = false

    public var isRunning: Bool { process.isRunning }

    var isZeroCopyActive: Bool {
        stateLock.withLock { metalBacking != nil }
    }

    var isTerminated: Bool {
        stateLock.withLock { terminated || terminationSignaled }
    }

    private var isFinished: Bool {
        stateLock.withLock { terminated }
    }

    public init(helper: URL, transport: TileTransport,
                saverMirrorPath: String? = nil,
                rom: String, movie: String?,
                startFrame: Int = 0, loop: Bool = true,
                filter: VideoFilter = .none, lowPowerMode: Bool = false) throws {
        self.transport = transport
        self._saverMirrorPath = saverMirrorPath
        var arguments: [String]
        switch transport {
        case .posix(let name):
            arguments = ["--posix-shm", name]
        case .file(let path):
            arguments = ["--shm", path]
        }
        if let saverMirrorPath {
            arguments += ["--saver-shm", saverMirrorPath]
        }
        arguments += ["--rom", rom, "--filter", filter.helperFilter.rawValue]
        if let movie {
            arguments += ["--movie", movie]
            if startFrame > 0 { arguments += ["--start-frame", String(startFrame)] }
            if loop { arguments.append("--loop") }
        }
        if lowPowerMode { arguments.append("--low-power") }
        let pipe = Pipe()
        process = Process()
        process.executableURL = helper
        process.arguments = arguments
        // Keep a pipe to the helper's stdin: it carries pause/resume, and the
        // helper quits on EOF, so helpers die with the app even if teardown
        // never runs.
        process.standardInput = pipe
        stdin = pipe.fileHandleForWriting
        try process.run()
    }

    public convenience init(helper: URL, shmName: String, rom: String, movie: String?,
                            startFrame: Int = 0, loop: Bool = true,
                            filter: VideoFilter = .none, lowPowerMode: Bool = false) throws {
        try self.init(
            helper: helper, transport: .file(path: shmName),
            saverMirrorPath: nil, rom: rom, movie: movie,
            startFrame: startFrame, loop: loop,
            filter: filter, lowPowerMode: lowPowerMode)
    }

    /// The helper creates the segment only after it has loaded the ROM, so
    /// poll every 50ms until it appears. Returns false on timeout or if the
    /// helper has already exited.
    public func openSharedMemory(timeout: TimeInterval = 5.0) -> Bool {
        openSharedMemory(timeout: timeout, expectedSize: nil) == .opened
    }

    func openSharedMemory(
        timeout: TimeInterval = 5.0,
        expectedSize: (width: Int, height: Int)?
    ) -> SharedMemoryOpenOutcome {
        let initial: SharedMemoryOpenOutcome? = stateLock.withLock {
            if let region {
                let size = (Int(region.shm.pointee.width), Int(region.shm.pointee.height))
                if let expectedSize, size != expectedSize {
                    return .sizeMismatch(width: size.0, height: size.1)
                }
                return .opened
            }
            if terminated || terminationSignaled { return .unavailable }
            return nil
        }
        if let initial { return initial }

        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            if isTerminated { return .unavailable }
            let openedRegion: MappedShmRegion?
            switch transport {
            case .posix(let name):
                if let mapped = nes_shm_open_posix(name) {
                    nes_shm_unlink_posix(name)
                    openedRegion = MappedShmRegion(shm: mapped, isPosix: true)
                } else {
                    openedRegion = nil
                }
            case .file(let path):
                if let mapped = nes_shm_open(path) {
                    openedRegion = MappedShmRegion(shm: mapped, isPosix: false)
                } else {
                    openedRegion = nil
                }
            }
            if let openedRegion {
                let width = Int(openedRegion.shm.pointee.width)
                let height = Int(openedRegion.shm.pointee.height)
                if let expectedSize, (width, height) != expectedSize {
                    return .sizeMismatch(width: width, height: height)
                }
                return stateLock.withLock {
                    if terminated || terminationSignaled { return .unavailable }
                    if region != nil { return .opened }
                    region = openedRegion
                    return .opened
                }
            }
            if !process.isRunning || Date() >= deadline { return .unavailable }
            usleep(50_000)
        }
    }

    public var frameCount: UInt32 {
        stateLock.withLock {
            guard let region else { return 0 }
            return nes_shm_load(&region.shm.pointee.frame_count)
        }
    }

    /// Frame dimensions from the shm header, once the segment is open.
    public var frameSize: (width: Int, height: Int)? {
        stateLock.withLock {
            guard let region else { return nil }
            return (Int(region.shm.pointee.width), Int(region.shm.pointee.height))
        }
    }

    public func frontTexture(for device: MTLDevice)
        -> (frameCount: UInt32, texture: MTLTexture)?
    {
        stateLock.withLock {
            guard let region else { return nil }
            let backing: ZeroCopyMetalBacking?
            if let existing = metalBacking, existing.deviceID == ObjectIdentifier(device) {
                backing = existing
            } else if !zeroCopyUnavailable {
                backing = ZeroCopyMetalBacking(device: device, region: region)
                if let backing {
                    metalBacking = backing
                } else {
                    zeroCopyUnavailable = true
                }
            } else {
                backing = nil
            }
            guard let backing else { return nil }
            let count = nes_shm_load(&region.shm.pointee.frame_count)
            let idx = nes_shm_load(&region.shm.pointee.front) & 1
            return (count, backing.texture(at: idx))
        }
    }

    /// Runs body with the last completed buffer (acquire-load of `front`)
    /// and its bytesPerRow, returning the frame_count sampled alongside it.
    /// Same tearing guarantees as ever: the buffer may be republished while
    /// body runs only if the helper laps a whole frame, which the double
    /// buffer prevents. nil until the segment is open.
    public func withFrontBuffer<R>(_ body: (UnsafeRawPointer, _ bytesPerRow: Int) -> R)
        -> (frameCount: UInt32, result: R)?
    {
        stateLock.withLock {
            guard let region else { return nil }
            let shm = region.shm
            let count = nes_shm_load(&shm.pointee.frame_count)
            let idx = nes_shm_load(&shm.pointee.front) & 1
            let result = body(nes_shm_pixels(shm, idx), Int(shm.pointee.pitch))
            return (count, result)
        }
    }

    public func pause() { send("pause\n") }
    public func resume() { send("resume\n") }
    public func setLowPowerMode(_ enabled: Bool) {
        send(enabled ? "low-power\n" : "normal-power\n")
    }

    public func enableSaverMirror(path: String) {
        stdinLock.withLock {
            guard !isTerminated, process.isRunning else { return }
            stateLock.withLock { _saverMirrorPath = path }
            try? stdin.write(contentsOf: Data("saver-mirror \(path)\n".utf8))
        }
    }

    public func disableSaverMirror() {
        stdinLock.withLock {
            let hadMirror = stateLock.withLock { () -> Bool in
                guard _saverMirrorPath != nil else { return false }
                _saverMirrorPath = nil
                return true
            }
            guard hadMirror, !isTerminated, process.isRunning else { return }
            try? stdin.write(contentsOf: Data("saver-stop\n".utf8))
        }
    }

    /// Whether the helper is still driven by its TAS movie, from the shm
    /// header (false once taken over, or after a non-looped movie ends).
    public var moviePlaying: Bool {
        stateLock.withLock {
            guard let region else { return false }
            return nes_shm_load(&region.shm.pointee.movie_playing) != 0
        }
    }

    public var movieFrame: UInt32 {
        stateLock.withLock {
            guard let region else { return 0 }
            return nes_shm_load(&region.shm.pointee.movie_frame)
        }
    }

    /// Stop movie playback in place; the live pad drives the game from the
    /// next emulated frame.
    public func beginTakeover() { send("takeover\n") }

    /// End live play. The helper hands the tile back by restarting a looped
    /// movie from frame 0; callers may prefer to rotate the tile instead.
    public func endTakeover() { send("release\n") }

    /// Held-button state for pad 0; send on change, not per frame.
    public func sendInput(_ buttons: NESButtons) {
        send(String(format: "input %02X\n", buttons.rawValue))
    }

    private func send(_ command: String) {
        stdinLock.withLock {
            guard !isTerminated, process.isRunning else { return }
            try? stdin.write(contentsOf: Data(command.utf8))
        }
    }

    private func signalTermination() {
        let shouldSignal = stateLock.withLock { () -> Bool in
            guard !terminationSignaled else { return false }
            terminationSignaled = true
            return true
        }
        guard shouldSignal else { return }
        stdinLock.withLock {
            try? stdin.close()
        }
        if process.isRunning { process.terminate() }
    }

    private func finishTermination() {
        let cleanup = stateLock.withLock {
            () -> (MappedShmRegion?, ZeroCopyMetalBacking?, String?) in
            terminated = true
            let oldRegion = region
            let oldBacking = metalBacking
            let oldMirror = _saverMirrorPath
            region = nil
            metalBacking = nil
            zeroCopyUnavailable = false
            _saverMirrorPath = nil
            return (oldRegion, oldBacking, oldMirror)
        }
        _ = cleanup.1
        _ = cleanup.0
        if case .posix(let name) = transport {
            nes_shm_unlink_posix(name)
        }
        if let path = cleanup.2 {
            unlink(path)
        }
    }

    public static func terminateAll(_ tiles: [TileProcess], timeout: TimeInterval = 0.2) {
        let active = tiles.filter { !$0.isFinished }
        guard !active.isEmpty else { return }
        for tile in active { tile.signalTermination() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while active.contains(where: \.isRunning), Date() < deadline {
            usleep(10_000)
        }
        for tile in active { tile.finishTermination() }
    }

    /// Close stdin (the helper quits on EOF), send SIGTERM as well, then
    /// wait briefly for it to exit and unmap the segment.
    public func terminate() {
        Self.terminateAll([self])
    }

    deinit { terminate() }
}
