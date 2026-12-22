// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import AppKit
import CShm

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
        let idx = nes_shm_load(&shm.pointee.front)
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

/// One wallpaper tile: a nes-helper child process publishing frames into a
/// shared frame file (see SharedFrames), plus the app-side reader for it.
public final class TileProcess: TileFrameSource {
    enum SharedMemoryOpenOutcome: Equatable {
        case opened
        case unavailable
        case sizeMismatch(width: Int, height: Int)
    }

    public let shmName: String

    private let process: Process
    private let stdin: FileHandle
    private let stateLock = NSLock()
    private let stdinLock = NSLock()
    private var shm: UnsafeMutablePointer<nes_shm_t>?
    private var terminationSignaled = false
    private var terminated = false

    public init(helper: URL, shmName: String, rom: String, movie: String?,
                startFrame: Int = 0, loop: Bool = true,
                filter: VideoFilter = .none, lowPowerMode: Bool = false) throws {
        self.shmName = shmName
        var arguments = ["--shm", shmName, "--rom", rom, "--filter", filter.rawValue]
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

    public var isRunning: Bool { process.isRunning }

    var isTerminated: Bool {
        stateLock.withLock { terminated || terminationSignaled }
    }

    private var isFinished: Bool {
        stateLock.withLock { terminated }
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
            if let shm {
                let size = (Int(shm.pointee.width), Int(shm.pointee.height))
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
            if let mapped = nes_shm_open(shmName) {
                let width = Int(mapped.pointee.width)
                let height = Int(mapped.pointee.height)
                if let expectedSize, (width, height) != expectedSize {
                    nes_shm_close(mapped, shmName, 0)
                    return .sizeMismatch(width: width, height: height)
                }
                var shouldCloseMapped = false
                let outcome: SharedMemoryOpenOutcome = stateLock.withLock {
                    if terminated || terminationSignaled {
                        shouldCloseMapped = true
                        return .unavailable
                    }
                    if shm != nil {
                        shouldCloseMapped = true
                        return .opened
                    }
                    shm = mapped
                    return .opened
                }
                if shouldCloseMapped {
                    nes_shm_close(mapped, shmName, 0)
                }
                return outcome
            }
            if !process.isRunning || Date() >= deadline { return .unavailable }
            usleep(50_000)
        }
    }

    public var frameCount: UInt32 {
        stateLock.withLock {
            guard let shm else { return 0 }
            return nes_shm_load(&shm.pointee.frame_count)
        }
    }

    /// Frame dimensions from the shm header, once the segment is open.
    public var frameSize: (width: Int, height: Int)? {
        stateLock.withLock {
            guard let shm else { return nil }
            return (Int(shm.pointee.width), Int(shm.pointee.height))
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
            guard let shm else { return nil }
            let count = nes_shm_load(&shm.pointee.frame_count)
            let idx = nes_shm_load(&shm.pointee.front)
            let result = body(nes_shm_pixels(shm, idx), Int(shm.pointee.pitch))
            return (count, result)
        }
    }

    public func pause() { send("pause\n") }
    public func resume() { send("resume\n") }
    public func setLowPowerMode(_ enabled: Bool) {
        send(enabled ? "low-power\n" : "normal-power\n")
    }

    /// Whether the helper is still driven by its TAS movie, from the shm
    /// header (false once taken over, or after a non-looped movie ends).
    public var moviePlaying: Bool {
        stateLock.withLock {
            guard let shm else { return false }
            return nes_shm_load(&shm.pointee.movie_playing) != 0
        }
    }

    public var movieFrame: UInt32 {
        stateLock.withLock {
            guard let shm else { return 0 }
            return nes_shm_load(&shm.pointee.movie_frame)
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
        let toClose = stateLock.withLock { () -> UnsafeMutablePointer<nes_shm_t>? in
            terminated = true
            let existing = shm
            shm = nil
            return existing
        }
        if let toClose {
            nes_shm_close(toClose, shmName, 0)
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
