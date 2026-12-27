// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import CFCEUX
import CShm
import Foundation
import XCTest
@testable import NESWallpaperCore

/// End-to-end takeover over the real control surfaces: spawns the built
/// nes-helper, drives it through TileProcess's stdin commands, and observes
/// the shared frame file — the same channels the wallpaper app uses.
final class HelperTakeoverTests: XCTestCase {
    private var testDataDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TestData")
    }

    /// swift test builds executables into the same products directory the
    /// test bundle lives in.
    private var helperURL: URL {
        Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("nes-helper")
    }

    private func waitUntil(
        timeout: TimeInterval, _ condition: () -> Bool
    ) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(50_000)
        }
        return condition()
    }

    func testTakeoverInputAndReleaseOverStdin() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let shmName = NSTemporaryDirectory() + "nes.takeover.\(getpid()).frame"
        defer { unlink(shmName) }

        let tile = try TileProcess(
            helper: helperURL, shmName: shmName,
            rom: testDataDirectory.appendingPathComponent("nestest.nes").path,
            movie: testDataDirectory.appendingPathComponent("nestest.fm2").path,
            loop: true)
        defer { tile.terminate() }

        XCTAssertTrue(tile.openSharedMemory(timeout: 10), "helper never published")
        XCTAssertTrue(waitUntil(timeout: 5) { tile.frameCount > 0 && tile.moviePlaying },
                      "movie playback never started")

        func snapshot() throws -> Data {
            let size = try XCTUnwrap(tile.frameSize)
            let taken = tile.withFrontBuffer { pixels, bytesPerRow in
                Data(bytes: pixels, count: bytesPerRow * size.height)
            }
            return try XCTUnwrap(taken).result
        }

        // Takeover stops playback but the tile keeps emulating and publishing.
        tile.beginTakeover()
        XCTAssertTrue(waitUntil(timeout: 3) { !tile.moviePlaying },
                      "takeover did not stop movie playback")
        let countAtTakeover = tile.frameCount
        XCTAssertTrue(waitUntil(timeout: 3) { tile.frameCount > countAtTakeover &+ 5 },
                      "tile stopped publishing after takeover")

        // Live input reaches the game: nestest sits on its static menu until
        // Start is held, which launches its test run and changes the screen.
        let menu = try snapshot()
        tile.sendInput(.start)
        XCTAssertTrue(waitUntil(timeout: 5) { (try? snapshot()) != menu },
                      "held Start never changed the screen")
        tile.sendInput([])

        // Release hands the tile back: the looped movie restarts from frame 0.
        tile.endTakeover()
        XCTAssertTrue(waitUntil(timeout: 3) { tile.moviePlaying },
                      "release did not restart movie playback")
    }

    func testLowPowerBatchingPauseResumeAndModeSwitches() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let shmName = NSTemporaryDirectory() + "nes.lowpower.\(getpid()).frame"
        defer { unlink(shmName) }

        let tile = try TileProcess(
            helper: helperURL, shmName: shmName,
            rom: testDataDirectory.appendingPathComponent("nestest.nes").path,
            movie: testDataDirectory.appendingPathComponent("nestest.fm2").path,
            loop: true,
            lowPowerMode: true)
        defer { tile.terminate() }

        XCTAssertTrue(tile.openSharedMemory(timeout: 10), "helper never published")
        XCTAssertTrue(waitUntil(timeout: 5) { tile.frameCount >= 5 && tile.moviePlaying },
                      "low-power playback never advanced")

        tile.pause()
        usleep(100_000)
        let pausedCount = tile.frameCount
        usleep(200_000)
        XCTAssertEqual(tile.frameCount, pausedCount, "paused helper kept publishing")

        tile.resume()
        XCTAssertTrue(waitUntil(timeout: 3) { tile.frameCount > pausedCount &+ 3 },
                      "helper did not resume publishing")

        tile.setLowPowerMode(false)
        let afterNormalToggle = tile.frameCount
        XCTAssertTrue(waitUntil(timeout: 3) { tile.frameCount > afterNormalToggle &+ 10 },
                      "helper stalled after switching to normal power")

        tile.setLowPowerMode(true)
        let afterLowPowerToggle = tile.frameCount
        XCTAssertTrue(waitUntil(timeout: 3) { tile.frameCount > afterLowPowerToggle &+ 5 },
                      "helper stalled after switching back to low power")

        tile.beginTakeover()
        XCTAssertTrue(waitUntil(timeout: 3) { !tile.moviePlaying },
                      "takeover did not stop movie playback in low power mode")
        let afterTakeover = tile.frameCount
        XCTAssertTrue(waitUntil(timeout: 3) { tile.frameCount > afterTakeover &+ 10 },
                      "taken-over helper did not publish at full rate")

        tile.endTakeover()
        XCTAssertTrue(waitUntil(timeout: 3) { tile.moviePlaying },
                      "release in low power mode did not restart movie")
    }

    func testPublishRateMatchesPowerMode() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
            "Playback runs below real time on GitHub Actions; run this test locally")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let shmName = NSTemporaryDirectory() + "nes.rate.\(getpid()).frame"
        defer { unlink(shmName) }

        let tile = try TileProcess(
            helper: helperURL, shmName: shmName,
            rom: testDataDirectory.appendingPathComponent("nestest.nes").path,
            movie: testDataDirectory.appendingPathComponent("nestest.fm2").path,
            loop: true)
        defer { tile.terminate() }

        XCTAssertTrue(tile.openSharedMemory(timeout: 10), "helper never published")
        XCTAssertTrue(waitUntil(timeout: 5) { tile.frameCount >= 5 },
                      "playback never advanced")

        func publishedFramesPerSecond() -> Double {
            let startCount = tile.frameCount
            let start = DispatchTime.now().uptimeNanoseconds
            usleep(2_000_000)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            return Double(tile.frameCount &- startCount) * 1_000_000_000 / Double(elapsed)
        }

        XCTAssertEqual(publishedFramesPerSecond(), 60, accuracy: 8)

        tile.setLowPowerMode(true)
        usleep(200_000)
        XCTAssertEqual(publishedFramesPerSecond(), 30, accuracy: 4)
    }

    func testFastForwardJumpsToNearestAnchor() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nes-anchor-jump.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let romURL = testDataDirectory.appendingPathComponent("nestest.nes")
        let movieURL = workDir.appendingPathComponent("nestest.fm2")
        try FileManager.default.copyItem(
            at: testDataDirectory.appendingPathComponent("nestest.fm2"),
            to: movieURL)

        let states = try recordSavestates(
            rom: romURL, movie: movieURL, atFrames: [60, 150], supportDir: workDir)
        try writeAnchorsFile(
            at: URL(fileURLWithPath: movieURL.path + ".anchors"),
            entries: [(60, states[0]), (150, states[1])])

        let result = try runHelperFastForward(
            rom: romURL, movie: movieURL, startFrame: 170, workDir: workDir)

        XCTAssertTrue(result.moviePlaying)
        XCTAssertGreaterThanOrEqual(result.movieFrame, 170)
        XCTAssertTrue(
            result.stderr.contains("fast-forwarded 20 frames (from anchor at frame 150)"),
            "unexpected helper log: \(result.stderr)")
    }

    func testFastForwardFallsBackGracefullyOnCorruptAnchor() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nes-anchor-fallback.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let romURL = testDataDirectory.appendingPathComponent("nestest.nes")
        let movieURL = workDir.appendingPathComponent("nestest.fm2")
        try FileManager.default.copyItem(
            at: testDataDirectory.appendingPathComponent("nestest.fm2"),
            to: movieURL)

        try writeAnchorsFile(
            at: URL(fileURLWithPath: movieURL.path + ".anchors"),
            entries: [(100, Data("not-a-valid-savestate".utf8))])

        let result = try runHelperFastForward(
            rom: romURL, movie: movieURL, startFrame: 120, workDir: workDir)

        XCTAssertTrue(result.moviePlaying)
        XCTAssertGreaterThanOrEqual(result.movieFrame, 120)
        XCTAssertTrue(
            result.stderr.contains("falling back to frame 0"),
            "expected fallback log, got: \(result.stderr)")
        XCTAssertTrue(
            result.stderr.contains("fast-forwarded 120 frames to movie frame 120"),
            "expected full fast-forward after fallback, got: \(result.stderr)")
    }

    private func recordSavestates(
        rom: URL, movie: URL, atFrames targets: [Int], supportDir: URL
    ) throws -> [Data] {
        let fceuxDir = supportDir.appendingPathComponent("fceux", isDirectory: true)
        try FileManager.default.createDirectory(at: fceuxDir, withIntermediateDirectories: true)
        XCTAssertNotEqual(fceux_init(fceuxDir.path), 0)
        XCTAssertNotEqual(fceux_load_game(rom.path), 0)
        defer { fceux_close_game() }
        XCTAssertNotEqual(fceux_load_movie(movie.path), 0)

        var results: [Data] = []
        for target in targets {
            while Int(fceux_movie_frame()) < target {
                _ = fceux_run_frame(2)
            }
            XCTAssertEqual(Int(fceux_movie_frame()), target)
            let size = Int(fceux_state_save(nil, 0))
            XCTAssertGreaterThan(size, 0)
            var blob = Data(count: size)
            let written = blob.withUnsafeMutableBytes { raw in
                fceux_state_save(raw.bindMemory(to: UInt8.self).baseAddress, size)
            }
            XCTAssertEqual(Int(written), size)
            results.append(blob)
        }
        return results
    }

    private func writeAnchorsFile(at url: URL, entries: [(Int, Data)]) throws {
        var data = Data("NWAN".utf8)
        func appendU32(_ value: Int) {
            var le = UInt32(value).littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        appendU32(1)
        appendU32(entries.count)
        for (frame, blob) in entries {
            appendU32(frame)
            appendU32(blob.count)
            data.append(blob)
        }
        try data.write(to: url)
    }

    private func runHelperFastForward(
        rom: URL, movie: URL, startFrame: Int, workDir: URL
    ) throws -> (moviePlaying: Bool, movieFrame: UInt32, stderr: String) {
        let shmPath = workDir.appendingPathComponent("helper.frame").path
        defer { unlink(shmPath) }

        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        let process = Process()
        process.executableURL = helperURL
        process.arguments = [
            "--shm", shmPath,
            "--rom", rom.path,
            "--movie", movie.path,
            "--start-frame", String(startFrame),
            "--loop",
        ]
        process.standardInput = stdinPipe
        process.standardError = stderrPipe
        try process.run()

        var shm: UnsafeMutablePointer<nes_shm_t>?
        let opened = waitUntil(timeout: 10) {
            if let mapped = nes_shm_open(shmPath) {
                shm = mapped
                return true
            }
            return !process.isRunning
        }
        XCTAssertTrue(opened)
        let mapped = try XCTUnwrap(shm)
        defer { nes_shm_close(mapped, shmPath, 0) }

        let published = waitUntil(timeout: 10) {
            nes_shm_load(&mapped.pointee.frame_count) > 0 || !process.isRunning
        }
        XCTAssertTrue(published)

        let moviePlaying = nes_shm_load(&mapped.pointee.movie_playing) != 0
        let movieFrame = nes_shm_load(&mapped.pointee.movie_frame)

        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()

        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrText = String(decoding: stderrData, as: UTF8.self)
        return (moviePlaying, movieFrame, stderrText)
    }
}
