// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import Foundation
import Metal
import XCTest
import CFCEUX
@testable import NESWallpaperCore

final class MetalVideoFilterTests: XCTestCase {
    private var testDataDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TestData")
    }

    private var helperURL: URL {
        Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("nes-helper")
    }

    private func runGPUFilter(
        context: MetalContext,
        filter: VideoFilter.GPUFilter,
        bgrx: Data,
        width: Int,
        height: Int
    ) throws -> Data {
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        srcDesc.usage = .shaderRead
        let dstWidth = width * filter.scale
        let dstHeight = height * filter.scale
        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: dstWidth, height: dstHeight, mipmapped: false)
        dstDesc.usage = [.shaderRead, .shaderWrite]
        dstDesc.storageMode = .shared

        let srcTexture = try XCTUnwrap(context.device.makeTexture(descriptor: srcDesc))
        let dstTexture = try XCTUnwrap(context.device.makeTexture(descriptor: dstDesc))
        bgrx.withUnsafeBytes { bytes in
            srcTexture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0, withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
        }

        let cmdBuffer = try XCTUnwrap(context.queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(cmdBuffer.makeComputeCommandEncoder())
        context.encodeFilter(filter, source: srcTexture, destination: dstTexture, encoder: encoder)
        encoder.endEncoding()
        cmdBuffer.commit()
        cmdBuffer.waitUntilCompleted()
        XCTAssertNil(cmdBuffer.error)

        var output = Data(count: dstWidth * dstHeight * 4)
        output.withUnsafeMutableBytes { bytes in
            dstTexture.getBytes(
                bytes.baseAddress!, bytesPerRow: dstWidth * 4,
                from: MTLRegionMake2D(0, 0, dstWidth, dstHeight), mipmapLevel: 0)
        }
        return output
    }

    func testGPUFiltersMatchFCEUXCPUFilters() throws {
        let context = try MetalContext()
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("metal-filter-tests.\(getpid())", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }

        XCTAssertNotEqual(fceux_init(support.path), 0)
        let rom = testDataDirectory.appendingPathComponent("nestest.nes")
        let movie = testDataDirectory.appendingPathComponent("nestest.fm2")
        XCTAssertNotEqual(fceux_load_game(rom.path), 0)
        defer { fceux_close_game() }
        XCTAssertNotEqual(fceux_load_movie(movie.path), 0)

        for _ in 0..<198 { _ = fceux_run_frame(2) }
        let stateSize = Int(fceux_state_save(nil, 0))
        var state = Data(count: stateSize)
        _ = state.withUnsafeMutableBytes { bytes in
            fceux_state_save(bytes.bindMemory(to: UInt8.self).baseAddress, stateSize)
        }

        func loadSnapshot() {
            let ok = state.withUnsafeBytes { bytes in
                fceux_state_load(bytes.bindMemory(to: UInt8.self).baseAddress, state.count)
            }
            XCTAssertEqual(ok, 1)
        }

        loadSnapshot()
        XCTAssertNotEqual(fceux_set_video_filter(0, 0), 0)
        let rawPtr = try XCTUnwrap(fceux_run_frame(0))
        let raw256 = Data(bytes: rawPtr, count: 256 * 240 * 4)

        let cases: [(VideoFilter.GPUFilter, Int32, Int)] = [
            (.scale2x, 2, 0),
            (.scale3x, 5, 0),
            (.hq2x, 1, 12),
            (.hq3x, 4, 12),
        ]

        for (gpuFilter, specfilt, maxChannelDiff) in cases {
            loadSnapshot()
            XCTAssertNotEqual(fceux_set_video_filter(specfilt, 0), 0)
            let w = Int(fceux_frame_width())
            let h = Int(fceux_frame_height())
            let cpuPtr = try XCTUnwrap(fceux_run_frame(0))
            let cpuOut = Data(bytes: cpuPtr, count: w * h * 4)
            let gpuOut = try runGPUFilter(
                context: context, filter: gpuFilter, bgrx: raw256, width: 256, height: 240)
            XCTAssertEqual(gpuOut.count, cpuOut.count)

            var maxObservedDiff = 0
            var opaqueErrors = 0
            for y in 0..<h {
                for x in 0..<w {
                    let o = (y * w + x) * 4
                    if gpuOut[o + 3] != 0xFF { opaqueErrors += 1 }
                    if gpuFilter == .scale3x && (x < 3 || x >= w - 3) { continue }
                    let db = abs(Int(gpuOut[o]) - Int(cpuOut[o]))
                    let dg = abs(Int(gpuOut[o + 1]) - Int(cpuOut[o + 1]))
                    let dr = abs(Int(gpuOut[o + 2]) - Int(cpuOut[o + 2]))
                    maxObservedDiff = max(maxObservedDiff, db, dg, dr)
                }
            }
            XCTAssertEqual(opaqueErrors, 0, "\(gpuFilter) alpha must be 0xFF")
            XCTAssertLessThanOrEqual(
                maxObservedDiff, maxChannelDiff,
                "\(gpuFilter) max channel diff \(maxObservedDiff) exceeded \(maxChannelDiff)")
        }
    }

    func testHelperPublishesCompactFramesForGPUAndNTSCFilters() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let rom = testDataDirectory.appendingPathComponent("nestest.nes").path
        for (filter, expected) in [(VideoFilter.hq3x, (256, 240)), (.ntscComposite, (602, 240))] {
            let shmName = NSTemporaryDirectory() + "nes.compact.\(filter.rawValue).\(getpid()).frame"
            defer { unlink(shmName) }
            let tile = try TileProcess(
                helper: helperURL, shmName: shmName, rom: rom, movie: nil, filter: filter)
            defer { tile.terminate() }

            XCTAssertTrue(tile.openSharedMemory(timeout: 10))
            let size = try XCTUnwrap(tile.frameSize)
            XCTAssertEqual(size.width, expected.0, "\(filter)")
            XCTAssertEqual(size.height, expected.1, "\(filter)")
        }
    }

    func testSharedStoreFiltersOnceAcrossDisplaysWithZeroCopyInput() throws {
        final class ZeroCopySource: TileFrameSource {
            var frameCount: UInt32
            let textures: [MTLTexture]

            init(frameCount: UInt32, textures: [MTLTexture]) {
                self.frameCount = frameCount
                self.textures = textures
            }

            func withFrontBuffer<R>(_ body: (UnsafeRawPointer, Int) -> R)
                -> (frameCount: UInt32, result: R)?
            {
                nil
            }

            func frontTexture(for device: MTLDevice)
                -> (frameCount: UInt32, texture: MTLTexture)?
            {
                (frameCount, textures[Int(frameCount) % textures.count])
            }
        }

        let context = try MetalContext()
        let store = try TileTextureStore(
            context: context, count: 2, tileWidth: 256, tileHeight: 240, filter: .hq3x)
        XCTAssertEqual(store.displayWidth, 768)
        XCTAssertEqual(store.displayHeight, 720)

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 256, height: 240, mipmapped: false)
        srcDesc.usage = .shaderRead
        let tile0 = ZeroCopySource(
            frameCount: 1,
            textures: [
                try XCTUnwrap(context.device.makeTexture(descriptor: srcDesc)),
                try XCTUnwrap(context.device.makeTexture(descriptor: srcDesc)),
            ])
        let tile1 = ZeroCopySource(
            frameCount: 1,
            textures: [
                try XCTUnwrap(context.device.makeTexture(descriptor: srcDesc)),
                try XCTUnwrap(context.device.makeTexture(descriptor: srcDesc)),
            ])
        let tiles: [any TileFrameSource] = [tile0, tile1]

        let starvedView = WallpaperMetalView(
            frame: .zero, device: context.device, lowPowerMode: true)
        starvedView.layout()
        let primaryView = WallpaperMetalView(
            frame: NSRect(x: 0, y: 0, width: 64, height: 64),
            device: context.device, lowPowerMode: true)
        primaryView.layout()
        let secondaryView = WallpaperMetalView(
            frame: NSRect(x: 0, y: 0, width: 64, height: 64),
            device: context.device, lowPowerMode: true)
        secondaryView.layout()

        let starved = try TileGridRenderer(
            textures: store, view: starvedView, columns: 2, rows: 1)
        let primary = try TileGridRenderer(
            textures: store, view: primaryView, columns: 2, rows: 1)
        let secondary = try TileGridRenderer(
            textures: store, view: secondaryView, columns: 2, rows: 1)

        XCTAssertFalse(starved.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(store.filterDispatchCount, 0)

        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(store.filterDispatchCount, 2)
        XCTAssertFalse(store.hasAllocatedUploadTexture(at: 0))
        XCTAssertFalse(store.hasAllocatedUploadTexture(at: 1))
        XCTAssertTrue(store.hasAllocatedFilteredTexture(at: 0))
        XCTAssertTrue(store.hasAllocatedFilteredTexture(at: 1))
        XCTAssertEqual(store.renderTexture(at: 0)?.width, 768)
        XCTAssertEqual(store.renderTexture(at: 0)?.height, 720)

        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(store.filterDispatchCount, 2)

        tile1.frameCount = 2
        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(store.filterDispatchCount, 3)
        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(store.filterDispatchCount, 3)
    }
}
