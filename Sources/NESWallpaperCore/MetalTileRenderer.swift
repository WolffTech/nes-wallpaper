// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import AppKit
import Metal
import QuartzCore

// Metal compositing for the wallpaper grid: one CAMetalLayer per desktop
// window, sampling zero-copy shared-memory textures when available (falling
// back to per-tile texture uploads), drawn as aspect-fit quads in a single
// render pass per frame.

private let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; float2 uv; };

vertex VOut tileVertex(uint vid [[vertex_id]],
                       constant float4 &rect [[buffer(0)]]) {
    float2 unit = float2(vid & 1, vid >> 1);
    VOut o;
    o.pos = float4(rect.x + unit.x * rect.z, rect.y + unit.y * rect.w, 0, 1);
    o.uv  = float2(unit.x, 1.0 - unit.y);
    return o;
}

fragment float4 tileFragment(VOut in [[stage_in]],
                             texture2d<float> tex [[texture(0)]],
                             sampler s [[sampler(0)]],
                             constant float &brightness [[buffer(0)]]) {
    return float4(tex.sample(s, in.uv).rgb * brightness, 1.0);
}

inline bool sameRGB(float4 a, float4 b) {
    return all(a.rgb == b.rgb);
}

inline int3 rgbToYuv(float3 c) {
    int3 rgb = int3(rint(c * 255.0));
    int y = (rgb.r + rgb.g + rgb.b) >> 2;
    int u = 128 + ((rgb.r - rgb.b) >> 2);
    int v = 128 + ((-rgb.r + 2 * rgb.g - rgb.b) >> 3);
    return int3(y, u, v);
}

inline bool yuvDiff(int3 a, int3 b) {
    int3 d = abs(a - b);
    return d.x > 48 || d.y > 7 || d.z > 6;
}

inline uint rotCCW(uint p) {
    return ((p >> 2) & 1u)
         | (((p >> 4) & 1u) << 1)
         | (((p >> 7) & 1u) << 2)
         | (((p >> 1) & 1u) << 3)
         | (((p >> 6) & 1u) << 4)
         | (((p >> 0) & 1u) << 5)
         | (((p >> 3) & 1u) << 6)
         | (((p >> 5) & 1u) << 7);
}

inline uint nibbleLookup(constant uchar *lut, uint p, uint dA, uint dB, uint dC) {
    uint idx = (p << 3) | dA | (dB << 1) | (dC << 2);
    return (uint(lut[idx >> 1]) >> ((idx & 1u) * 4u)) & 0xFu;
}

inline uint crumbLookup(constant uchar *lut, uint p, uint dA, uint dB) {
    uint idx = (p << 2) | dA | (dB << 1);
    return (uint(lut[idx >> 2]) >> ((idx & 3u) * 2u)) & 3u;
}

inline float3 blendHQ2x(uint rule, float3 c, float3 corner, float3 ccw, float3 cw) {
    switch (rule) {
        case 1u:  return (12.0 * c + 4.0 * corner) * 0.0625;
        case 2u:  return (12.0 * c + 4.0 * ccw) * 0.0625;
        case 3u:  return (12.0 * c + 4.0 * cw) * 0.0625;
        case 4u:  return (8.0 * c + 4.0 * ccw + 4.0 * cw) * 0.0625;
        case 5u:  return (8.0 * c + 4.0 * corner + 4.0 * cw) * 0.0625;
        case 6u:  return (8.0 * c + 4.0 * corner + 4.0 * ccw) * 0.0625;
        case 7u:  return (10.0 * c + 4.0 * cw + 2.0 * ccw) * 0.0625;
        case 8u:  return (10.0 * c + 4.0 * ccw + 2.0 * cw) * 0.0625;
        case 9u:  return (12.0 * c + 2.0 * ccw + 2.0 * cw) * 0.0625;
        case 10u: return (4.0 * c + 6.0 * ccw + 6.0 * cw) * 0.0625;
        case 11u: return (14.0 * c + ccw + cw) * 0.0625;
        default:  return c;
    }
}

inline float3 blendHQ3xCorner(uint rule, float3 c, float3 corner, float3 ccw, float3 cw) {
    switch (rule) {
        case 1u: return (12.0 * c + 4.0 * corner) * 0.0625;
        case 2u: return (12.0 * c + 4.0 * ccw) * 0.0625;
        case 3u: return (12.0 * c + 4.0 * cw) * 0.0625;
        case 4u: return (8.0 * c + 4.0 * ccw + 4.0 * cw) * 0.0625;
        case 5u: return (2.0 * c + 7.0 * ccw + 7.0 * cw) * 0.0625;
        case 6u: return (ccw + cw) * 0.5;
        default: return c;
    }
}

inline float3 blendHQ3xEdge(uint rule, float3 c, float3 edge) {
    switch (rule) {
        case 1u: return (12.0 * c + 4.0 * edge) * 0.0625;
        case 2u: return (14.0 * c + 2.0 * edge) * 0.0625;
        case 3u: return (4.0 * c + 12.0 * edge) * 0.0625;
        default: return c;
    }
}

kernel void scale2xKernel(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint w = src.get_width();
    uint h = src.get_height();
    if (gid.x >= w || gid.y >= h) return;

    uint xm = gid.x > 0 ? gid.x - 1 : 0;
    uint xp = gid.x + 1 < w ? gid.x + 1 : w - 1;
    uint ym = gid.y > 0 ? gid.y - 1 : 0;
    uint yp = gid.y + 1 < h ? gid.y + 1 : h - 1;

    float4 e = src.read(gid);
    float4 b = src.read(uint2(gid.x, ym));
    float4 hpx = src.read(uint2(gid.x, yp));
    float4 d = src.read(uint2(xm, gid.y));
    float4 f = src.read(uint2(xp, gid.y));

    float3 e0 = e.rgb, e1 = e.rgb, e2 = e.rgb, e3 = e.rgb;
    if (!sameRGB(b, hpx) && !sameRGB(d, f)) {
        if (sameRGB(d, b)) e0 = d.rgb;
        if (sameRGB(b, f)) e1 = f.rgb;
        if (sameRGB(d, hpx)) e2 = d.rgb;
        if (sameRGB(hpx, f)) e3 = f.rgb;
    }

    uint2 base = gid * 2;
    dst.write(float4(e0, 1.0), base + uint2(0, 0));
    dst.write(float4(e1, 1.0), base + uint2(1, 0));
    dst.write(float4(e2, 1.0), base + uint2(0, 1));
    dst.write(float4(e3, 1.0), base + uint2(1, 1));
}

kernel void scale3xKernel(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint w = src.get_width();
    uint h = src.get_height();
    if (gid.x >= w || gid.y >= h) return;

    uint xm = gid.x > 0 ? gid.x - 1 : 0;
    uint xp = gid.x + 1 < w ? gid.x + 1 : w - 1;
    uint ym = gid.y > 0 ? gid.y - 1 : 0;
    uint yp = gid.y + 1 < h ? gid.y + 1 : h - 1;

    float4 a = src.read(uint2(xm, ym));
    float4 b = src.read(uint2(gid.x, ym));
    float4 c = src.read(uint2(xp, ym));
    float4 d = src.read(uint2(xm, gid.y));
    float4 e = src.read(gid);
    float4 f = src.read(uint2(xp, gid.y));
    float4 g = src.read(uint2(xm, yp));
    float4 hpx = src.read(uint2(gid.x, yp));
    float4 i = src.read(uint2(xp, yp));

    float3 o00 = e.rgb, o10 = e.rgb, o20 = e.rgb;
    float3 o01 = e.rgb, o11 = e.rgb, o21 = e.rgb;
    float3 o02 = e.rgb, o12 = e.rgb, o22 = e.rgb;

    if (!sameRGB(b, hpx) && !sameRGB(d, f)) {
        bool db = sameRGB(d, b);
        bool bf = sameRGB(b, f);
        bool dh = sameRGB(d, hpx);
        bool hf = sameRGB(hpx, f);
        if (db) o00 = d.rgb;
        if ((db && !sameRGB(e, c)) || (bf && !sameRGB(e, a))) o10 = b.rgb;
        if (bf) o20 = f.rgb;
        if ((db && !sameRGB(e, g)) || (dh && !sameRGB(e, a))) o01 = d.rgb;
        if ((bf && !sameRGB(e, i)) || (hf && !sameRGB(e, c))) o21 = f.rgb;
        if (dh) o02 = d.rgb;
        if ((dh && !sameRGB(e, i)) || (hf && !sameRGB(e, g))) o12 = hpx.rgb;
        if (hf) o22 = f.rgb;
    }

    uint2 base = gid * 3;
    dst.write(float4(o00, 1.0), base + uint2(0, 0));
    dst.write(float4(o10, 1.0), base + uint2(1, 0));
    dst.write(float4(o20, 1.0), base + uint2(2, 0));
    dst.write(float4(o01, 1.0), base + uint2(0, 1));
    dst.write(float4(o11, 1.0), base + uint2(1, 1));
    dst.write(float4(o21, 1.0), base + uint2(2, 1));
    dst.write(float4(o02, 1.0), base + uint2(0, 2));
    dst.write(float4(o12, 1.0), base + uint2(1, 2));
    dst.write(float4(o22, 1.0), base + uint2(2, 2));
}

kernel void hq2xKernel(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant uchar *lut [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    uint w = src.get_width();
    uint h = src.get_height();
    if (gid.x >= w || gid.y >= h) return;

    uint xm = gid.x > 0 ? gid.x - 1 : 0;
    uint xp = gid.x + 1 < w ? gid.x + 1 : w - 1;
    uint ym = gid.y > 0 ? gid.y - 1 : 0;
    uint yp = gid.y + 1 < h ? gid.y + 1 : h - 1;

    float3 c1 = src.read(uint2(xm, ym)).rgb;
    float3 c2 = src.read(uint2(gid.x, ym)).rgb;
    float3 c3 = src.read(uint2(xp, ym)).rgb;
    float3 c4 = src.read(uint2(xm, gid.y)).rgb;
    float3 c5 = src.read(gid).rgb;
    float3 c6 = src.read(uint2(xp, gid.y)).rgb;
    float3 c7 = src.read(uint2(xm, yp)).rgb;
    float3 c8 = src.read(uint2(gid.x, yp)).rgb;
    float3 c9 = src.read(uint2(xp, yp)).rgb;

    int3 y1 = rgbToYuv(c1), y2 = rgbToYuv(c2), y3 = rgbToYuv(c3);
    int3 y4 = rgbToYuv(c4), y5 = rgbToYuv(c5), y6 = rgbToYuv(c6);
    int3 y7 = rgbToYuv(c7), y8 = rgbToYuv(c8), y9 = rgbToYuv(c9);

    uint p0 = 0u;
    if (yuvDiff(y5, y1)) p0 |= 1u;
    if (yuvDiff(y5, y2)) p0 |= 2u;
    if (yuvDiff(y5, y3)) p0 |= 4u;
    if (yuvDiff(y5, y4)) p0 |= 8u;
    if (yuvDiff(y5, y6)) p0 |= 16u;
    if (yuvDiff(y5, y7)) p0 |= 32u;
    if (yuvDiff(y5, y8)) p0 |= 64u;
    if (yuvDiff(y5, y9)) p0 |= 128u;

    uint d42 = yuvDiff(y4, y2) ? 1u : 0u;
    uint d26 = yuvDiff(y2, y6) ? 1u : 0u;
    uint d68 = yuvDiff(y6, y8) ? 1u : 0u;
    uint d84 = yuvDiff(y8, y4) ? 1u : 0u;

    uint p1 = rotCCW(p0);
    uint p2 = rotCCW(p1);
    uint p3 = rotCCW(p2);

    float3 o00 = blendHQ2x(nibbleLookup(lut, p0, d42, d26, d84), c5, c1, c4, c2);
    float3 o10 = blendHQ2x(nibbleLookup(lut, p1, d26, d68, d42), c5, c3, c2, c6);
    float3 o11 = blendHQ2x(nibbleLookup(lut, p2, d68, d84, d26), c5, c9, c6, c8);
    float3 o01 = blendHQ2x(nibbleLookup(lut, p3, d84, d42, d68), c5, c7, c8, c4);

    uint2 base = gid * 2;
    dst.write(float4(o00, 1.0), base + uint2(0, 0));
    dst.write(float4(o10, 1.0), base + uint2(1, 0));
    dst.write(float4(o01, 1.0), base + uint2(0, 1));
    dst.write(float4(o11, 1.0), base + uint2(1, 1));
}

kernel void hq3xKernel(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant uchar *cornerLut [[buffer(0)]],
                       constant uchar *edgeLut [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    uint w = src.get_width();
    uint h = src.get_height();
    if (gid.x >= w || gid.y >= h) return;

    uint xm = gid.x > 0 ? gid.x - 1 : 0;
    uint xp = gid.x + 1 < w ? gid.x + 1 : w - 1;
    uint ym = gid.y > 0 ? gid.y - 1 : 0;
    uint yp = gid.y + 1 < h ? gid.y + 1 : h - 1;

    float3 c1 = src.read(uint2(xm, ym)).rgb;
    float3 c2 = src.read(uint2(gid.x, ym)).rgb;
    float3 c3 = src.read(uint2(xp, ym)).rgb;
    float3 c4 = src.read(uint2(xm, gid.y)).rgb;
    float3 c5 = src.read(gid).rgb;
    float3 c6 = src.read(uint2(xp, gid.y)).rgb;
    float3 c7 = src.read(uint2(xm, yp)).rgb;
    float3 c8 = src.read(uint2(gid.x, yp)).rgb;
    float3 c9 = src.read(uint2(xp, yp)).rgb;

    int3 y1 = rgbToYuv(c1), y2 = rgbToYuv(c2), y3 = rgbToYuv(c3);
    int3 y4 = rgbToYuv(c4), y5 = rgbToYuv(c5), y6 = rgbToYuv(c6);
    int3 y7 = rgbToYuv(c7), y8 = rgbToYuv(c8), y9 = rgbToYuv(c9);

    uint p0 = 0u;
    if (yuvDiff(y5, y1)) p0 |= 1u;
    if (yuvDiff(y5, y2)) p0 |= 2u;
    if (yuvDiff(y5, y3)) p0 |= 4u;
    if (yuvDiff(y5, y4)) p0 |= 8u;
    if (yuvDiff(y5, y6)) p0 |= 16u;
    if (yuvDiff(y5, y7)) p0 |= 32u;
    if (yuvDiff(y5, y8)) p0 |= 64u;
    if (yuvDiff(y5, y9)) p0 |= 128u;

    uint d42 = yuvDiff(y4, y2) ? 1u : 0u;
    uint d26 = yuvDiff(y2, y6) ? 1u : 0u;
    uint d68 = yuvDiff(y6, y8) ? 1u : 0u;
    uint d84 = yuvDiff(y8, y4) ? 1u : 0u;

    uint p1 = rotCCW(p0);
    uint p2 = rotCCW(p1);
    uint p3 = rotCCW(p2);

    float3 o00 = blendHQ3xCorner(nibbleLookup(cornerLut, p0, d42, d26, d84), c5, c1, c4, c2);
    float3 o20 = blendHQ3xCorner(nibbleLookup(cornerLut, p1, d26, d68, d42), c5, c3, c2, c6);
    float3 o22 = blendHQ3xCorner(nibbleLookup(cornerLut, p2, d68, d84, d26), c5, c9, c6, c8);
    float3 o02 = blendHQ3xCorner(nibbleLookup(cornerLut, p3, d84, d42, d68), c5, c7, c8, c4);

    float3 o10 = blendHQ3xEdge(crumbLookup(edgeLut, p0, d42, d26), c5, c2);
    float3 o21 = blendHQ3xEdge(crumbLookup(edgeLut, p1, d26, d68), c5, c6);
    float3 o12 = blendHQ3xEdge(crumbLookup(edgeLut, p2, d68, d84), c5, c8);
    float3 o01 = blendHQ3xEdge(crumbLookup(edgeLut, p3, d84, d42), c5, c4);

    uint2 base = gid * 3;
    dst.write(float4(o00, 1.0), base + uint2(0, 0));
    dst.write(float4(o10, 1.0), base + uint2(1, 0));
    dst.write(float4(o20, 1.0), base + uint2(2, 0));
    dst.write(float4(o01, 1.0), base + uint2(0, 1));
    dst.write(float4(c5,  1.0), base + uint2(1, 1));
    dst.write(float4(o21, 1.0), base + uint2(2, 1));
    dst.write(float4(o02, 1.0), base + uint2(0, 2));
    dst.write(float4(o12, 1.0), base + uint2(1, 2));
    dst.write(float4(o22, 1.0), base + uint2(2, 2));
}
"""

/// Device, queue, pipeline, and sampler shared by every window's renderer.
public final class MetalContext {
    public let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let sampler: MTLSamplerState
    let scale2xPipeline: MTLComputePipelineState
    let scale3xPipeline: MTLComputePipelineState
    let hq2xPipeline: MTLComputePipelineState
    let hq3xPipeline: MTLComputePipelineState
    let hq2xCornerLUT: MTLBuffer
    let hq3xCornerLUT: MTLBuffer
    let hq3xEdgeLUT: MTLBuffer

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

        func makeComputePipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw WallpaperError("missing compute shader \(name)")
            }
            do {
                return try device.makeComputePipelineState(function: fn)
            } catch {
                throw WallpaperError("failed to create compute pipeline \(name): \(error)")
            }
        }
        scale2xPipeline = try makeComputePipeline("scale2xKernel")
        scale3xPipeline = try makeComputePipeline("scale3xKernel")
        hq2xPipeline = try makeComputePipeline("hq2xKernel")
        hq3xPipeline = try makeComputePipeline("hq3xKernel")

        func makeBuffer(_ bytes: [UInt8]) throws -> MTLBuffer {
            guard let buffer = device.makeBuffer(
                bytes: bytes, length: bytes.count, options: .storageModeShared) else {
                throw WallpaperError("failed to allocate filter lookup table")
            }
            return buffer
        }
        hq2xCornerLUT = try makeBuffer(HQFilterTables.hq2xCorner)
        hq3xCornerLUT = try makeBuffer(HQFilterTables.hq3xCorner)
        hq3xEdgeLUT = try makeBuffer(HQFilterTables.hq3xEdge)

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

    func encodeFilter(_ filter: VideoFilter.GPUFilter,
                      source: MTLTexture, destination: MTLTexture,
                      encoder: MTLComputeCommandEncoder) {
        switch filter {
        case .scale2x:
            encoder.setComputePipelineState(scale2xPipeline)
        case .scale3x:
            encoder.setComputePipelineState(scale3xPipeline)
        case .hq2x:
            encoder.setComputePipelineState(hq2xPipeline)
            encoder.setBuffer(hq2xCornerLUT, offset: 0, index: 0)
        case .hq3x:
            encoder.setComputePipelineState(hq3xPipeline)
            encoder.setBuffer(hq3xCornerLUT, offset: 0, index: 0)
            encoder.setBuffer(hq3xEdgeLUT, offset: 0, index: 1)
        }
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(
            width: (source.width + tg.width - 1) / tg.width,
            height: (source.height + tg.height - 1) / tg.height,
            depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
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
    public let filter: VideoFilter
    let gpuFilter: VideoFilter.GPUFilter?
    public let displayWidth: Int
    public let displayHeight: Int
    private(set) var filterDispatchCount = 0

    private struct Slot {
        var uploadTexture: MTLTexture?
        var activeTexture: MTLTexture?
        var filteredTexture: MTLTexture?
        var uploadedFrameCount: UInt32?
        var revision: UInt64 = 0
        var filteredRevision: UInt64 = 0
    }

    private var slots: [Slot]

    public init(context: MetalContext, count: Int,
                tileWidth: Int, tileHeight: Int,
                filter: VideoFilter = .none) throws {
        guard count > 0, tileWidth > 0, tileHeight > 0 else {
            throw WallpaperError("invalid tile texture store dimensions")
        }
        self.context = context
        self.count = count
        self.tileWidth = tileWidth
        self.tileHeight = tileHeight
        self.filter = filter
        let matchesPublishedSize = tileWidth == filter.publishedSize.width
            && tileHeight == filter.publishedSize.height
        self.gpuFilter = matchesPublishedSize ? filter.gpuFilter : nil
        if matchesPublishedSize {
            self.displayWidth = filter.outputSize.width
            self.displayHeight = filter.outputSize.height
        } else {
            self.displayWidth = tileWidth
            self.displayHeight = tileHeight
        }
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

    private func ensureFilteredTexture(at index: Int,
                                       scale: Int) -> MTLTexture? {
        if let existing = slots[index].filteredTexture { return existing }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: tileWidth * scale,
            height: tileHeight * scale,
            mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let texture = context.device.makeTexture(descriptor: descriptor) else {
            return nil
        }
        slots[index].filteredTexture = texture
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

    func encodePendingFilters(
        for indices: [Int],
        on commandBuffer: MTLCommandBuffer
    ) -> [(index: Int, revision: UInt64)]? {
        guard let gpuFilter else { return [] }
        var pending: [(index: Int, revision: UInt64, source: MTLTexture, dest: MTLTexture)] = []
        for index in indices {
            guard slots.indices.contains(index),
                  slots[index].uploadedFrameCount != nil,
                  let source = slots[index].activeTexture,
                  slots[index].filteredRevision != slots[index].revision,
                  let dest = ensureFilteredTexture(at: index, scale: gpuFilter.scale) else {
                continue
            }
            pending.append((index, slots[index].revision, source, dest))
        }
        guard !pending.isEmpty else { return [] }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return nil
        }
        for item in pending {
            context.encodeFilter(
                gpuFilter, source: item.source, destination: item.dest, encoder: encoder)
        }
        encoder.endEncoding()
        return pending.map { ($0.index, $0.revision) }
    }

    func markFiltered(_ completed: [(index: Int, revision: UInt64)]) {
        guard !completed.isEmpty else { return }
        for item in completed where slots.indices.contains(item.index) {
            slots[item.index].filteredRevision = item.revision
            filterDispatchCount += 1
        }
    }

    func revision(at index: Int) -> UInt64 {
        slots[index].revision
    }

    func uploadedTexture(at index: Int) -> MTLTexture? {
        guard slots[index].uploadedFrameCount != nil else { return nil }
        return slots[index].activeTexture
    }

    func renderTexture(at index: Int) -> MTLTexture? {
        guard slots[index].uploadedFrameCount != nil else { return nil }
        if gpuFilter != nil {
            return slots[index].filteredTexture
        }
        return slots[index].activeTexture
    }

    func hasAllocatedUploadTexture(at index: Int) -> Bool {
        slots.indices.contains(index) && slots[index].uploadTexture != nil
    }

    func hasAllocatedFilteredTexture(at index: Int) -> Bool {
        slots.indices.contains(index) && slots[index].filteredTexture != nil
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
                            tileWidth: Int, tileHeight: Int,
                            filter: VideoFilter = .none) throws {
        let store = try TileTextureStore(
            context: context, count: columns * rows,
            tileWidth: tileWidth, tileHeight: tileHeight,
            filter: filter)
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
        var activeLocals: [Int] = []
        if let fullscreen = activeFullscreen {
            textures.uploadIfNeeded(tile: tiles[fullscreen.index], at: fullscreen.local)
            activeLocals.append(fullscreen.local)
            hasStaleTiles = presentedRevisions[fullscreen.local]
                != textures.revision(at: fullscreen.local)
        } else {
            for (local, index) in range.enumerated() {
                guard local < textures.count, index < tiles.count else { break }
                textures.uploadIfNeeded(tile: tiles[index], at: local)
                activeLocals.append(local)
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

        guard let encodedFilters = textures.encodePendingFilters(
            for: activeLocals, on: commandBuffer) else {
            return false
        }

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
        let displayWidth = textures.displayWidth
        let displayHeight = textures.displayHeight

        // Aspect-fit letterbox in the cell (matches the old .resizeAspect),
        // computed in drawable pixels with row 0 = top, converted to NDC.
        func drawQuad(texture: MTLTexture, in cell: CGRect, brightness: Float) {
            let fit = Self.aspectFitRect(textureWidth: displayWidth,
                                         textureHeight: displayHeight, in: cell)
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
            if let texture = textures.renderTexture(at: fullscreen.local) {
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
                      let texture = textures.renderTexture(at: local) else { continue }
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

        textures.markFiltered(encodedFilters)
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
