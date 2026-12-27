// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import XCTest
@testable import nes_wallpaper

final class SaverInstallModelTests: XCTestCase {
    private let defaultsSuite = "nes-wallpaper-saver-tests-\(UUID().uuidString)"

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: defaultsSuite)
        super.tearDown()
    }

    func testInstallCopiesBundleWithoutOpeningSystemSettings() throws {
        try withTempDirectory { dir in
            let bundled = dir.appendingPathComponent("Bundled.saver")
            try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
            try Data("new".utf8).write(to: bundled.appendingPathComponent("Info.plist"))

            let destination = dir
                .appendingPathComponent("Screen Savers")
                .appendingPathComponent("NES Wallpaper.saver")
            var openedURLs: [URL] = []

            let model = SaverInstallModel(
                bundledURL: bundled,
                destinationURL: destination,
                openURL: { openedURLs.append($0) })

            model.load()
            XCTAssertFalse(model.installed)
            XCTAssertTrue(model.available)

            model.install()

            XCTAssertTrue(model.installed)
            XCTAssertNil(model.lastError)
            XCTAssertTrue(openedURLs.isEmpty)
            let copied = try Data(contentsOf: destination.appendingPathComponent("Info.plist"))
            XCTAssertEqual(copied, Data("new".utf8))
        }
    }

    func testInstallReplacesExistingBundleContents() throws {
        try withTempDirectory { dir in
            let bundled = dir.appendingPathComponent("Bundled.saver")
            try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
            try Data("v2".utf8).write(to: bundled.appendingPathComponent("new.txt"))

            let destination = dir.appendingPathComponent("NES Wallpaper.saver")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try Data("old".utf8).write(to: destination.appendingPathComponent("stale.txt"))

            let model = SaverInstallModel(
                bundledURL: bundled,
                destinationURL: destination,
                openURL: { _ in })

            model.install()

            XCTAssertTrue(model.installed)
            XCTAssertNil(model.lastError)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: destination.appendingPathComponent("stale.txt").path))
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: destination.appendingPathComponent("new.txt").path))
        }
    }

    func testInstallFailurePreservesLastError() throws {
        try withTempDirectory { dir in
            let missingSource = dir.appendingPathComponent("Missing.saver")
            let destination = dir.appendingPathComponent("NES Wallpaper.saver")
            let model = SaverInstallModel(
                bundledURL: missingSource,
                destinationURL: destination,
                openURL: { _ in })

            model.install()

            XCTAssertFalse(model.installed)
            XCTAssertNotNil(model.lastError)
        }
    }

    func testSaverWithoutRevisionIsOutdatedUntilUpdated() throws {
        try withTempDirectory { dir in
            let model = try makeModel(in: dir, bundledRevision: 1)
            try writeSaver(at: installedURL(in: dir), revision: nil)

            model.load()
            XCTAssertEqual(model.state, .outdated)
            XCTAssertEqual(
                model.statusSubtitle(loginItemAvailable: true, loginItemEnabled: false),
                "Update available")

            model.install()
            XCTAssertEqual(model.state, .current)
            XCTAssertFalse(model.shouldPromptForUpdate)
        }
    }

    func testMissingSaverNeverPrompts() throws {
        try withTempDirectory { dir in
            let model = try makeModel(in: dir, bundledRevision: 1)

            model.load()

            XCTAssertEqual(model.state, .notInstalled)
            XCTAssertFalse(model.shouldPromptForUpdate)
        }
    }

    func testUpdatePromptAppearsOncePerBundledRevision() throws {
        try withTempDirectory { dir in
            try writeSaver(at: installedURL(in: dir), revision: 1)

            let model = try makeModel(in: dir, bundledRevision: 2)
            model.load()
            XCTAssertTrue(model.shouldPromptForUpdate)
            model.recordUpdatePrompt()
            XCTAssertFalse(model.shouldPromptForUpdate)
            XCTAssertEqual(model.state, .outdated)

            let newerModel = try makeModel(in: dir, bundledRevision: 3)
            newerModel.load()
            XCTAssertTrue(newerModel.shouldPromptForUpdate)
        }
    }

    func testUninstallRemovesInstalledBundle() throws {
        try withTempDirectory { dir in
            let destination = dir.appendingPathComponent("NES Wallpaper.saver")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try Data("saver".utf8).write(to: destination.appendingPathComponent("Info.plist"))

            let model = SaverInstallModel(
                bundledURL: nil,
                destinationURL: destination,
                openURL: { _ in })

            model.load()
            XCTAssertTrue(model.installed)

            model.uninstall()

            XCTAssertFalse(model.installed)
            XCTAssertNil(model.lastError)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testUninstallWhenMissingClearsStateWithoutError() throws {
        try withTempDirectory { dir in
            let destination = dir.appendingPathComponent("NES Wallpaper.saver")
            let model = SaverInstallModel(
                bundledURL: nil,
                destinationURL: destination,
                openURL: { _ in })
            model.state = .current

            model.uninstall()

            XCTAssertFalse(model.installed)
            XCTAssertNil(model.lastError)
        }
    }

    func testOpenSystemSettingsOpensScreenSaverPane() throws {
        let expectedURL = try XCTUnwrap(SaverInstallModel.systemSettingsURL)
        var openedURLs: [URL] = []
        let model = SaverInstallModel(
            bundledURL: nil,
            destinationURL: URL(fileURLWithPath: "/nonexistent/NES Wallpaper.saver"),
            openURL: { openedURLs.append($0) })

        model.openSystemSettings()

        XCTAssertEqual(openedURLs, [expectedURL])
    }

    func testStatusSubtitleReflectsInstallAndLoginItemState() {
        let model = SaverInstallModel(
            bundledURL: nil,
            destinationURL: URL(fileURLWithPath: "/nonexistent/NES Wallpaper.saver"),
            openURL: { _ in })

        model.state = .notInstalled
        XCTAssertEqual(
            model.statusSubtitle(loginItemAvailable: true, loginItemEnabled: false),
            "Not installed")
        XCTAssertEqual(
            model.statusSubtitle(loginItemAvailable: true, loginItemEnabled: true),
            "Not installed")

        model.state = .current
        XCTAssertEqual(
            model.statusSubtitle(loginItemAvailable: true, loginItemEnabled: false),
            "Installed \u{00B7} Launch at Login off")
        XCTAssertEqual(
            model.statusSubtitle(loginItemAvailable: true, loginItemEnabled: true),
            "Installed")
        XCTAssertEqual(
            model.statusSubtitle(loginItemAvailable: false, loginItemEnabled: false),
            "Installed")
    }

    private func installedURL(in dir: URL) -> URL {
        dir.appendingPathComponent("NES Wallpaper.saver")
    }

    private func makeModel(in dir: URL, bundledRevision: Int) throws -> SaverInstallModel {
        let bundled = dir.appendingPathComponent("Bundled-\(bundledRevision).saver")
        try writeSaver(at: bundled, revision: bundledRevision)
        return SaverInstallModel(
            bundledURL: bundled,
            destinationURL: installedURL(in: dir),
            defaults: try XCTUnwrap(UserDefaults(suiteName: defaultsSuite)),
            openURL: { _ in })
    }

    private func writeSaver(at url: URL, revision: Int?) throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleShortVersionString": "0.2.0"]
        info[SaverInstallModel.revisionInfoKey] = revision
        try PropertyListSerialization
            .data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nes-wallpaper-saver-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }
}
