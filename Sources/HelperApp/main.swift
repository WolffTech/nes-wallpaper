// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import Foundation
import CFCEUX
import CShm

// Usage: nes-helper (--posix-shm <name> | --shm <frame-file-path>)
//        [--saver-shm <frame-file-path>] --rom <path> [--movie <path.fm2>]
//        [--start-frame N] [--loop] [--filter <name>] [--low-power]
//
// Runs one FCEUX instance at the NES NTSC rate and publishes frames into
// shared memory (POSIX RAM by default, or a file-backed mapping) at 60 fps
// normally or 30 fps in Low Power Mode, optionally mirroring frames to a
// file-backed segment while the screensaver is active. Quits on
// SIGTERM/SIGINT, stdin "quit"/EOF, or orphaning. --start-frame
// fast-forwards the movie (unpaced, render skipped) so the tile starts
// mid-game, like the original saver's checkpoints.
//
// stdin is the control channel, one command per line: quit, pause, resume,
// low-power, normal-power, takeover, release, "saver-mirror <path>",
// saver-stop, and "input <hex>" (pad-0 button byte). "takeover" stops movie
// playback in place — game state is preserved and the live pad drives the
// game from the next frame; "release" hands the tile back (the movie
// restarts from frame 0 when --loop is set).

func log(_ msg: String) {
    FileHandle.standardError.write("nes-helper[\(getpid())]: \(msg)\n".data(using: .utf8)!)
}

// Filter name -> (specfilt, specfilteropt) for fceux_set_video_filter.
// Deliberately duplicated from NESWallpaperCore's VideoFilter (the helper
// must not link AppKit); keep the two in sync.
let filterMap: [String: (Int32, Int32)] = [
    "none": (0, 0),
    "hq2x": (1, 0),
    "scale2x": (2, 0),
    "ntsc-composite": (3, 0),
    "ntsc-svideo": (3, 1),
    "ntsc-rgb": (3, 2),
    "ntsc-mono": (3, 3),
    "hq3x": (4, 0),
    "scale3x": (5, 0),
]

enum PrimaryShmTarget {
    case posix(String)
    case file(String)

    var name: String {
        switch self {
        case .posix(let name): return name
        case .file(let path): return path
        }
    }
}

var primaryTarget: PrimaryShmTarget?
var initialSaverShmPath: String?
var romPath: String?
var moviePath: String?
var startFrame = 0
var loopMovie = false
var filterName = "none"
var initialLowPowerMode = false
var badArgs = false

var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "--shm" where !args.isEmpty:
        guard primaryTarget == nil else { badArgs = true; break }
        primaryTarget = .file(args.removeFirst())
    case "--posix-shm" where !args.isEmpty:
        guard primaryTarget == nil else { badArgs = true; break }
        primaryTarget = .posix(args.removeFirst())
    case "--saver-shm" where !args.isEmpty:
        initialSaverShmPath = args.removeFirst()
    case "--rom" where !args.isEmpty: romPath = args.removeFirst()
    case "--movie" where !args.isEmpty: moviePath = args.removeFirst()
    case "--start-frame" where !args.isEmpty:
        guard let n = Int(args.removeFirst()), n >= 0 else { badArgs = true; break }
        startFrame = n
    case "--loop": loopMovie = true
    case "--low-power": initialLowPowerMode = true
    case "--filter" where !args.isEmpty: filterName = args.removeFirst()
    default: badArgs = true
    }
}

guard !badArgs, let primaryTarget, let romPath, let filter = filterMap[filterName] else {
    FileHandle.standardError.write("usage: nes-helper (--posix-shm <name> | --shm <frame-file-path>) [--saver-shm <frame-file-path>] --rom <path> [--movie <path.fm2>] [--start-frame N] [--loop] [--filter \(filterMap.keys.sorted().joined(separator: "|"))] [--low-power]\n".data(using: .utf8)!)
    exit(2)
}

let control = ControlState(
    lowPowerMode: initialLowPowerMode,
    saverMirrorPath: initialSaverShmPath)

// Anchor sidecar ("<movie>.anchors", written by the movie converter): FCEUX
// savestates force-loaded at fixed movie frames to re-sync playback of movies
// recorded on other emulator cores. Format: 'NWAN', u32 version, u32 count,
// then per anchor {u32 frame, u32 size, u8 blob[size]}, frames ascending.
struct MovieAnchors {
    let frames: [Int]
    let blobs: [Data]

    static func load(forMovie moviePath: String) -> MovieAnchors? {
        guard let d = FileManager.default.contents(atPath: moviePath + ".anchors"),
              d.count >= 12, d.prefix(4) == Data("NWAN".utf8) else { return nil }
        func u32(_ o: Int) -> Int {
            Int(d[o]) | Int(d[o + 1]) << 8 | Int(d[o + 2]) << 16 | Int(d[o + 3]) << 24
        }
        guard u32(4) == 1 else { log("anchors: unsupported version"); return nil }
        var frames: [Int] = [], blobs: [Data] = []
        var o = 12
        for _ in 0..<u32(8) {
            guard o + 8 <= d.count else { return nil }
            let frame = u32(o), size = u32(o + 4)
            guard o + 8 + size <= d.count else { return nil }
            frames.append(frame)
            blobs.append(d.subdata(in: (o + 8)..<(o + 8 + size)))
            o += 8 + size
        }
        return MovieAnchors(frames: frames, blobs: blobs)
    }
}

let anchors: MovieAnchors? = moviePath.flatMap(MovieAnchors.load(forMovie:))
var nextAnchor = 0

// Call before emulating each frame (paced loop and fast-forward alike); loads
// the anchor state whose frame matches the current movie frame.
func applyAnchorIfDue() {
    guard let anchors, nextAnchor < anchors.frames.count else { return }
    let frame = Int(fceux_movie_frame())
    while nextAnchor < anchors.frames.count, anchors.frames[nextAnchor] < frame {
        nextAnchor += 1
    }
    guard nextAnchor < anchors.frames.count, anchors.frames[nextAnchor] == frame else { return }
    let ok = anchors.blobs[nextAnchor].withUnsafeBytes { raw in
        fceux_state_load(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
    }
    if ok == 0 { log("anchor at frame \(frame) failed to load") }
    nextAnchor += 1
}

let baseDir = NSTemporaryDirectory().appending("fceux-helper-\(getpid())")
try? FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)

guard fceux_init(baseDir) != 0 else { log("fceux_init failed"); exit(1) }
guard fceux_load_game(romPath) != 0 else { log("failed to load ROM: \(romPath)"); exit(1) }
if let moviePath {
    guard fceux_load_movie(moviePath) != 0 else { log("failed to load movie: \(moviePath)"); exit(1) }
}
let filterConfigured: Int32
if filter.0 == 3 {
    filterConfigured = fceux_set_ntsc_filter(filter.1, 0)
} else {
    filterConfigured = fceux_set_video_filter(filter.0, filter.1)
}
guard filterConfigured != 0 else {
    log("failed to set video filter \(filterName)"); exit(1)
}
let frameWidth = Int(fceux_frame_width())
let frameHeight = Int(fceux_frame_height())

let shm: UnsafeMutablePointer<nes_shm_t>
switch primaryTarget {
case .posix(let name):
    guard let created = nes_shm_create_posix(name, UInt32(frameWidth), UInt32(frameHeight)) else {
        log("failed to create posix shm \(name)"); exit(1)
    }
    shm = created
case .file(let path):
    guard let created = nes_shm_create(path, UInt32(frameWidth), UInt32(frameHeight)) else {
        log("failed to create shm \(path)"); exit(1)
    }
    shm = created
}

var saverShm: UnsafeMutablePointer<nes_shm_t>?
var activeSaverMirrorPath: String?
var publishedFrameCount: UInt32 = 0

func mirrorFrameToSaver(srcIndex: UInt32, frameCount: UInt32,
                        moviePlaying: UInt32, movieFrame: UInt32) {
    guard let saverShm else { return }
    let saverBack = 1 - (nes_shm_load(&saverShm.pointee.front) & 1)
    nes_shm_copy_pixels(
        nes_shm_pixels(saverShm, saverBack), saverShm.pointee.pitch,
        nes_shm_pixels(shm, srcIndex & 1), shm.pointee.pitch,
        shm.pointee.width, shm.pointee.height)
    nes_shm_store(&saverShm.pointee.front, saverBack)
    nes_shm_store(&saverShm.pointee.frame_count, frameCount)
    nes_shm_store(&saverShm.pointee.movie_playing, moviePlaying)
    nes_shm_store(&saverShm.pointee.movie_frame, movieFrame)
}

func syncSaverMirror(desiredPath: String?) {
    guard desiredPath != activeSaverMirrorPath else { return }
    if let existing = saverShm {
        nes_shm_close(existing, activeSaverMirrorPath, 1)
        saverShm = nil
    }
    activeSaverMirrorPath = desiredPath
    guard let desiredPath else { return }
    guard let created = nes_shm_create(desiredPath, UInt32(frameWidth), UInt32(frameHeight)) else {
        log("failed to create saver mirror \(desiredPath)")
        return
    }
    saverShm = created
    if publishedFrameCount > 0 {
        mirrorFrameToSaver(
            srcIndex: nes_shm_load(&shm.pointee.front),
            frameCount: publishedFrameCount,
            moviePlaying: nes_shm_load(&shm.pointee.movie_playing),
            movieFrame: nes_shm_load(&shm.pointee.movie_frame))
    }
}

syncSaverMirror(desiredPath: initialSaverShmPath)
log("started: shm=\(primaryTarget.name) rom=\(romPath) movie=\(moviePath ?? "none")\(loopMovie ? " loop" : "") filter=\(filterName) \(frameWidth)x\(frameHeight)\(initialLowPowerMode ? " low-power" : "")")
if let anchors { log("loaded \(anchors.frames.count) movie anchors") }

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let signalQueue = DispatchQueue(label: "signals")
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
termSource.setEventHandler { log("SIGTERM"); control.setQuit() }
intSource.setEventHandler { log("SIGINT"); control.setQuit() }
termSource.resume()
intSource.resume()

Thread.detachNewThread {
    while let line = readLine(strippingNewline: true) {
        let command = line.trimmingCharacters(in: .whitespaces)
        switch command {
        case "quit": log("stdin quit"); control.setQuit(); return
        case "pause": log("paused"); control.setPaused(true)
        case "resume": log("resumed"); control.setPaused(false)
        case "low-power": log("low-power mode"); control.setLowPowerMode(true)
        case "normal-power": log("normal-power mode"); control.setLowPowerMode(false)
        case "takeover": log("takeover requested"); control.setTakenOver(true)
        case "release": log("release requested"); control.setTakenOver(false)
        case "saver-stop": control.setSaverMirrorPath(nil)
        default:
            // "input <hex>": pad-0 button byte, applied by the emulation
            // loop each tick while taken over. FCEUX calls stay on the
            // emulation thread; this thread only updates shared state.
            if command.hasPrefix("input "),
               let buttons = UInt8(command.dropFirst(6), radix: 16) {
                control.setPadButtons(buttons)
            } else if command.hasPrefix("saver-mirror ") {
                let path = String(command.dropFirst("saver-mirror ".count))
                if !path.isEmpty { control.setSaverMirrorPath(path) }
            }
        }
    }
    log("stdin EOF")
    control.setQuit()
}

var activeQoSPhase: HelperQoSPhase?

func applyQoS(_ phase: HelperQoSPhase) {
    guard phase != activeQoSPhase else { return }
    activeQoSPhase = phase
    _ = pthread_set_qos_class_self_np(phase.qosClass, 0)
}

// Fast-forward to the requested movie frame: unpaced, render skipped, nothing
// published (the reader tolerates a black tile while frame_count is 0). Stops
// early if the movie is shorter than the request. Only the initial playback
// fast-forwards; a --loop restart goes back to frame 0.
if moviePath != nil, startFrame > 0 {
    applyQoS(.fastForward)
    let ffStart = DispatchTime.now()
    var jumpedAnchorFrame: Int?
    if let anchors,
       let anchorIndex = anchors.frames.lastIndex(where: { $0 > 0 && $0 <= startFrame }) {
        let beforeFrame = Int(fceux_movie_frame())
        let blob = anchors.blobs[anchorIndex]
        let ok: Int32 = blob.isEmpty ? 0 : blob.withUnsafeBytes { raw in
            fceux_state_load(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        let loadedFrame = Int(fceux_movie_frame())
        if ok != 0, loadedFrame > beforeFrame, loadedFrame <= startFrame,
           fceux_movie_is_playing() != 0 {
            nextAnchor = anchorIndex + 1
            jumpedAnchorFrame = loadedFrame
        } else {
            log("anchor jump to frame \(anchors.frames[anchorIndex]) failed; falling back to frame 0")
            if let moviePath {
                _ = fceux_load_movie(moviePath)
            }
            nextAnchor = 0
        }
    }
    var skipped = 0
    while fceux_movie_frame() < startFrame, fceux_movie_is_playing() != 0, !control.read().quit {
        applyAnchorIfDue()
        _ = fceux_run_frame(2) // exact emulation, no conversion or publication
        skipped += 1
    }
    let seconds = Double(DispatchTime.now().uptimeNanoseconds &- ffStart.uptimeNanoseconds)
        / 1_000_000_000.0
    let anchorNote = jumpedAnchorFrame.map { " (from anchor at frame \($0))" } ?? ""
    log(String(format: "fast-forwarded %d frames%@ to movie frame %d in %.2fs%@",
               skipped, anchorNote, fceux_movie_frame(), seconds,
               fceux_movie_is_playing() == 0 ? " (movie ended early)" : ""))
}

applyQoS(.playback)

var pacer = FramePacer()
var lastPpidCheck = DispatchTime.now().uptimeNanoseconds
var movieEnded = false
var liveInputActive = false
var takeoverAudio: TakeoverAudio?

// Takeover: stop movie playback in place. The core preserves console
// state and reads the live joypad from the next frame. All FCEUX calls
// happen here, on the emulation thread; stdin only flips the flag.
func syncTakeoverState(_ state: ControlState.Snapshot) {
    guard state.takenOver != liveInputActive else { return }
    liveInputActive = state.takenOver
    if liveInputActive {
        applyQoS(.liveInput)
        fceux_stop_movie()
        // The wallpaper is silent; live play gets sound. Rate 0 -> 44100
        // at runtime is the same path the Qt frontend uses.
        fceux_set_sound_rate(Int32(TakeoverAudio.sampleRate))
        takeoverAudio = TakeoverAudio()
        if takeoverAudio == nil {
            fceux_set_sound_rate(0)
            log("audio output unavailable; playing silently")
        }
        log("takeover: movie stopped, live input active")
    } else {
        fceux_set_joypad(0, 0)
        fceux_set_sound_rate(0)
        takeoverAudio?.stop()
        takeoverAudio = nil
        applyQoS(.playback)
        log("released" + (moviePath != nil && loopMovie ? ", movie will restart" : ""))
    }
}

// Skipped while taken over (stopping the movie is what takeover does);
// after a release this is also the path that hands the tile back by
// restarting the looped movie from frame 0.
func handleMovieEndIfNeeded() {
    guard let moviePath, !movieEnded, !liveInputActive,
          fceux_movie_is_playing() == 0 else { return }
    if loopMovie {
        if fceux_load_movie(moviePath) != 0, fceux_movie_is_playing() != 0 {
            log("movie finished, restarting")
            nextAnchor = 0
        } else {
            log("movie finished, restart failed; continuing without input")
            movieEnded = true
        }
    } else {
        log("movie finished, continuing without input")
        movieEnded = true
    }
}

func runFrame(publish: Bool, pad: UInt8) -> Bool {
    if liveInputActive {
        fceux_set_joypad(0, pad)
    } else {
        // Anchors key off the global frame counter, which keeps counting
        // after the movie stops — never apply them while taken over.
        applyAnchorIfDue()
    }

    if publish {
        let back = 1 - (nes_shm_load(&shm.pointee.front) & 1)
        guard fceux_run_frame_into(
            nes_shm_pixels(shm, back), Int32(shm.pointee.pitch)) != 0 else {
            log("failed to render into shared frame buffer; exiting")
            return false
        }
        let moviePlaying = UInt32(fceux_movie_is_playing())
        let movieFrame = UInt32(max(0, fceux_movie_frame()))
        nes_shm_store(&shm.pointee.front, back)
        publishedFrameCount &+= 1
        nes_shm_store(&shm.pointee.frame_count, publishedFrameCount)
        nes_shm_store(&shm.pointee.movie_playing, moviePlaying)
        nes_shm_store(&shm.pointee.movie_frame, movieFrame)
        mirrorFrameToSaver(
            srcIndex: back,
            frameCount: publishedFrameCount,
            moviePlaying: moviePlaying,
            movieFrame: movieFrame)
    } else {
        _ = fceux_run_frame(2) // exact core frame, no color conversion
    }

    // Drain this frame's sound into the audio queue's ring; the core's
    // buffer is overwritten by the next emulated frame.
    if let takeoverAudio {
        var samples: UnsafePointer<Int32>?
        let sampleCount = fceux_sound_samples(&samples)
        if sampleCount > 0, let samples {
            takeoverAudio.append(samples, count: Int(sampleCount))
        }
    }

    handleMovieEndIfNeeded()
    return true
}

emulation: while true {
    let permission = control.waitUntilRunnable(activeMirrorPath: activeSaverMirrorPath)
    if permission.quit { break emulation }
    if permission.resumed {
        // Do not burst-run frames to catch up with time spent paused.
        pacer.reset()
    }

    let preSleepState = control.read()
    if preSleepState.quit { break emulation }
    syncSaverMirror(desiredPath: preSleepState.saverMirrorPath)
    if preSleepState.paused { continue }
    syncTakeoverState(preSleepState)

    let mode = HelperPacingMode(
        lowPower: preSleepState.lowPower,
        liveInputActive: liveInputActive)
    let deadline = pacer.nextDeadline(
        now: DispatchTime.now().uptimeNanoseconds, mode: mode)
    guard control.sleepUntil(deadline, whileVersionIs: preSleepState.version) else {
        continue
    }
    pacer.markWakeCompleted()

    let now = DispatchTime.now().uptimeNanoseconds
    if now &- lastPpidCheck > 1_000_000_000 {
        lastPpidCheck = now
        if getppid() == 1 { log("orphaned (parent died)"); break emulation }
    }

    let state = control.read()
    if state.quit { break emulation }
    syncSaverMirror(desiredPath: state.saverMirrorPath)
    if state.paused { continue }
    syncTakeoverState(state)

    // Low Power Mode preserves every emulated frame (and therefore TAS and
    // game timing) but converts and publishes only alternate frames. A
    // taken-over tile always publishes at full rate for input latency.
    let activeMode = HelperPacingMode(
        lowPower: state.lowPower,
        liveInputActive: liveInputActive)
    let frames = activeMode.framesPerWake
    for index in 0..<frames {
        let publish = index == frames - 1
        if !runFrame(publish: publish, pad: state.pad) {
            break emulation
        }
    }
}

takeoverAudio?.stop()
if let saverShm {
    nes_shm_close(saverShm, activeSaverMirrorPath, 1)
}
switch primaryTarget {
case .posix(let name):
    nes_shm_close_posix(shm, name, 1)
case .file(let path):
    nes_shm_close(shm, path, 1)
}
log("exiting")
