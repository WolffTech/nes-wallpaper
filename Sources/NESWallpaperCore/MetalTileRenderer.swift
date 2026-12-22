// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import AppKit
import Metal
import QuartzCore

// Metal compositing for the wallpaper grid: one CAMetalLayer per desktop
// window, sampling zero-copy shared-memory textures when available (falling
// back to per-tile texture uploads), drawn as aspect-fit quads in a single
// render pass per frame.

/// The shader is embedded as a string and compiled at startup: SwiftPM
/// resource bundles would complicate Scripts/make-app.sh (which ships bare
/// binaries), and the source is ~30 lines.
private let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut tileVertex(uint vid [[vertex_id]],
                       constant float4 &rect [[buffer(0)]]) { // NDC x,y,w,h
    float2 unit = float2(vid & 1, vid >> 1); // strip: (0,0)(1,0)(0,1)(1,1)
    VOut o;
    o.pos = float4(rect.x + unit.x * rect.z, rect.y + unit.y * rect.w, 0, 1);
    o.uv  = float2(unit.x, 1.0 - unit.y);    // flip: shm rows are top-down
    return o;
}

fragment float4 tileFragment(VOut in [[stage_in]],
                             texture2d<float> tex [[texture(0)]],
                             sampler s [[sampler(0)]],
                             constant float &brightness [[buffer(0)]]) {
    // Force opaque: the NTSC filter writes 0 into the X byte.
    return float4(tex.sample(s, in.uv).rgb * brightness, 1.0);
}
"""

/// Device, queue, pipeline, and sampler shared by every window's renderer.
public final class MetalContext {
    public let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let sampler: MTLSamplerState

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw WallpaperError("no Metal device available")
        }
        guard let queue = device.makeCommandQueue() else {
            throw WallpaperError("failed to create Metal command queue")
        }
        self.device = device
        self.queue = queue

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: shaderSource, options: nil)
        } catch {
            throw WallpaperError("failed to compile shaders: \(error)")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "tileVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "tileFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw WallpaperError("failed to create render pipeline: \(error)")
        }

        let samplerDescriptor = MTLSamplerDescriptor()
        // Nearest when a cell is larger than the frame (crisp NES pixels),
        // linear when smaller (filtered frames often exceed the cell).
        samplerDescriptor.magFilter = .nearest
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else {
            throw WallpaperError("failed to create sampler state")
        }
        self.sampler = sampler
    }
}

/// Layer-hosting view whose backing layer is a CAMetalLayer sized in device
/// pixels — setting contentsScale/drawableSize here is what makes tiles
/// Retina-sharp (the old CALayer path never set contentsScale).
public final class WallpaperMetalView: NSView {
    private let device: MTLDevice
    public var lowPowerMode: Bool {
        didSet {
            guard lowPowerMode != oldValue else { return }
            updateDrawableSize()
        }
    }

    public init(frame: NSRect, device: MTLDevice, lowPowerMode: Bool = false) {
        self.device = device
        self.lowPowerMode = lowPowerMode
        super.init(frame: frame)
        wantsLayer = true
    }

    public required init?(coder: NSCoder) { fatalError("not used") }

    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    public override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = NSColor.black.cgColor
        return layer
    }

    public override func layout() {
        super.layout()
        updateDrawableSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        // Logical-resolution rendering is a substantial bandwidth and GPU
        // saving on Retina laptops, while still leaving far more pixels than
        // the source NES tiles contain.
        let scale = lowPowerMode ? 1.0 : (window?.backingScaleFactor ?? 2.0)
        metalLayer.contentsScale = scale
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if size.width > 0, size.height > 0, metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
        }
    }
}

public final class TileTextureStore {
    public let context: MetalContext
    public let count: Int
    public let tileWidth: Int
    public let tileHeight: Int

    private struct Slot {
        var uploadTexture: MTLTexture?
        var activeTexture: MTLTexture?
        var uploadedFrameCount: UInt32?
        var revision: UInt64 = 0
    }

    private var slots: [Slot]

    public init(context: MetalContext, count: Int,
                tileWidth: Int, tileHeight: Int) throws {
        guard count > 0, tileWidth > 0, tileHeight > 0 else {
            throw WallpaperError("invalid tile texture store dimensions")
        }
        self.context = context
        self.count = count
        self.tileWidth = tileWidth
        self.tileHeight = tileHeight
        self.slots = Array(repeating: Slot(), count: count)
    }

    private func ensureUploadTexture(at index: Int) -> MTLTexture? {
        if let existing = slots[index].uploadTexture { return existing }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: tileWidth, height: tileHeight,
            mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = context.device.makeTexture(descriptor: descriptor) else {
            return nil
        }
        slots[index].uploadTexture = texture
        return texture
    }

    @discardableResult
    public func uploadIfNeeded(tile: any TileFrameSource, at index: Int) -> Bool {
        guard slots.indices.contains(index) else { return false }
        if let last = slots[index].uploadedFrameCount, tile.frameCount == last,
           slots[index].activeTexture != nil {
            return false
        }
        if let zeroCopy = tile.frontTexture(for: context.device) {
            let changed = slots[index].uploadedFrameCount != zeroCopy.frameCount
                || slots[index].activeTexture !== zeroCopy.texture
            slots[index].activeTexture = zeroCopy.texture
            slots[index].uploadedFrameCount = zeroCopy.frameCount
            if changed {
                slots[index].revision &+= 1
            }
            return changed
        }
        // replaceRegion copies synchronously from the mapped shm pointer,
        // no intermediate buffer.
        let uploaded = tile.withFrontBuffer { pixels, bytesPerRow -> MTLTexture? in
            guard let texture = ensureUploadTexture(at: index) else { return nil }
            texture.replace(
                region: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0, withBytes: pixels, bytesPerRow: bytesPerRow)
            return texture
        }
        guard let uploaded, let texture = uploaded.result else { return false }
        let changed = slots[index].uploadedFrameCount != uploaded.frameCount
            || slots[index].activeTexture !== texture
        slots[index].activeTexture = texture
        slots[index].uploadedFrameCount = uploaded.frameCount
        if changed {
            slots[index].revision &+= 1
        }
        return changed
    }

    public func invalidateTile(_ index: Int) {
        guard slots.indices.contains(index),
              slots[index].uploadedFrameCount != nil || slots[index].activeTexture != nil else {
            return
        }
        slots[index].uploadedFrameCount = nil
        slots[index].activeTexture = nil
        slots[index].revision &+= 1
    }

    func revision(at index: Int) -> UInt64 {
        slots[index].revision
    }

    func uploadedTexture(at index: Int) -> MTLTexture? {
        guard slots[index].uploadedFrameCount != nil else { return nil }
        return slots[index].activeTexture
    }

    func hasAllocatedUploadTexture(at index: Int) -> Bool {
        slots.indices.contains(index) && slots[index].uploadTexture != nil
    }
}

/// Renders one window's columns x rows grid. Textures are keyed by tile
/// slot index (rotation replaces the TileProcess in a slot, never the
/// texture: the filter — and therefore the frame size — is fixed per run).
public final class TileGridRenderer {
    private let context: MetalContext
    private let textures: TileTextureStore
    private let metalLayer: CAMetalLayer
    private let columns: Int
    private let rows: Int
    private var presentedRevisions: [UInt64]
    private var lastDrawnSize = CGSize.zero
    private var needsPresent = false

    /// Visual emphasis for tile selection and live play.
    public enum Emphasis: Equatable {
        /// Normal wallpaper: every tile at full brightness.
        case none
        /// Dim every tile except this one (by controller tile index);
        /// nil dims the whole grid, e.g. selection mode with no hover.
        case spotlight(Int?)
    }

    public var emphasis: Emphasis = .none {
        didSet { needsPresent = needsPresent || emphasis != oldValue }
    }

    /// When set, this window draws only that tile (controller index),
    /// aspect-fit to the whole drawable at full brightness; nil restores
    /// the grid. Emphasis is ignored while set.
    public var fullscreenTile: Int? {
        didSet { needsPresent = needsPresent || fullscreenTile != oldValue }
    }

    /// Which tile each grid cell shows. Textures stay keyed by tile, so a
    /// new layout only changes where tiles are drawn. A layout whose count
    /// does not match the grid is ignored in favor of the identity order.
    public var layout: TileLayout {
        didSet { needsPresent = needsPresent || layout != oldValue }
    }

    public init(textures: TileTextureStore, view: WallpaperMetalView,
                columns: Int, rows: Int) throws {
        guard columns > 0, rows > 0, textures.count == columns * rows else {
            throw WallpaperError("tile texture store count (\(textures.count)) does not match grid (\(columns)x\(rows))")
        }
        guard let device = view.metalLayer.device,
              device === textures.context.device else {
            throw WallpaperError("metal view device does not match tile texture store device")
        }
        self.context = textures.context
        self.textures = textures
        self.metalLayer = view.metalLayer
        self.columns = columns
        self.rows = rows
        self.layout = .identity(count: columns * rows)
        self.presentedRevisions = Array(repeating: 0, count: columns * rows)
    }

    public convenience init(context: MetalContext, view: WallpaperMetalView,
                            columns: Int, rows: Int,
                            tileWidth: Int, tileHeight: Int) throws {
        let store = try TileTextureStore(
            context: context, count: columns * rows,
            tileWidth: tileWidth, tileHeight: tileHeight)
        try self.init(textures: store, view: view, columns: columns, rows: rows)
    }

    /// Rotation swapped the helper in this slot: the new process restarts
    /// frame_count, which could coincidentally match the old value, so force
    /// the next draw to re-upload.
    public func invalidateTile(_ localIndex: Int) {
        guard presentedRevisions.indices.contains(localIndex) else { return }
        textures.invalidateTile(localIndex)
        presentedRevisions[localIndex] = 0
    }

    /// Aspect-fit a texture centered in `cell`, both in drawable pixels.
    public static func aspectFitRect(textureWidth: Int, textureHeight: Int,
                                     in cell: CGRect) -> CGRect {
        let scale = min(cell.width / CGFloat(textureWidth),
                        cell.height / CGFloat(textureHeight))
        let width = CGFloat(textureWidth) * scale
        let height = CGFloat(textureHeight) * scale
        return CGRect(x: cell.minX + (cell.width - width) / 2,
                      y: cell.minY + (cell.height - height) / 2,
                      width: width, height: height)
    }

    /// Upload changed tiles and draw the grid. `tiles` is the controller's
    /// full tile array; `range` selects this window's slice.
    @discardableResult
    public func draw(tiles: [any TileFrameSource], range: Range<Int>) -> Bool {
        let activeFullscreen: (local: Int, index: Int)?
        if let fullscreen = fullscreenTile, range.contains(fullscreen),
           fullscreen < tiles.count {
            let local = fullscreen - range.lowerBound
            activeFullscreen = local < textures.count ? (local, fullscreen) : nil
        } else {
            activeFullscreen = nil
        }

        var hasStaleTiles = false
        if let fullscreen = activeFullscreen {
            textures.uploadIfNeeded(tile: tiles[fullscreen.index], at: fullscreen.local)
            hasStaleTiles = presentedRevisions[fullscreen.local]
                != textures.revision(at: fullscreen.local)
        } else {
            for (local, index) in range.enumerated() {
                guard local < textures.count, index < tiles.count else { break }
                textures.uploadIfNeeded(tile: tiles[index], at: local)
                if presentedRevisions[local] != textures.revision(at: local) {
                    hasStaleTiles = true
                }
            }
        }

        // A display link may fire more often than the helpers publish. Keep
        // the last CAMetalLayer contents instead of acquiring and presenting
        // an identical full-screen drawable. A resize still forces a draw.
        let drawableSize = metalLayer.drawableSize
        guard needsPresent || hasStaleTiles || drawableSize != lastDrawnSize else {
            return false
        }
        // Keep needsPresent set until a command buffer is committed, so a
        // temporarily starved CAMetalLayer cannot permanently drop an update.
        guard let drawable = metalLayer.nextDrawable() else { return false }
        guard let commandBuffer = context.queue.makeCommandBuffer() else { return false }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return false
        }
        encoder.setRenderPipelineState(context.pipeline)
        encoder.setFragmentSamplerState(context.sampler, index: 0)

        let drawableWidth = CGFloat(drawable.texture.width)
        let drawableHeight = CGFloat(drawable.texture.height)

        // Aspect-fit letterbox in the cell (matches the old .resizeAspect),
        // computed in drawable pixels with row 0 = top, converted to NDC.
        func drawQuad(texture: MTLTexture, in cell: CGRect, brightness: Float) {
            let fit = Self.aspectFitRect(textureWidth: texture.width,
                                         textureHeight: texture.height, in: cell)
            var rect = SIMD4<Float>(
                Float(2 * fit.minX / drawableWidth - 1),
                Float(1 - 2 * fit.maxY / drawableHeight),
                Float(2 * fit.width / drawableWidth),
                Float(2 * fit.height / drawableHeight))
            encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            var brightness = brightness
            encoder.setFragmentBytes(&brightness, length: MemoryLayout<Float>.size, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        if let fullscreen = activeFullscreen {
            // Takeover fullscreen: only the played tile, filling the window;
            // the cleared pass provides the letterbox bars. An unpublished
            // tile stays black, as it would in the grid.
            if let texture = textures.uploadedTexture(at: fullscreen.local) {
                drawQuad(texture: texture,
                         in: CGRect(x: 0, y: 0,
                                    width: drawableWidth, height: drawableHeight),
                         brightness: 1)
            }
        } else {
            let cellWidth = drawableWidth / CGFloat(columns)
            let cellHeight = drawableHeight / CGFloat(rows)
            let tileCount = textures.count
            let layout = self.layout.count == tileCount
                ? self.layout : .identity(count: tileCount)
            for cell in 0..<tileCount {
                let local = layout.tile(atCell: cell)
                let index = range.lowerBound + local
                guard local < range.count, index < tiles.count,
                      let texture = textures.uploadedTexture(at: local) else { continue }
                let col = cell % columns
                let row = cell / columns
                let cell = CGRect(x: CGFloat(col) * cellWidth,
                                  y: CGFloat(row) * cellHeight,
                                  width: cellWidth, height: cellHeight)
                let brightness: Float
                switch emphasis {
                case .none: brightness = 1
                case .spotlight(let tile): brightness = tile == index ? 1 : 0.35
                }
                drawQuad(texture: texture, in: cell, brightness: brightness)
            }
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()

        if let fullscreen = activeFullscreen {
            presentedRevisions[fullscreen.local] = textures.revision(at: fullscreen.local)
        } else {
            for (local, index) in range.enumerated() {
                guard local < textures.count, index < tiles.count else { break }
                presentedRevisions[local] = textures.revision(at: local)
            }
        }
        lastDrawnSize = drawableSize
        needsPresent = false
        return true
    }
}
