// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import CShm
import Foundation
import Metal
import XCTest
@testable import NESWallpaperCore

final class PosixTransportTests: XCTestCase {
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

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(50_000)
        }
        return condition()
    }

    func testPosixTransportZeroCopyMetalAndOnDemandSaverMirror() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let posixName = SharedFrames.posixTileName(pid: getpid(), counter: 901)
        let mirrorPath = NSTemporaryDirectory() + "nes.mirror.\(getpid()).0.frame"
        defer {
            nes_shm_unlink_posix(posixName)
            unlink(mirrorPath)
        }

        let tile = try TileProcess(
            helper: helperURL,
            transport: .posix(name: posixName),
            rom: testDataDirectory.appendingPathComponent("nestest.nes").path,
            movie: testDataDirectory.appendingPathComponent("nestest.fm2").path,
            loop: true,
            filter: .ntscComposite)
        defer { tile.terminate() }

        XCTAssertTrue(tile.openSharedMemory(timeout: 10))
        XCTAssertNil(nes_shm_open_posix(posixName))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mirrorPath))
        XCTAssertTrue(waitUntil(timeout: 5) { tile.frameCount > 0 })

        let size = try XCTUnwrap(tile.frameSize)
        XCTAssertEqual(size.width, 602)
        XCTAssertEqual(size.height, 480)

        tile.enableSaverMirror(path: mirrorPath)
        XCTAssertTrue(waitUntil(timeout: 5) {
            FileManager.default.fileExists(atPath: mirrorPath)
        })

        let mapped = try XCTUnwrap(MappedTile(path: mirrorPath))
        XCTAssertEqual(mapped.frameSize.width, 602)
        XCTAssertEqual(mapped.frameSize.height, 480)
        XCTAssertTrue(waitUntil(timeout: 5) { mapped.frameCount > 0 })

        tile.pause()
        usleep(150_000)
        let frozenCount = tile.frameCount
        XCTAssertTrue(waitUntil(timeout: 2) { mapped.frameCount == frozenCount })
        XCTAssertEqual(tile.frameCount, frozenCount)

        if let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory {
            let zeroCopy = try XCTUnwrap(tile.frontTexture(for: device))
            XCTAssertTrue(tile.isZeroCopyActive)
            XCTAssertEqual(zeroCopy.frameCount, frozenCount)
            XCTAssertEqual(zeroCopy.texture.width, 602)
            XCTAssertEqual(zeroCopy.texture.height, 480)
            XCTAssertEqual(zeroCopy.texture.pixelFormat, .bgra8Unorm)

            let sampleResult = try sampleTopLeftPixel(device: device, texture: zeroCopy.texture)
            let cpuPixel = try XCTUnwrap(tile.withFrontBuffer { pixels, _ -> [UInt8] in
                let bytes = pixels.assumingMemoryBound(to: UInt8.self)
                return [bytes[0], bytes[1], bytes[2], 0xFF]
            }).result
            XCTAssertEqual(sampleResult, cpuPixel)
        }

        let posixRows = try XCTUnwrap(tile.withFrontBuffer { pixels, bytesPerRow -> Data in
            extractTightRows(pixels: pixels, bytesPerRow: bytesPerRow, width: 602, height: 480)
        }).result
        let saverRows = try XCTUnwrap(mapped.withFrontBuffer { pixels, bytesPerRow -> Data in
            XCTAssertEqual(bytesPerRow, 602 * 4)
            return Data(bytes: pixels, count: bytesPerRow * 480)
        }).result
        XCTAssertEqual(saverRows, posixRows)

        tile.disableSaverMirror()
        XCTAssertTrue(waitUntil(timeout: 5) {
            !FileManager.default.fileExists(atPath: mirrorPath)
        })

        tile.resume()
        let countAfterDisable = tile.frameCount
        XCTAssertTrue(waitUntil(timeout: 5) { tile.frameCount > countAfterDisable &+ 3 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: mirrorPath))
    }

    func testPausedHelperCreatesAndRemovesSaverMirrorImmediately() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let posixName = SharedFrames.posixTileName(pid: getpid(), counter: 902)
        let mirrorPath = NSTemporaryDirectory() + "nes.mirror.paused.\(getpid()).frame"
        defer {
            nes_shm_unlink_posix(posixName)
            unlink(mirrorPath)
        }

        let tile = try TileProcess(
            helper: helperURL,
            transport: .posix(name: posixName),
            rom: testDataDirectory.appendingPathComponent("nestest.nes").path,
            movie: testDataDirectory.appendingPathComponent("nestest.fm2").path,
            loop: true)
        defer { tile.terminate() }

        XCTAssertTrue(tile.openSharedMemory(timeout: 10))
        XCTAssertTrue(waitUntil(timeout: 5) { tile.frameCount > 0 })

        tile.pause()
        usleep(150_000)
        let pausedFrame = tile.frameCount

        tile.enableSaverMirror(path: mirrorPath)
        XCTAssertTrue(waitUntil(timeout: 3) {
            guard let mapped = MappedTile(path: mirrorPath) else { return false }
            return mapped.frameCount == pausedFrame && pausedFrame > 0
        })

        tile.disableSaverMirror()
        XCTAssertTrue(waitUntil(timeout: 3) {
            !FileManager.default.fileExists(atPath: mirrorPath)
        })
    }

    func testInitialSaverMirrorFlagPublishesImmediatelyAndUnlinksOnTerminate() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: helperURL.path),
            "nes-helper not built next to the test bundle")

        let posixName = SharedFrames.posixTileName(pid: getpid(), counter: 903)
        let mirrorPath = NSTemporaryDirectory() + "nes.mirror.initial.\(getpid()).frame"
        defer {
            nes_shm_unlink_posix(posixName)
            unlink(mirrorPath)
        }

        let tile = try TileProcess(
            helper: helperURL,
            transport: .posix(name: posixName),
            saverMirrorPath: mirrorPath,
            rom: testDataDirectory.appendingPathComponent("nestest.nes").path,
            movie: testDataDirectory.appendingPathComponent("nestest.fm2").path,
            loop: true)

        XCTAssertTrue(tile.openSharedMemory(timeout: 10))
        XCTAssertTrue(waitUntil(timeout: 5) { tile.frameCount > 0 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: mirrorPath))

        let mapped = try XCTUnwrap(MappedTile(path: mirrorPath))
        XCTAssertTrue(waitUntil(timeout: 5) { mapped.frameCount > 0 })

        tile.terminate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: mirrorPath))
    }

    private func extractTightRows(
        pixels: UnsafeRawPointer, bytesPerRow: Int, width: Int, height: Int
    ) -> Data {
        let rowBytes = width * 4
        var out = Data(capacity: rowBytes * height)
        for y in 0..<height {
            out.append(
                pixels.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self),
                count: rowBytes)
        }
        return out
    }

    private func sampleTopLeftPixel(device: MTLDevice, texture: MTLTexture) throws -> [UInt8] {
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut { float4 pos [[position]]; };
        vertex VOut v(uint vid [[vertex_id]]) {
            float2 u = float2(vid & 1, vid >> 1);
            return { float4(u * 2.0 - 1.0, 0, 1) };
        }
        fragment float4 f(texture2d<float> t [[texture(0)]]) {
            constexpr sampler s(mag_filter::nearest, min_filter::nearest);
            return float4(t.sample(s, float2(0.0, 0.0)).rgb, 1.0);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        let pipelineDesc = MTLRenderPipelineDescriptor()
        pipelineDesc.vertexFunction = library.makeFunction(name: "v")
        pipelineDesc.fragmentFunction = library.makeFunction(name: "f")
        pipelineDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: pipelineDesc)
        let queue = try XCTUnwrap(device.makeCommandQueue())

        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        outDesc.usage = .renderTarget
        outDesc.storageMode = .shared
        let outTex = try XCTUnwrap(device.makeTexture(descriptor: outDesc))

        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = outTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let encoder = try XCTUnwrap(commandBuffer.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        var pixel = [UInt8](repeating: 0, count: 4)
        outTex.getBytes(
            &pixel, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return pixel
    }
}
