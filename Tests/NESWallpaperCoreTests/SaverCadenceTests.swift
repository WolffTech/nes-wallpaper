// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import AppKit
import XCTest
@testable import SaverPlugin

final class SaverCadenceTests: XCTestCase {
    func testAnimationIntervalMatchesLowPowerMode() {
        XCTAssertEqual(NESWallpaperSaverView.animationInterval(lowPowerMode: false), 1.0 / 60.0)
        XCTAssertEqual(NESWallpaperSaverView.animationInterval(lowPowerMode: true), 1.0 / 30.0)
    }

    func testApplyLowPowerCadenceUpdatesOnlyOnChange() throws {
        let view = try XCTUnwrap(
            NESWallpaperSaverView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), isPreview: true))
        XCTAssertEqual(view.animationTimeInterval, 1.0 / 60.0)

        XCTAssertFalse(view.applyLowPowerCadence(false))
        XCTAssertEqual(view.animationTimeInterval, 1.0 / 60.0)

        XCTAssertTrue(view.applyLowPowerCadence(true))
        XCTAssertEqual(view.animationTimeInterval, 1.0 / 30.0)

        XCTAssertFalse(view.applyLowPowerCadence(true))
        XCTAssertEqual(view.animationTimeInterval, 1.0 / 30.0)

        XCTAssertTrue(view.applyLowPowerCadence(false))
        XCTAssertEqual(view.animationTimeInterval, 1.0 / 60.0)
    }
}
