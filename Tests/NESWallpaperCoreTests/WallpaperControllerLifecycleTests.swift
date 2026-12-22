// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import CShm
import Foundation
import XCTest
@testable import NESWallpaperCore

final class WallpaperControllerLifecycleTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nes-lifecycle-tests.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var helperURL: URL {
        Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("nes-helper")
    }

    private var testDataDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TestData")
    }

    private func writeExecutableScript(named name: String, body: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    func testTerminateAllExitsResponsiveProcessesInParallel() throws {
        let script = try writeExecutableScript(
            named: "slow-exit.sh",
            body: "#!/bin/sh\ntrap 'sleep 0.08; exit 0' TERM\ntouch \"$2.ready\"\nsleep 5 &\nwait\n")

        var tiles: [TileProcess] = []
        var readyPaths: [String] = []
        for index in 0..<6 {
            let shm = tempDir.appendingPathComponent("tile.\(index).frame").path
            readyPaths.append(shm + ".ready")
            tiles.append(try TileProcess(helper: script, shmName: shm, rom: "unused", movie: nil))
        }
        XCTAssertTrue(waitUntil(timeout: 2) {
            readyPaths.allSatisfy { FileManager.default.fileExists(atPath: $0) }
        })

        let start = Date()
        TileProcess.terminateAll(tiles, timeout: 0.5)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertGreaterThanOrEqual(elapsed, 0.06)
        XCTAssertLessThan(elapsed, 0.35)
        XCTAssertTrue(tiles.allSatisfy { !$0.isRunning })
    }

    func testTerminateAllBoundsTotalWaitBudgetForStubbornProcesses() throws {
        let script = try writeExecutableScript(
            named: "ignore-term.sh",
            body: "#!/bin/sh\ntrap '' TERM\ntouch \"$2.ready\"\nexec sleep 1\n")

        var tiles: [TileProcess] = []
        var readyPaths: [String] = []
        for index in 0..<6 {
            let shm = tempDir.appendingPathComponent("stubborn.\(index).frame").path
            readyPaths.append(shm + ".ready")
            tiles.append(try TileProcess(helper: script, shmName: shm, rom: "unused", movie: nil))
        }
        XCTAssertTrue(waitUntil(timeout: 2) {
            readyPaths.allSatisfy { FileManager.default.fileExists(atPath: $0) }
        })

        let start = Date()
        TileProcess.terminateAll(tiles, timeout: 0.2)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertGreaterThanOrEqual(elapsed, 0.18)
        XCTAssertLessThan(elapsed, 0.45)

        let secondStart = Date()
        for tile in tiles { tile.terminate() }
        XCTAssertLessThan(Date().timeIntervalSince(secondStart), 0.05)
    }

    private func sendBeat(to port: UInt16) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        var payload: UInt8 = 1
        let sent = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(fd, &payload, 1, 0, sa,
                       socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(sent, 1)
    }

    func testStartupDoesNotBlockOnSharedMemoryAndPublishesManifestImmediately() throws {
        let script = try writeExecutableScript(
            named: "never-publishes.sh",
            body: "#!/bin/sh\nsleep 2\n")

        let manifestURL = tempDir.appendingPathComponent("manifest.json")
        let tilesDir = tempDir.appendingPathComponent("tiles", isDirectory: true)
        let listener = try XCTUnwrap(HeartbeatListener(maxAge: 2))
        let bridge = SaverBridge(
            configuration: SaverConfiguration(
                columns: 3, rows: 2, tileWidth: 256, tileHeight: 240,
                lowPowerMode: false, shuffleDisplays: false),
            heartbeat: listener, manifestURL: manifestURL, activityPollInterval: 1)
        defer { bridge.shutdown() }

        let initStart = Date()
        let controller = try WallpaperController(
            tileSource: { _, _ in TileSpec(rom: "/tmp/fake.nes", movie: nil) },
            rotationInterval: nil,
            columns: 3, rows: 2,
            filter: .none,
            lowPowerMode: false,
            desktopPresentationEnabled: false,
            saverBridge: bridge,
            helperURL: script,
            tilesDirectory: tilesDir)
        let initElapsed = Date().timeIntervalSince(initStart)

        XCTAssertLessThan(initElapsed, 0.5)

        let idleManifest = try XCTUnwrap(SharedFrames.readManifest(from: manifestURL))
        XCTAssertEqual(idleManifest.playbackState, .idle)
        XCTAssertTrue(idleManifest.tiles.isEmpty)
        let idleFiles = (try? FileManager.default.contentsOfDirectory(
            at: tilesDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(idleFiles.isEmpty)

        let active = expectation(description: "saver became active")
        bridge.onActivityChanged = { isActive in
            if isActive { active.fulfill() }
        }
        sendBeat(to: listener.port)
        wait(for: [active], timeout: 2)
        controller.saverActivityChanged()

        let activeManifest = try XCTUnwrap(SharedFrames.readManifest(from: manifestURL))
        XCTAssertEqual(activeManifest.playbackState, .active)
        XCTAssertEqual(activeManifest.tiles.count, 6)

        let shutdownStart = Date()
        controller.shutdown()
        let shutdownElapsed = Date().timeIntervalSince(shutdownStart)

        XCTAssertLessThan(shutdownElapsed, 0.5)
        let cleared = try XCTUnwrap(SharedFrames.readManifest(from: manifestURL))
        XCTAssertTrue(cleared.tiles.isEmpty)
    }

    func testStartupAttachesRealHelpersAsynchronouslyAndShutsDownCleanly() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let romPath = testDataDir.appendingPathComponent("nestest.nes").path
        let manifestURL = tempDir.appendingPathComponent("manifest.json")
        let tilesDir = tempDir.appendingPathComponent("tiles", isDirectory: true)
        let listener = try XCTUnwrap(HeartbeatListener(maxAge: 5))
        let bridge = SaverBridge(
            configuration: SaverConfiguration(
                columns: 2, rows: 1, tileWidth: 256, tileHeight: 240,
                lowPowerMode: false, shuffleDisplays: false),
            heartbeat: listener, manifestURL: manifestURL, activityPollInterval: 1)
        defer { bridge.shutdown() }

        let active = expectation(description: "saver became active")
        bridge.onActivityChanged = { isActive in
            if isActive { active.fulfill() }
        }
        sendBeat(to: listener.port)
        wait(for: [active], timeout: 2)

        let initStart = Date()
        let controller = try WallpaperController(
            tileSource: { _, _ in TileSpec(rom: romPath, movie: nil) },
            rotationInterval: nil,
            columns: 2, rows: 1,
            filter: .none,
            lowPowerMode: false,
            desktopPresentationEnabled: false,
            saverBridge: bridge,
            helperURL: helperURL,
            tilesDirectory: tilesDir)
        defer { controller.shutdown() }
        XCTAssertLessThan(Date().timeIntervalSince(initStart), 0.5)

        let manifest = try XCTUnwrap(SharedFrames.readManifest(from: manifestURL))
        XCTAssertEqual(manifest.tiles.count, 2)

        var mapped: [MappedTile] = []
        let attached = waitUntil(timeout: 10) {
            mapped = manifest.tiles.compactMap(MappedTile.init(path:))
            return mapped.count == 2 && mapped.allSatisfy { $0.frameCount > 0 }
        }
        XCTAssertTrue(attached)

        let shutdownStart = Date()
        controller.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(shutdownStart), 0.5)

        let cleared = try XCTUnwrap(SharedFrames.readManifest(from: manifestURL))
        XCTAssertTrue(cleared.tiles.isEmpty)
        let remainingFiles = (try? FileManager.default.contentsOfDirectory(
            at: tilesDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(remainingFiles.isEmpty)
    }

    func testOpenSharedMemoryRejectsMismatchedFrameSize() throws {
        let script = try writeExecutableScript(
            named: "stay-alive.sh",
            body: "#!/bin/sh\nsleep 2\n")
        let shmPath = tempDir.appendingPathComponent("mismatch.frame").path
        guard let writer = nes_shm_create(shmPath, 512, 480) else {
            return XCTFail("failed to create shm segment")
        }
        defer { nes_shm_close(writer, shmPath, 1) }

        let tile = try TileProcess(helper: script, shmName: shmPath, rom: "unused", movie: nil)
        defer { tile.terminate() }

        let outcome = tile.openSharedMemory(timeout: 1.0, expectedSize: (256, 240))
        XCTAssertEqual(outcome, .sizeMismatch(width: 512, height: 480))
        XCTAssertNil(tile.frameSize)
        XCTAssertNil(tile.withFrontBuffer { _, _ in 1 })
    }
}
