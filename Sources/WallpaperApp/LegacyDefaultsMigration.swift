// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import Foundation

enum LegacyDefaultsMigration {
    static let ubernesDomain = "com.ubernes.wallpaper"

    static let migratedKeys = WallpaperSettings.persistedKeys
        .union(["SUEnableAutomaticChecks", "SUAutomaticallyUpdate"])

    static func run(
        from legacyDomain: String = ubernesDomain,
        to domain: String?,
        defaults: UserDefaults = .standard
    ) {
        guard let domain, domain != legacyDomain,
              defaults.persistentDomain(forName: domain)?.isEmpty ?? true,
              let legacy = defaults.persistentDomain(forName: legacyDomain)
        else { return }
        let migrated = legacy.filter { migratedKeys.contains($0.key) }
        guard !migrated.isEmpty else { return }
        defaults.setPersistentDomain(migrated, forName: domain)
    }
}
