// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import XCTest
@testable import nes_wallpaper
@testable import NESWallpaperCore

final class TASBrowserModelTests: XCTestCase {
    private func makePublication(id: Int, title: String, authors: [String] = ["author"]) -> TASPublication {
        TASPublication(
            id: id,
            title: title,
            movieFileName: "run-\(id).fm2",
            frames: 3600,
            systemFrameRate: 60.0988,
            authors: authors,
            obsoletedById: nil,
            publicationClass: "Standard",
            urls: [])
    }

    func testFilteredCachesRepeatedReadsAndUpdatesOnSearchChange() {
        let mario = makePublication(id: 1, title: "NES Super Mario Bros.", authors: ["HappyLee"])
        let zelda = makePublication(id: 2, title: "NES The Legend of Zelda", authors: ["LackAttack24"])
        let megaman = makePublication(id: 3, title: "NES Mega Man", authors: ["Deign"])
        let publications = [mario, zelda, megaman]

        var matchCalls = 0
        let model = TASBrowserModel(publications: publications) { publication, query in
            matchCalls += 1
            return TASPublication.matches(publication, search: query)
        }

        XCTAssertEqual(model.filtered, publications)
        XCTAssertEqual(model.filtered.count, 3)
        XCTAssertEqual(matchCalls, 0)

        model.searchText = "zelda"
        XCTAssertEqual(model.filtered, [zelda])
        XCTAssertEqual(model.filtered.count, 1)
        XCTAssertEqual(matchCalls, 3)

        _ = model.filtered
        _ = model.filtered
        XCTAssertEqual(matchCalls, 3)

        model.searchText = "zelda"
        XCTAssertEqual(matchCalls, 3)

        model.searchText = "deign"
        XCTAssertEqual(model.filtered, [megaman])
        XCTAssertEqual(matchCalls, 6)

        model.searchText = "   "
        XCTAssertEqual(model.filtered, publications)
        XCTAssertEqual(matchCalls, 6)
    }

    func testFilteredAppliesInitialSearchText() {
        let mario = makePublication(id: 1, title: "NES Super Mario Bros.")
        let zelda = makePublication(id: 2, title: "NES The Legend of Zelda")
        let model = TASBrowserModel(publications: [mario, zelda], searchText: "mario")

        XCTAssertEqual(model.filtered, [mario])
    }

    func testFilteredUpdatesWhenPublicationsLoadFromStore() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tas-browser-model-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mario = makePublication(id: 1, title: "NES Super Mario Bros.")
        let zelda = makePublication(id: 2, title: "NES The Legend of Zelda")
        let store = TASCatalogStore(directory: dir)
        try store.save(TASCatalog(fetchedAt: Date(), publications: [mario, zelda]))

        var matchCalls = 0
        let model = TASBrowserModel(store: store, searchText: "zelda") { publication, query in
            matchCalls += 1
            return TASPublication.matches(publication, search: query)
        }
        XCTAssertEqual(model.filtered, [])
        XCTAssertEqual(matchCalls, 0)

        model.onAppear()

        XCTAssertEqual(model.publications, [mario, zelda])
        XCTAssertEqual(model.filtered, [zelda])
        XCTAssertEqual(matchCalls, 2)

        _ = model.filtered
        XCTAssertEqual(matchCalls, 2)
    }
}
