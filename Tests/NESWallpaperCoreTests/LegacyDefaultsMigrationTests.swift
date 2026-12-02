// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import XCTest
@testable import nes_wallpaper

final class LegacyDefaultsMigrationTests: XCTestCase {
    func testCopiesLegacySettingsIntoEmptyDomain() {
        withDomains { legacy, current in
            UserDefaults.standard.setPersistentDomain(
                [WallpaperSettings.romsDirKey: "/roms", WallpaperSettings.columnsKey: 5],
                forName: legacy)

            LegacyDefaultsMigration.run(from: legacy, to: current)

            let settings = WallpaperSettings.load(defaults: UserDefaults(suiteName: current)!)
            XCTAssertEqual(settings.romsDir, "/roms")
            XCTAssertEqual(settings.columns, 5)
        }
    }

    func testIgnoresKeysThisAppDoesNotOwn() {
        withDomains { legacy, current in
            UserDefaults.standard.setPersistentDomain(
                [WallpaperSettings.romsDirKey: "/roms",
                 "SUAutomaticallyUpdate": true,
                 "SUFeedURL": "https://example.com/appcast.xml",
                 "ForeignSetting": 1],
                forName: legacy)

            LegacyDefaultsMigration.run(from: legacy, to: current)

            let migrated = UserDefaults.standard.persistentDomain(forName: current) ?? [:]
            XCTAssertEqual(Set(migrated.keys), [WallpaperSettings.romsDirKey, "SUAutomaticallyUpdate"])
        }
    }

    func testSkipsLegacyDomainWithOnlyForeignKeys() {
        withDomains { legacy, current in
            UserDefaults.standard.setPersistentDomain(["ForeignSetting": 1], forName: legacy)

            LegacyDefaultsMigration.run(from: legacy, to: current)

            XCTAssertNil(UserDefaults.standard.persistentDomain(forName: current))
        }
    }

    func testPersistedKeysCoverEverySavedSetting() {
        withDomains { _, current in
            let defaults = UserDefaults(suiteName: current)!
            var settings = WallpaperSettings.load(defaults: defaults)
            settings.romsDir = "/roms"
            settings.moviesDir = "/movies"
            settings.save(defaults: defaults)

            let saved = UserDefaults.standard.persistentDomain(forName: current) ?? [:]
            XCTAssertEqual(Set(saved.keys), WallpaperSettings.persistedKeys)
        }
    }

    func testLeavesExistingSettingsUntouched() {
        withDomains { legacy, current in
            UserDefaults.standard.setPersistentDomain(
                [WallpaperSettings.romsDirKey: "/old"], forName: legacy)
            UserDefaults.standard.setPersistentDomain(
                [WallpaperSettings.romsDirKey: "/new"], forName: current)

            LegacyDefaultsMigration.run(from: legacy, to: current)

            let settings = WallpaperSettings.load(defaults: UserDefaults(suiteName: current)!)
            XCTAssertEqual(settings.romsDir, "/new")
        }
    }

    private func withDomains(_ body: (String, String) -> Void) {
        let id = UUID().uuidString
        let legacy = "LegacyDefaultsMigrationTests.legacy.\(id)"
        let current = "LegacyDefaultsMigrationTests.current.\(id)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: legacy)
            UserDefaults.standard.removePersistentDomain(forName: current)
        }
        body(legacy, current)
    }
}
