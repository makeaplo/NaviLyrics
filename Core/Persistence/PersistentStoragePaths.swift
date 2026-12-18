import Foundation

/// Central helper for durable, purge-proof on-device storage under
/// `Library/Application Support/NaviLyrics/`.
///
/// Unlike `Library/Caches/` — which iOS can wipe silently during app updates
/// or storage reclamation — `Application Support` survives upgrades and cache
/// sweeps while still respecting Apple storage guidelines via
/// `isExcludedFromBackup = true` for regenerable/API-backed archives.
nonisolated enum PersistentStoragePaths {
    static var applicationSupportRoot: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("NaviLyrics", isDirectory: true)
    }

    static var legacyCachesRoot: URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("NaviLyrics", isDirectory: true)
    }

    /// Returns `Application Support/NaviLyrics/<subpath>`, creating it if needed,
    /// applying the requested iPhone/iCloud backup policy, and idempotently
    /// migrating any pre-upgrade data from `Caches/NaviLyrics/<legacyCachesSubpath>`.
    static func durableDirectory(
        subpath: String,
        legacyCachesSubpath: String? = nil,
        excludeFromBackup: Bool = false,
        appSupportRoot: URL? = nil,
        cachesRoot: URL? = nil,
        fileManager: FileManager = .default
    ) -> URL {
        let targetRoot = appSupportRoot ?? applicationSupportRoot
        let destination = targetRoot.appendingPathComponent(subpath, isDirectory: true)
        prepareDurableDirectory(
            destination,
            excludeFromBackup: excludeFromBackup,
            fileManager: fileManager
        )

        if let legacyCachesSubpath, !legacyCachesSubpath.isEmpty {
            let sourceRoot = cachesRoot ?? legacyCachesRoot
            let legacyDirectory = sourceRoot.appendingPathComponent(legacyCachesSubpath, isDirectory: true)
            migrateDirectoryContents(
                from: legacyDirectory,
                to: destination,
                excludeFromBackup: excludeFromBackup,
                fileManager: fileManager
            )
        }
        return destination
    }

    /// Migrates matching top-level files (e.g. `library-catalog-*.json`) from
    /// `Caches/NaviLyrics/` into `Application Support/NaviLyrics/<subpath>`.
    static func migrateMatchingFiles(
        prefix: String,
        from legacyDirectory: URL? = nil,
        to destinationDirectory: URL,
        excludeFromBackup: Bool = true,
        fileManager: FileManager = .default
    ) {
        prepareDurableDirectory(
            destinationDirectory,
            excludeFromBackup: excludeFromBackup,
            fileManager: fileManager
        )
        let sourceDir = legacyDirectory ?? legacyCachesRoot
        guard let entries = try? fileManager.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for sourceURL in entries where sourceURL.lastPathComponent.hasPrefix(prefix) {
            let destinationURL = destinationDirectory.appendingPathComponent(sourceURL.lastPathComponent)
            migrateSingleFile(from: sourceURL, to: destinationURL, fileManager: fileManager)
        }
    }

    static func prepareDurableDirectory(
        _ directory: URL,
        excludeFromBackup: Bool = false,
        fileManager: FileManager = .default
    ) {
        var mutableURL = directory
        do {
            try fileManager.createDirectory(
                at: mutableURL,
                withIntermediateDirectories: true
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = excludeFromBackup
            try? mutableURL.setResourceValues(values)
        } catch {
            // Best-effort directory setup.
        }
    }

    /// Recursively merges files from `source` into `destination`, keeping newer
    /// files when a collision occurs, then cleans up migrated source files.
    static func migrateDirectoryContents(
        from source: URL,
        to destination: URL,
        excludeFromBackup: Bool = false,
        fileManager: FileManager = .default
    ) {
        var isSourceDir: ObjCBool = false
        guard fileManager.fileExists(atPath: source.path, isDirectory: &isSourceDir),
              isSourceDir.boolValue,
              source.standardizedFileURL != destination.standardizedFileURL else {
            return
        }

        prepareDurableDirectory(
            destination,
            excludeFromBackup: excludeFromBackup,
            fileManager: fileManager
        )

        guard let items = try? fileManager.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for item in items {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            var itemIsDir: ObjCBool = false
            guard fileManager.fileExists(atPath: item.path, isDirectory: &itemIsDir) else {
                continue
            }
            if itemIsDir.boolValue {
                migrateDirectoryContents(
                    from: item,
                    to: target,
                    excludeFromBackup: excludeFromBackup,
                    fileManager: fileManager
                )
            } else {
                migrateSingleFile(from: item, to: target, fileManager: fileManager)
            }
        }

        // Remove source directory if empty after migration.
        if let remaining = try? fileManager.contentsOfDirectory(atPath: source.path),
           remaining.isEmpty {
            try? fileManager.removeItem(at: source)
        }
    }

    private static func migrateSingleFile(
        from source: URL,
        to destination: URL,
        fileManager: FileManager
    ) {
        guard fileManager.fileExists(atPath: source.path) else { return }

        if fileManager.fileExists(atPath: destination.path) {
            let sourceDate = (try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let destDate = (try? destination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if sourceDate > destDate {
                try? fileManager.removeItem(at: destination)
                do {
                    try fileManager.moveItem(at: source, to: destination)
                } catch {
                    if let data = try? Data(contentsOf: source) {
                        try? data.write(to: destination, options: .atomic)
                        try? fileManager.removeItem(at: source)
                    }
                }
            } else {
                try? fileManager.removeItem(at: source)
            }
            return
        }

        do {
            try fileManager.moveItem(at: source, to: destination)
        } catch {
            if let data = try? Data(contentsOf: source) {
                try? data.write(to: destination, options: .atomic)
                try? fileManager.removeItem(at: source)
            }
        }
    }
}
