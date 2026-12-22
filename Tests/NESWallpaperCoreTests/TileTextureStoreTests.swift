// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import Metal
import XCTest
@testable import NESWallpaperCore

final class TileTextureStoreTests: XCTestCase {
    private final class FakeTileFrameSource: TileFrameSource {
        var frameCount: UInt32
        var isMapped: Bool
        var readCount = 0
        var frontTextureCallCount = 0
        var zeroCopyTextures: [MTLTexture]
        private let width: Int
        private let height: Int
        private var pixels: [UInt32]

        init(width: Int = 16, height: Int = 16,
             frameCount: UInt32 = 1, isMapped: Bool = true,
             zeroCopyTextures: [MTLTexture] = []) {
            self.width = width
            self.height = height
            self.frameCount = frameCount
            self.isMapped = isMapped
            self.zeroCopyTextures = zeroCopyTextures
            self.pixels = Array(repeating: 0xFF112233, count: width * height)
        }

        func withFrontBuffer<R>(_ body: (UnsafeRawPointer, Int) -> R)
            -> (frameCount: UInt32, result: R)?
        {
            guard isMapped else { return nil }
            readCount += 1
            let bytesPerRow = width * MemoryLayout<UInt32>.size
            return pixels.withUnsafeBytes { raw in
                (frameCount, body(raw.baseAddress!, bytesPerRow))
            }
        }

        func frontTexture(for device: MTLDevice)
            -> (frameCount: UInt32, texture: MTLTexture)?
        {
            guard isMapped, !zeroCopyTextures.isEmpty else { return nil }
            frontTextureCallCount += 1
            let texture = zeroCopyTextures[Int(frameCount) % zeroCopyTextures.count]
            return (frameCount, texture)
        }
    }

    private func makeTexture(device: MTLDevice, width: Int = 16, height: Int = 16) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    private func makeView(context: MetalContext,
                          size: CGSize = CGSize(width: 64, height: 64)) -> WallpaperMetalView {
        let view = WallpaperMetalView(
            frame: NSRect(origin: .zero, size: size),
            device: context.device,
            lowPowerMode: true)
        view.layout()
        return view
    }

    func testSharedStoreDeduplicatesUploadsWhileSecondaryDisplayStillPresents() throws {
        let context = try MetalContext()
        let store = try TileTextureStore(
            context: context, count: 4, tileWidth: 16, tileHeight: 16)
        let primaryView = makeView(context: context)
        let secondaryView = makeView(context: context)
        let primary = try TileGridRenderer(
            textures: store, view: primaryView, columns: 2, rows: 2)
        let secondary = try TileGridRenderer(
            textures: store, view: secondaryView, columns: 2, rows: 2)
        let tiles = (0..<4).map { _ in FakeTileFrameSource(frameCount: 1) }

        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1, 1, 1])

        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1, 1, 1])

        XCTAssertFalse(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertFalse(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1, 1, 1])

        tiles[2].frameCount = 2

        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1, 2, 1])
        XCTAssertFalse(primary.draw(tiles: tiles, range: 0..<tiles.count))

        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1, 2, 1])
        XCTAssertFalse(secondary.draw(tiles: tiles, range: 0..<tiles.count))
    }

    func testTileInvalidationForcesSingleReuploadAndRedrawOnEveryDisplay() throws {
        let context = try MetalContext()
        let store = try TileTextureStore(
            context: context, count: 2, tileWidth: 16, tileHeight: 16)
        let primary = try TileGridRenderer(
            textures: store, view: makeView(context: context), columns: 2, rows: 1)
        let secondary = try TileGridRenderer(
            textures: store, view: makeView(context: context), columns: 2, rows: 1)
        var tiles = [
            FakeTileFrameSource(frameCount: 5),
            FakeTileFrameSource(frameCount: 7),
        ]

        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1])

        let replacement = FakeTileFrameSource(frameCount: 5)
        tiles[0] = replacement
        store.invalidateTile(0)
        primary.invalidateTile(0)
        secondary.invalidateTile(0)

        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(replacement.readCount, 1)
        XCTAssertEqual(tiles[1].readCount, 1)

        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(replacement.readCount, 1)
        XCTAssertEqual(tiles[1].readCount, 1)

        XCTAssertFalse(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertFalse(secondary.draw(tiles: tiles, range: 0..<tiles.count))
    }

    func testStoreInvalidationAloneMarksAllSharingRenderersStaleEvenForUnmappedReplacement() throws {
        let context = try MetalContext()
        let store = try TileTextureStore(
            context: context, count: 2, tileWidth: 16, tileHeight: 16)
        let primary = try TileGridRenderer(
            textures: store, view: makeView(context: context), columns: 2, rows: 1)
        let secondary = try TileGridRenderer(
            textures: store, view: makeView(context: context), columns: 2, rows: 1)
        var tiles = [
            FakeTileFrameSource(frameCount: 3),
            FakeTileFrameSource(frameCount: 4),
        ]

        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))

        tiles[0] = FakeTileFrameSource(frameCount: 0, isMapped: false)
        store.invalidateTile(0)

        XCTAssertNil(store.uploadedTexture(at: 0))
        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertFalse(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertFalse(secondary.draw(tiles: tiles, range: 0..<tiles.count))
    }

    func testFullscreenTakeoverSkipsHiddenUploadsWithoutStarvingGridDisplay() throws {
        let context = try MetalContext()
        let store = try TileTextureStore(
            context: context, count: 4, tileWidth: 16, tileHeight: 16)
        let fullscreenDisplay = try TileGridRenderer(
            textures: store, view: makeView(context: context), columns: 2, rows: 2)
        let gridDisplay = try TileGridRenderer(
            textures: store, view: makeView(context: context), columns: 2, rows: 2)
        let tiles = (0..<4).map { _ in FakeTileFrameSource(frameCount: 1) }

        XCTAssertTrue(fullscreenDisplay.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertTrue(gridDisplay.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1, 1, 1])

        fullscreenDisplay.fullscreenTile = 2
        for tile in tiles { tile.frameCount = 2 }

        XCTAssertTrue(fullscreenDisplay.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1, 2, 1])

        tiles[0].frameCount = 3
        XCTAssertFalse(fullscreenDisplay.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [1, 1, 2, 1])

        XCTAssertTrue(gridDisplay.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [2, 2, 2, 2])

        XCTAssertFalse(fullscreenDisplay.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [2, 2, 2, 2])

        fullscreenDisplay.fullscreenTile = nil
        tiles[1].frameCount = 3
        XCTAssertTrue(fullscreenDisplay.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.readCount), [2, 3, 2, 2])
    }

    func testStarvedDrawablePreservesStaleStateWithoutDuplicateUpload() throws {
        let context = try MetalContext()
        let store = try TileTextureStore(
            context: context, count: 1, tileWidth: 16, tileHeight: 16)
        let view = makeView(context: context, size: .zero)
        let renderer = try TileGridRenderer(
            textures: store, view: view, columns: 1, rows: 1)
        let tiles = [FakeTileFrameSource(frameCount: 1)]

        XCTAssertFalse(renderer.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles[0].readCount, 1)

        view.frame = NSRect(x: 0, y: 0, width: 64, height: 64)
        view.layout()

        XCTAssertTrue(renderer.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles[0].readCount, 1)
        XCTAssertFalse(renderer.draw(tiles: tiles, range: 0..<tiles.count))
    }

    func testZeroCopyFrontTextureDeduplicatesAcrossDisplaysWithoutUploadBuffer() throws {
        let context = try MetalContext()
        let store = try TileTextureStore(
            context: context, count: 2, tileWidth: 16, tileHeight: 16)
        let primary = try TileGridRenderer(
            textures: store, view: makeView(context: context), columns: 2, rows: 1)
        let secondary = try TileGridRenderer(
            textures: store, view: makeView(context: context), columns: 2, rows: 1)

        let tile0Textures = try [
            makeTexture(device: context.device),
            makeTexture(device: context.device),
        ]
        let tile1Textures = try [
            makeTexture(device: context.device),
            makeTexture(device: context.device),
        ]
        var tiles = [
            FakeTileFrameSource(frameCount: 1, zeroCopyTextures: tile0Textures),
            FakeTileFrameSource(frameCount: 1, zeroCopyTextures: tile1Textures),
        ]

        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.frontTextureCallCount), [1, 1])
        XCTAssertEqual(tiles.map(\.readCount), [0, 0])
        XCTAssertFalse(store.hasAllocatedUploadTexture(at: 0))
        XCTAssertFalse(store.hasAllocatedUploadTexture(at: 1))

        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.frontTextureCallCount), [1, 1])
        XCTAssertEqual(tiles.map(\.readCount), [0, 0])
        XCTAssertFalse(store.hasAllocatedUploadTexture(at: 0))
        XCTAssertFalse(store.hasAllocatedUploadTexture(at: 1))

        XCTAssertFalse(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertFalse(secondary.draw(tiles: tiles, range: 0..<tiles.count))

        tiles[1].frameCount = 2
        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.frontTextureCallCount), [1, 2])
        XCTAssertEqual(tiles.map(\.readCount), [0, 0])
        XCTAssertTrue(store.uploadedTexture(at: 1) === tile1Textures[0])

        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(tiles.map(\.frontTextureCallCount), [1, 2])
        XCTAssertEqual(tiles.map(\.readCount), [0, 0])

        let replacementTexture = try makeTexture(device: context.device)
        let replacement = FakeTileFrameSource(
            frameCount: 2, zeroCopyTextures: [replacementTexture])
        tiles[1] = replacement
        store.invalidateTile(1)
        primary.invalidateTile(1)
        secondary.invalidateTile(1)

        XCTAssertNil(store.uploadedTexture(at: 1))
        XCTAssertTrue(primary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(replacement.frontTextureCallCount, 1)
        XCTAssertEqual(replacement.readCount, 0)
        XCTAssertTrue(store.uploadedTexture(at: 1) === replacementTexture)

        XCTAssertTrue(secondary.draw(tiles: tiles, range: 0..<tiles.count))
        XCTAssertEqual(replacement.frontTextureCallCount, 1)
        XCTAssertEqual(replacement.readCount, 0)
        XCTAssertFalse(store.hasAllocatedUploadTexture(at: 1))
    }

    func testRendererRejectsMismatchedStoreDimensions() throws {
        let context = try MetalContext()
        let store = try TileTextureStore(
            context: context, count: 4, tileWidth: 16, tileHeight: 16)
        let view = makeView(context: context)

        XCTAssertThrowsError(try TileGridRenderer(
            textures: store, view: view, columns: 3, rows: 2))
        XCTAssertThrowsError(try TileTextureStore(
            context: context, count: 0, tileWidth: 16, tileHeight: 16))
    }
}
