import Foundation

extension FilmRollViewModel {
    // MARK: - UserDefaults migration

    /// One-time migration of legacy `positiv.*` UserDefaults (from current defaults or the former `org.positiv.macos` bundle domain).
    static func migrateLegacyPreferencesIfNeeded(in defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: PrefKey.migratedFromPositiv) else { return }
        let legacyDomain = defaults.persistentDomain(forName: "org.positiv.macos") ?? [:]
        let keyPairs: [(String, String)] = [
            ("positiv.export.as16BitTIFF", PrefKey.exportTIFF),
            ("positiv.export.qualityPercent", PrefKey.exportQuality),
            ("positiv.export.scalePercent", PrefKey.exportScale),
            ("positiv.export.filenameTemplate", PrefKey.exportTemplate),
            ("positiv.export.lastFolder", PrefKey.exportFolder),
            ("positiv.import.recentPaths", PrefKey.recentPaths),
            ("positiv.meta.embed", PrefKey.metaEmbed),
            ("positiv.meta.filmStock", PrefKey.metaStock),
            ("positiv.meta.iso", PrefKey.metaISO),
            ("positiv.meta.camera", PrefKey.metaCamera),
            ("positiv.meta.lens", PrefKey.metaLens),
            ("positiv.meta.notes", PrefKey.metaNotes),
            ("positiv.meta.expanded", PrefKey.metaExpanded)
        ]
        for (legacyKey, newKey) in keyPairs {
            guard defaults.object(forKey: newKey) == nil else { continue }
            if let value = defaults.object(forKey: legacyKey) ?? legacyDomain[legacyKey] {
                defaults.set(value, forKey: newKey)
            }
        }
        defaults.set(true, forKey: PrefKey.migratedFromPositiv)
    }

    // MARK: - Internal recipe persistence (debounced, stored in Application Support)

    func scheduleSidecarSave(_ item: FilmItem) {
        guard item.recipeStorageURL != nil else { return }
        pendingSidecarIDs.insert(item.id)
        sidecarFlushTask?.cancel()
        sidecarFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            self?.flushSidecars()
        }
    }

    /// Persists edited recipes to `~/Library/Application Support/Unmask/Recipes/` (and deletes any stored
    /// recipe whose frame was reset back to default). Never writes files into the user's scan folders.
    /// With `synchronously: true`, also drains any already-queued async writes before returning (used on quit).
    public func flushSidecars(synchronously: Bool = false) {
        let actions: [RecipeStorageAction]
        if pendingSidecarIDs.isEmpty {
            actions = []
        } else {
            actions = items
                .filter { pendingSidecarIDs.contains($0.id) }
                .compactMap { $0.pendingRecipeStorageAction() }
            pendingSidecarIDs.removeAll()
        }
        guard !actions.isEmpty || synchronously else { return }
        let applyActions: @Sendable () -> Void = {
            for action in actions {
                if let err = FilmItem.applyRecipeStorageAction(action) {
                    fputs("Unmask: failed to save recipe: \(err.localizedDescription)\n", stderr)
                }
            }
        }
        if synchronously {
            BackgroundQueues.io.sync(execute: applyActions)
        } else {
            BackgroundQueues.io.async(execute: applyActions)
        }
    }

    // MARK: - Recent rolls (persisted in UserDefaults; never auto-loaded on launch)

    func loadRecentsFromDefaults() {
        let rawPaths = UserDefaults.standard.stringArray(forKey: PrefKey.recentPaths) ?? []
        let fm = FileManager.default
        var seen = Set<String>()
        var valid: [RecentRollEntry] = []
        for path in rawPaths {
            let canonical = Self.canonicalPath(for: URL(fileURLWithPath: path))
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: canonical, isDirectory: &isDir),
                  seen.insert(canonical).inserted else { continue }
            valid.append(RecentRollEntry(
                url: URL(fileURLWithPath: canonical, isDirectory: isDir.boolValue),
                isDirectory: isDir.boolValue
            ))
            if valid.count >= maxRecentRolls { break }
        }
        recentRolls = valid
        let persisted = valid.map(\.url.path)
        if persisted != rawPaths {
            saveRecentsToDefaults()
        }
    }

    func saveRecentsToDefaults() {
        let paths = recentRolls.map(\.url.path)
        if paths.isEmpty {
            UserDefaults.standard.removeObject(forKey: PrefKey.recentPaths)
        } else {
            UserDefaults.standard.set(paths, forKey: PrefKey.recentPaths)
        }
    }

    /// Removes any recent entries whose folder or file no longer exists on disk.
    public func pruneMissingRecents() {
        let fm = FileManager.default
        let kept = recentRolls.filter { fm.fileExists(atPath: $0.url.path) }
        guard kept != recentRolls else { return }
        recentRolls = kept
        saveRecentsToDefaults()
    }

    /// Records the imported folder(s) or single file(s) at the top of `recentRolls` (max 8, canonical dedup).
    func recordRecents(sourceInputs: [URL], loadedURLs: [URL]) {
        guard !loadedURLs.isEmpty else { return }
        let fm = FileManager.default
        let loadedCanonical = loadedURLs.map(Self.canonicalPath(for:))

        var candidates: [String] = []
        var coveredIndices = Set<Int>()

        // 1. Folders explicitly imported by the user
        for input in sourceInputs {
            let path = Self.canonicalPath(for: input)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            let prefix = path.hasSuffix("/") ? path : path + "/"
            var matchedAny = false
            for (idx, filePath) in loadedCanonical.enumerated() where filePath.hasPrefix(prefix) {
                coveredIndices.insert(idx)
                matchedAny = true
            }
            if matchedAny { candidates.append(path) }
        }

        // 2. Directly selected files: collapse >=2 files from the same folder into that folder; keep single files as-is
        var filesByParent: [String: [String]] = [:]
        var parentOrder: [String] = []
        for (idx, filePath) in loadedCanonical.enumerated() where !coveredIndices.contains(idx) {
            let parent = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
            if filesByParent[parent] == nil { parentOrder.append(parent) }
            filesByParent[parent, default: []].append(filePath)
        }
        for parent in parentOrder {
            let group = filesByParent[parent] ?? []
            if group.count >= 2 {
                candidates.append(parent)
            } else if let single = group.first {
                candidates.append(single)
            }
        }

        guard !candidates.isEmpty else { return }
        var updated = recentRolls
        for path in candidates.reversed() {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            let entry = RecentRollEntry(
                url: URL(fileURLWithPath: path, isDirectory: isDir.boolValue),
                isDirectory: isDir.boolValue
            )
            updated.removeAll { $0.id == entry.id }
            updated.insert(entry, at: 0)
        }
        // Prune vanished entries and cap at 8
        updated = updated.filter { fm.fileExists(atPath: $0.url.path) }
        if updated.count > maxRecentRolls {
            updated = Array(updated.prefix(maxRecentRolls))
        }
        recentRolls = updated
        saveRecentsToDefaults()
    }

    public func openRecent(_ entry: RecentRollEntry) {
        guard FileManager.default.fileExists(atPath: entry.url.path) else {
            recentRolls.removeAll { $0.id == entry.id }
            saveRecentsToDefaults()
            statusBannerMessage = "\"\(entry.displayName)\" could not be found · removed from Recents"
            return
        }
        importURLs([entry.url])
    }

    public func clearRecents() {
        recentRolls = []
        saveRecentsToDefaults()
    }
}
