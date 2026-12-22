// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import CryptoKit
import Foundation

/// An FM2 movie paired with the ROM it was recorded against.
public struct MatchedMovie {
    public let romURL: URL
    public let movieURL: URL
    public let frameCount: Int
    /// Movie filename without extension.
    public let displayName: String
}

/// Scans a folder of NES ROMs and a folder of FM2 movies and matches them by
/// checksum: FCEUX embeds the MD5 of the ROM bytes after the 16-byte iNES
/// header in each movie's `romChecksum` header line.
public final class ContentLibrary {
    public private(set) var matches: [MatchedMovie] = []
    /// Movies with no parseable checksum or no matching ROM.
    public private(set) var unmatched: [URL] = []
    /// Valid iNES ROMs whose checksum matched no movie; playable without a
    /// movie (no input: title/attract mode). Files that fail the iNES check
    /// are excluded entirely, same as for matching.
    public private(set) var romsWithoutMovies: [URL] = []

    public static let maxUnanchoredStartFrame = 18_000

    public init(romsDir: URL, moviesDir: URL, cache: ContentLibraryCache? = nil) {
        let romURLs = Self.files(in: romsDir, extension: "nes")
        let movieURLs = Self.files(in: moviesDir, extension: "fm2")

        // First ROM with a given checksum wins (duplicates are the same game).
        var romsByChecksum: [Data: URL] = [:]
        for romURL in romURLs {
            let checksum: Data?
            if let cache {
                checksum = cache.romChecksum(for: romURL, compute: Self.romChecksum)
            } else {
                checksum = Self.romChecksum(romURL)
            }
            guard let checksum else { continue }
            if romsByChecksum[checksum] == nil { romsByChecksum[checksum] = romURL }
        }

        var matchedChecksums: Set<Data> = []
        for movieURL in movieURLs {
            let metadata: CachedFM2Metadata?
            if let cache {
                metadata = cache.movieMetadata(for: movieURL, compute: Self.movieMetadata)
            } else {
                metadata = Self.movieMetadata(movieURL)
            }
            guard let metadata,
                  !metadata.romChecksum.isEmpty,
                  let romURL = romsByChecksum[metadata.romChecksum] else {
                unmatched.append(movieURL)
                continue
            }
            matchedChecksums.insert(metadata.romChecksum)
            matches.append(MatchedMovie(
                romURL: romURL,
                movieURL: movieURL,
                frameCount: metadata.frameCount,
                displayName: movieURL.deletingPathExtension().lastPathComponent))
        }

        if let cache {
            cache.pruneMissingROMs(in: romsDir, keeping: romURLs)
            cache.pruneMissingMovies(in: moviesDir, keeping: movieURLs)
            cache.flush()
        }

        romsWithoutMovies = romsByChecksum
            .filter { !matchedChecksums.contains($0.key) }
            .map(\.value)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        Self.log("content-library: \(romURLs.count) roms, \(movieURLs.count) movies, "
            + "\(matches.count) matched, \(romsWithoutMovies.count) roms without movies")
    }

    public func randomMatch() -> MatchedMovie? {
        matches.randomElement()
    }

    /// Uniform random pick across matched movies and, optionally, ROMs with
    /// no matching movie. Every movie for an excluded ROM is removed from the
    /// candidate pool, so alternate runs of the same game cannot bypass the
    /// exclusion. With randomizedStart, matched picks start at a random point
    /// in the first 70% of the movie (capped for anchor-less movies so
    /// fast-forward stays within the rotation timeout).
    /// Without it, and for movie-less picks, playback starts at power-on.
    public func randomTileSpec(includeROMsWithoutMovies: Bool,
                               excludingROMs: Set<String> = [],
                               randomizedStart: Bool = true) -> TileSpec? {
        let eligibleMatches = matches.filter { !excludingROMs.contains($0.romURL.path) }
        let eligibleROMs = includeROMsWithoutMovies
            ? romsWithoutMovies.filter { !excludingROMs.contains($0.path) }
            : []
        let total = eligibleMatches.count + eligibleROMs.count
        guard total > 0 else { return nil }
        let index = Int.random(in: 0..<total)
        guard index < eligibleMatches.count else {
            return TileSpec(rom: eligibleROMs[index - eligibleMatches.count].path, movie: nil)
        }
        let match = eligibleMatches[index]
        let percentCap = Int(Double(match.frameCount) * 0.7)
        let hasAnchors = FileManager.default.fileExists(atPath: match.movieURL.path + ".anchors")
        let maxStart: Int
        if !randomizedStart {
            maxStart = 0
        } else if hasAnchors {
            maxStart = percentCap
        } else {
            maxStart = min(percentCap, Self.maxUnanchoredStartFrame)
        }
        return TileSpec(
            rom: match.romURL.path,
            movie: match.movieURL.path,
            startFrame: maxStart > 0 ? Int.random(in: 0...maxStart) : 0)
    }

    static func movieMetadata(_ url: URL) -> CachedFM2Metadata? {
        guard let header = try? FM2Header.parse(fileURL: url) else { return nil }
        return CachedFM2Metadata(romChecksum: header.romChecksum, frameCount: header.frameCount)
    }

    /// MD5 of the ROM bytes after the 16-byte iNES header, or nil if the file
    /// is unreadable, shorter than the header, or lacks the "NES\x1a" magic.
    static func romChecksum(_ url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count >= 16,
              data.prefix(4).elementsEqual([0x4E, 0x45, 0x53, 0x1A]) else { // "NES\x1a"
            return nil
        }
        return Data(Insecure.MD5.hash(data: data.dropFirst(16)))
    }

    /// Non-recursive listing of regular files with the given extension
    /// (case-insensitive), sorted by name. An unreadable directory is
    /// treated as empty.
    static func files(in directory: URL, extension ext: String) -> [URL] {
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])
        } catch {
            log("content-library: cannot read \(directory.path): \(error.localizedDescription)")
            return []
        }
        return contents
            .filter { $0.pathExtension.lowercased() == ext }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
