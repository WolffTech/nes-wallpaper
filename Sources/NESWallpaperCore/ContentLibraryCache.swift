// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import Darwin
import Foundation

public struct FileFingerprint: Codable, Equatable, Sendable {
    public let size: Int64
    public let mtimeSeconds: Int64
    public let mtimeNanoseconds: Int64

    public init(size: Int64, mtimeSeconds: Int64, mtimeNanoseconds: Int64) {
        self.size = size
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
    }

    public static func measure(at url: URL) -> FileFingerprint? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileFingerprint(
            size: Int64(st.st_size),
            mtimeSeconds: Int64(st.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int64(st.st_mtimespec.tv_nsec))
    }
}

public struct CachedFM2Metadata: Codable, Equatable, Sendable {
    public let romChecksum: Data
    public let frameCount: Int

    public init(romChecksum: Data, frameCount: Int) {
        self.romChecksum = romChecksum
        self.frameCount = frameCount
    }
}

public final class ContentLibraryCache {
    public static let shared = ContentLibraryCache(directory: defaultDirectory())

    private struct ROMEntry: Codable, Equatable {
        let fingerprint: FileFingerprint
        let checksum: Data?
    }

    private struct MovieEntry: Codable, Equatable {
        let fingerprint: FileFingerprint
        let metadata: CachedFM2Metadata?
    }

    private struct Store: Codable, Equatable {
        static let currentVersion = 1
        var version: Int = Self.currentVersion
        var roms: [String: ROMEntry] = [:]
        var movies: [String: MovieEntry] = [:]
    }

    private let fileURL: URL
    private let lock = NSLock()
    private var loaded = false
    private var store = Store()
    private var dirty = false
    private var hits = 0
    private var misses = 0

    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("content-library-cache.json")
    }

    public static func defaultDirectory() -> URL {
        TASCatalogStore.defaultDirectory()
    }

    var hitCount: Int { lock.withLock { hits } }
    var missCount: Int { lock.withLock { misses } }

    public func romChecksum(for url: URL, compute: (URL) -> Data?) -> Data? {
        guard let fingerprint = FileFingerprint.measure(at: url) else {
            return compute(url)
        }
        let key = url.standardizedFileURL.path
        let cached: (hit: Bool, value: Data?) = lock.withLock {
            ensureLoadedLocked()
            if let entry = store.roms[key], entry.fingerprint == fingerprint {
                hits += 1
                return (true, entry.checksum)
            }
            misses += 1
            return (false, nil)
        }
        if cached.hit { return cached.value }
        let value = compute(url)
        lock.withLock {
            store.roms[key] = ROMEntry(fingerprint: fingerprint, checksum: value)
            dirty = true
        }
        return value
    }

    public func movieMetadata(
        for url: URL,
        compute: (URL) -> CachedFM2Metadata?
    ) -> CachedFM2Metadata? {
        guard let fingerprint = FileFingerprint.measure(at: url) else {
            return compute(url)
        }
        let key = url.standardizedFileURL.path
        let cached: (hit: Bool, value: CachedFM2Metadata?) = lock.withLock {
            ensureLoadedLocked()
            if let entry = store.movies[key], entry.fingerprint == fingerprint {
                hits += 1
                return (true, entry.metadata)
            }
            misses += 1
            return (false, nil)
        }
        if cached.hit { return cached.value }
        let value = compute(url)
        lock.withLock {
            store.movies[key] = MovieEntry(fingerprint: fingerprint, metadata: value)
            dirty = true
        }
        return value
    }

    func pruneMissingROMs(in directory: URL, keeping urls: [URL]) {
        let dirPath = directory.standardizedFileURL.path
        let keep = Set(urls.map { $0.standardizedFileURL.path })
        lock.withLock {
            ensureLoadedLocked()
            let before = store.roms.count
            store.roms = store.roms.filter { key, _ in
                guard URL(fileURLWithPath: key).deletingLastPathComponent().standardizedFileURL.path == dirPath else {
                    return true
                }
                return keep.contains(key)
            }
            if store.roms.count != before { dirty = true }
        }
    }

    func pruneMissingMovies(in directory: URL, keeping urls: [URL]) {
        let dirPath = directory.standardizedFileURL.path
        let keep = Set(urls.map { $0.standardizedFileURL.path })
        lock.withLock {
            ensureLoadedLocked()
            let before = store.movies.count
            store.movies = store.movies.filter { key, _ in
                guard URL(fileURLWithPath: key).deletingLastPathComponent().standardizedFileURL.path == dirPath else {
                    return true
                }
                return keep.contains(key)
            }
            if store.movies.count != before { dirty = true }
        }
    }

    public func flush() {
        lock.withLock {
            guard dirty else { return }
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(store)
                try data.write(to: fileURL, options: [.atomic])
                dirty = false
            } catch {
                return
            }
        }
    }

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let decoded = try? JSONDecoder().decode(Store.self, from: data),
              decoded.version == Store.currentVersion else {
            try? FileManager.default.removeItem(at: fileURL)
            store = Store()
            return
        }
        store = decoded
    }
}
