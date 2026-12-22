// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import XCTest
import CShm
@testable import NESWallpaperCore

final class ShmV2Tests: XCTestCase {
    private var shmName = ""

    override func setUp() {
        super.setUp()
        // A regular file path: the transport is file-backed mmap so the
        // sandboxed screensaver can read it. Tests stay in the temp dir.
        shmName = NSTemporaryDirectory() + "nes.test.\(getpid()).frame"
    }

    override func tearDown() {
        unlink(shmName)
        super.tearDown()
    }

    func testCreateOpenRoundTrip() {
        guard let writer = nes_shm_create(shmName, 602, 480) else {
            XCTFail("create failed"); return
        }
        defer { nes_shm_close(writer, shmName, 1) }

        XCTAssertEqual(writer.pointee.width, 602)
        XCTAssertEqual(writer.pointee.height, 480)
        XCTAssertEqual(writer.pointee.pitch, 602 * 4)

        guard let reader = nes_shm_open(shmName) else {
            XCTFail("open failed"); return
        }
        defer { nes_shm_close(reader, shmName, 0) }

        XCTAssertEqual(reader.pointee.version, 2)
        XCTAssertEqual(reader.pointee.width, 602)
        XCTAssertEqual(reader.pointee.height, 480)

        // Buffers are adjacent, each width*height*4 bytes.
        let stride = nes_shm_pixels(writer, 1) - nes_shm_pixels(writer, 0)
        XCTAssertEqual(stride, 602 * 480 * 4)

        // Writes land in the mapping the reader sees, including the very
        // last byte of buffer 1 (bounds check on the segment size).
        let last = Int(nes_shm_pix_bytes(602, 480)) - 1
        nes_shm_pixels(writer, 1)[last] = 0xAB
        XCTAssertEqual(nes_shm_pixels(reader, 1)[last], 0xAB)
    }

    func testCreateFailsWhenDirectoryMissing() {
        XCTAssertNil(nes_shm_create(
            NSTemporaryDirectory() + "no-such-dir/nes.frame", 256, 240))
    }

    func testOpenFailsWhenFileMissing() {
        XCTAssertNil(nes_shm_open(shmName))
    }

    func testCreateRejectsOversizedDimensions() {
        XCTAssertNil(nes_shm_create(shmName, 769, 480))
        XCTAssertNil(nes_shm_create(shmName, 256, 721))
        XCTAssertNil(nes_shm_create(shmName, 0, 240))
    }

    func testOpenRejectsCorruptHeader() {
        guard let writer = nes_shm_create(shmName, 256, 240) else {
            XCTFail("create failed"); return
        }
        // A header whose dimensions disagree with the segment size (or whose
        // pitch is wrong) must be refused, not mapped short.
        writer.pointee.width = 300 // pitch and total size now both wrong
        XCTAssertNil(nes_shm_open(shmName))

        writer.pointee.width = 256
        writer.pointee.pitch = 999
        XCTAssertNil(nes_shm_open(shmName))

        writer.pointee.pitch = 256 * 4
        XCTAssertNotNil(nes_shm_open(shmName)) // restored: opens again
        nes_shm_close(writer, shmName, 1)
    }

    func testPosixV3CreateOpenAndUnlinkRoundTrip() {
        let name = "/nw.t.\(getpid()).0"
        defer { nes_shm_unlink_posix(name) }

        guard let writer = nes_shm_create_posix(name, 602, 480) else {
            XCTFail("posix create failed"); return
        }
        defer { nes_shm_close_posix(writer, name, 1) }

        XCTAssertEqual(writer.pointee.version, NES_SHM_VERSION_V3)
        XCTAssertEqual(writer.pointee.width, 602)
        XCTAssertEqual(writer.pointee.height, 480)
        XCTAssertEqual(writer.pointee.pitch, 2560)
        XCTAssertEqual(nes_shm_pixel_offset(writer, 0), Int(NES_SHM_ALIGN))
        XCTAssertEqual(nes_shm_pixel_offset(writer, 1) % Int(NES_SHM_ALIGN), 0)
        XCTAssertEqual(nes_shm_mapped_size(writer) % Int(getpagesize()), 0)

        guard let reader = nes_shm_open_posix(name) else {
            XCTFail("posix open failed"); return
        }
        defer { nes_shm_close_posix(reader, name, 0) }

        nes_shm_unlink_posix(name)
        XCTAssertNil(nes_shm_open_posix(name))

        let last = Int(nes_shm_buf_bytes(writer.pointee.pitch, 480)) - 1
        nes_shm_pixels(writer, 1)[last] = 0xCD
        XCTAssertEqual(nes_shm_pixels(reader, 1)[last], 0xCD)
    }

    func testPosixV3RejectsInvalidNamesAndDimensions() {
        XCTAssertNil(nes_shm_create_posix("no-leading-slash", 256, 240))
        XCTAssertNil(nes_shm_open_posix("no-leading-slash"))
        let name = "/nw.t.\(getpid()).1"
        defer { nes_shm_unlink_posix(name) }
        XCTAssertNil(nes_shm_create_posix(name, 769, 480))
        XCTAssertNil(nes_shm_create_posix(name, 256, 721))
        XCTAssertNil(nes_shm_create_posix(name, 0, 240))
    }

    func testCopyPixelsUnpacksAlignedPitchIntoTightV2Buffer() {
        let width: UInt32 = 602
        let height: UInt32 = 4
        let srcPitch = nes_shm_aligned_pitch(width)
        let dstPitch = width * 4
        XCTAssertGreaterThan(srcPitch, dstPitch)

        var src = [UInt8](repeating: 0xEE, count: Int(srcPitch * height))
        for y in 0..<Int(height) {
            for x in 0..<Int(dstPitch) {
                src[y * Int(srcPitch) + x] = UInt8((y * 31 + x) & 0xFF)
            }
        }
        var dst = [UInt8](repeating: 0, count: Int(dstPitch * height))
        src.withUnsafeBufferPointer { s in
            dst.withUnsafeMutableBufferPointer { d in
                nes_shm_copy_pixels(d.baseAddress, dstPitch, s.baseAddress, srcPitch, width, height)
            }
        }

        for y in 0..<Int(height) {
            for x in 0..<Int(dstPitch) {
                XCTAssertEqual(dst[y * Int(dstPitch) + x], UInt8((y * 31 + x) & 0xFF))
            }
        }
    }

    /// The sizes the app allocates textures from must match what the shim's
    /// fceux_set_video_filter emits (and nes-helper publishes) per filter.
    func testVideoFilterOutputSizes() {
        let expected: [VideoFilter: (Int, Int)] = [
            .none: (256, 240),
            .hq2x: (512, 480), .scale2x: (512, 480),
            .ntscComposite: (602, 480), .ntscSVideo: (602, 480),
            .ntscRGB: (602, 480), .ntscMono: (602, 480),
            .hq3x: (768, 720), .scale3x: (768, 720),
        ]
        XCTAssertEqual(expected.count, VideoFilter.allCases.count)
        for filter in VideoFilter.allCases {
            XCTAssertNotNil(expected[filter])
            XCTAssertEqual(filter.outputSize.width, expected[filter]?.0, "\(filter)")
            XCTAssertEqual(filter.outputSize.height, expected[filter]?.1, "\(filter)")
            XCTAssertLessThanOrEqual(filter.outputSize.width, 768)
            XCTAssertLessThanOrEqual(filter.outputSize.height, 720)
            XCTAssertLessThanOrEqual(filter.publishedSize.width, 602)
            XCTAssertLessThanOrEqual(filter.publishedSize.height, 240)
        }

        XCTAssertEqual(VideoFilter.none.publishedSize.width, 256)
        XCTAssertEqual(VideoFilter.none.publishedSize.height, 240)
        XCTAssertEqual(VideoFilter.hq3x.publishedSize.width, 256)
        XCTAssertEqual(VideoFilter.hq3x.publishedSize.height, 240)
        XCTAssertEqual(VideoFilter.hq3x.helperFilter, .none)
        XCTAssertEqual(VideoFilter.scale3x.helperFilter, .none)
        XCTAssertEqual(VideoFilter.ntscComposite.publishedSize.width, 602)
        XCTAssertEqual(VideoFilter.ntscComposite.publishedSize.height, 240)
        XCTAssertEqual(VideoFilter.ntscComposite.helperFilter, .ntscComposite)
    }
}
