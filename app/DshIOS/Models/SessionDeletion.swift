import Foundation

/// Deleting an archived conversation, which the engine has no operation for.
/// What a session is made of is files: its log directory under
/// `~/.dsh/sessions`, its projection checkpoint, and its place in the
/// workspace registry (`~/.dsh/storages/workspace`). The session list is read
/// back from those files on every `session/list`, so once they are gone the
/// session leaves the list at the next refresh and cannot come back. The
/// registry also lives in the engine's memory, and a registry write from
/// there can put the session's ids back into the files during the same run;
/// the ids are therefore kept in `deleted-sessions.json` and stripped again
/// at every launch, before the engine starts, until the files no longer name
/// the session.
enum SessionDeletion {
    enum Failure: Error {
        case notArchived
        case malformedRegistry
    }

    // MARK: Locations

    private static var sessionsRoot: URL { EnginePaths.dshHome.appendingPathComponent("sessions", isDirectory: true) }
    private static var storages: URL { EnginePaths.dshHome.appendingPathComponent("storages", isDirectory: true) }
    private static var workspaceUnit: URL { storages.appendingPathComponent("workspace", isDirectory: true) }
    private static var legacyUnitFile: URL { storages.appendingPathComponent("workspace.json") }
    private static var pendingFile: URL { EnginePaths.data.appendingPathComponent("deleted-sessions.json") }
    private static var trash: URL { EnginePaths.data.appendingPathComponent("session-delete-trash", isDirectory: true) }

    private static func projectionCheckpoint(of id: String) -> URL {
        storages.appendingPathComponent("session_projcache", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("\(id).json")
    }

    /// The session's composer draft, where `DraftStore` keeps it.
    private static func draftFile(of id: String) -> URL {
        let name = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? id
        return EnginePaths.data.appendingPathComponent("drafts", isDirectory: true)
            .appendingPathComponent("\(name).json")
    }

    // MARK: The session's directory

    /// `encodeSegment` of `dsh-session-persistence-jsonl`: the name of one
    /// session's directory under its project directory. The encoding is
    /// injective over UTF-16 code units, so a name match is that session and
    /// no other.
    static func encodeSegment(_ raw: String) -> String {
        if raw == "." { return "~002E" }
        if raw == ".." { return "~002E~002E" }
        var out = ""
        for unit in raw.utf16 {
            if let scalar = Unicode.Scalar(unit), isSegmentSafe(scalar) {
                out.append(Character(scalar))
            } else {
                out += String(format: "~%04X", Int(unit))
            }
        }
        return out
    }

    private static func isSegmentSafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F: return true
        default: return false
        }
    }

    /// The directory holding the session's logs, found by its encoded id
    /// under whichever project directory holds it.
    static func sessionDirectory(of id: String) -> URL? {
        let name = encodeSegment(id)
        guard let projects = try? FileManager.default.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: nil) else { return nil }
        for project in projects {
            let candidate = project.appendingPathComponent(name, isDirectory: true)
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &directory), directory.boolValue else { continue }
            // A plain-text log names its session in its first line; where one
            // can be read, it has the last word over the directory name.
            if let log = plainLog(in: candidate), let owner = headerId(of: log), owner != id { continue }
            return candidate
        }
        return nil
    }

    private static func plainLog(in directory: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.pathExtension == "jsonl" }
    }

    private static func headerId(of log: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return nil }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: 64 * 1024)
        guard let newline = data.firstIndex(of: 10) else { return nil }
        let object = try? JSONSerialization.jsonObject(with: data[data.startIndex..<newline])
        return (object as? [String: Any])?["id"] as? String
    }

    // MARK: The workspace registry

    /// Whether the registry on disk — not the engine's memory of it — holds
    /// the session in its archive set.
    static func isArchivedOnDisk(_ id: String) throws -> Bool {
        let global = workspaceUnit.appendingPathComponent("global.json")
        if FileManager.default.fileExists(atPath: global.path) {
            let record = try readDocument(global)["record"] as? [String: Any]
            return (record?["archivedSessionIds"] as? [String])?.contains(id) ?? false
        }
        if FileManager.default.fileExists(atPath: legacyUnitFile.path) {
            let object = try readJSON(legacyUnitFile)
            let global = object?["global"] as? [String: Any]
            return (global?["archivedSessionIds"] as? [String])?.contains(id) ?? false
        }
        return false
    }

    /// Take a session out of the workspace registry on disk: the archive and
    /// pin sets of the global document, and the session list of the workspace
    /// record that owns it. The original bytes of every file rewritten are
    /// collected in `originals`, so a caller can put them back. Returns
    /// whether the files still name the session anywhere afterwards.
    @discardableResult
    static func stripFromRegistry(_ id: String, originals: inout [URL: Data]) throws -> Bool {
        let global = workspaceUnit.appendingPathComponent("global.json")
        if FileManager.default.fileExists(atPath: global.path) {
            var remains = false
            for file in registryFiles() {
                var document = try readDocument(file)
                guard var record = document["record"] as? [String: Any] else { throw Failure.malformedRegistry }
                if strip(id, from: &record) {
                    if originals[file] == nil { originals[file] = try Data(contentsOf: file) }
                    document["record"] = record
                    try writeDocument(document, to: file)
                }
                for key in ["archivedSessionIds", "pinnedSessionIds", "sessionIds"] where (record[key] as? [String])?.contains(id) == true {
                    remains = true
                }
            }
            return remains
        }
        if FileManager.default.fileExists(atPath: legacyUnitFile.path) {
            guard var object = try readJSON(legacyUnitFile) else { throw Failure.malformedRegistry }
            var changed = false
            var remains = false
            if var global = object["global"] as? [String: Any] {
                if strip(id, from: &global) { changed = true }
                object["global"] = global
                for key in ["archivedSessionIds", "pinnedSessionIds"] where (global[key] as? [String])?.contains(id) == true {
                    remains = true
                }
            }
            if var tables = object["tables"] as? [String: Any], var workspaces = tables["workspaces"] as? [String: Any] {
                for (key, value) in Array(workspaces) {
                    guard var record = value as? [String: Any] else { continue }
                    if strip(id, from: &record) { changed = true }
                    workspaces[key] = record
                    if (record["sessionIds"] as? [String])?.contains(id) == true { remains = true }
                }
                tables["workspaces"] = workspaces
                object["tables"] = tables
            }
            if changed {
                if originals[legacyUnitFile] == nil { originals[legacyUnitFile] = try Data(contentsOf: legacyUnitFile) }
                try writeJSON(object, to: legacyUnitFile)
            }
            return remains
        }
        return false
    }

    private static func registryFiles() -> [URL] {
        var files = [workspaceUnit.appendingPathComponent("global.json")]
        let records = workspaceUnit.appendingPathComponent("workspaces", isDirectory: true)
        if let names = try? FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil) {
            files += names.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return files
    }

    /// Remove the id from a registry record's session sets. Returns whether
    /// anything changed.
    private static func strip(_ id: String, from record: inout [String: Any]) -> Bool {
        var changed = false
        for key in ["archivedSessionIds", "pinnedSessionIds", "sessionIds"] {
            guard let array = record[key] as? [String] else { continue }
            let next = array.filter { $0 != id }
            if next.count != array.count { record[key] = next; changed = true }
        }
        return changed
    }

    // MARK: Stored documents (`dsh-storage-json`: `{"version": …, "record": …}`)

    private static func readDocument(_ file: URL) throws -> [String: Any] {
        guard let object = try readJSON(file), object["version"] is NSNumber, object["record"] is [String: Any] else {
            throw Failure.malformedRegistry
        }
        return object
    }

    private static func readJSON(_ file: URL) throws -> [String: Any]? {
        let data = try Data(contentsOf: file)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func writeDocument(_ object: [String: Any], to file: URL) throws {
        try writeJSON(object, to: file)
    }

    private static func writeJSON(_ object: [String: Any], to file: URL) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        try data.write(to: file, options: [.atomic])
    }

    // MARK: Deleting

    /// Delete one archived session: its log directory, its projection
    /// checkpoint and its registry entries. All or nothing — the directory
    /// and the checkpoint are first moved aside and the registry originals
    /// kept, so a failure anywhere puts everything back before the error is
    /// reported; the moved files are destroyed only once nothing can fail.
    static func deleteArchivedSessionFiles(of id: String) throws {
        guard try isArchivedOnDisk(id) else { throw Failure.notArchived }
        let files = FileManager.default
        let staging = trash.appendingPathComponent(id, isDirectory: true)
        try? files.removeItem(at: staging)
        var moved: [(from: URL, to: URL)] = []
        var originals: [URL: Data] = [:]
        do {
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            if let directory = sessionDirectory(of: id) {
                let target = staging.appendingPathComponent("session", isDirectory: true)
                try files.moveItem(at: directory, to: target)
                moved.append((from: directory, to: target))
            }
            let checkpoint = projectionCheckpoint(of: id)
            if files.fileExists(atPath: checkpoint.path) {
                let target = staging.appendingPathComponent("checkpoint.json")
                try files.moveItem(at: checkpoint, to: target)
                moved.append((from: checkpoint, to: target))
            }
            if try stripFromRegistry(id, originals: &originals) { throw Failure.malformedRegistry }
        } catch {
            for (file, data) in originals { try? data.write(to: file, options: [.atomic]) }
            for entry in moved.reversed() { try? files.moveItem(at: entry.to, to: entry.from) }
            try? files.removeItem(at: staging)
            throw error
        }
        noteDeleted(id)
        try? files.removeItem(at: staging)
    }

    /// At launch, before the engine starts: finish the deletions the running
    /// engine's registry writes may have undone, and forget an id once the
    /// files no longer name its session.
    static func applyPendingCleanups() {
        try? FileManager.default.removeItem(at: trash)
        let ids = pending()
        guard !ids.isEmpty else { return }
        var remaining: [String] = []
        for id in ids {
            try? FileManager.default.removeItem(at: draftFile(of: id))
            if let directory = sessionDirectory(of: id) { try? FileManager.default.removeItem(at: directory) }
            let checkpoint = projectionCheckpoint(of: id)
            if FileManager.default.fileExists(atPath: checkpoint.path) { try? FileManager.default.removeItem(at: checkpoint) }
            var originals: [URL: Data] = [:]
            let referenced = (try? stripFromRegistry(id, originals: &originals)) ?? true
            if referenced || sessionDirectory(of: id) != nil { remaining.append(id) }
        }
        writePending(remaining)
    }

    // MARK: The deleted ids

    private static func noteDeleted(_ id: String) {
        var ids = pending()
        guard !ids.contains(id) else { return }
        ids.append(id)
        writePending(ids)
    }

    private static func pending() -> [String] {
        guard let data = try? Data(contentsOf: pendingFile),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return ids
    }

    private static func writePending(_ ids: [String]) {
        if ids.isEmpty {
            try? FileManager.default.removeItem(at: pendingFile)
            return
        }
        guard let data = try? JSONEncoder().encode(ids) else { return }
        try? data.write(to: pendingFile, options: [.atomic])
    }
}

extension AppModel {
    /// Delete an archived conversation for good, from the archived page. The
    /// engine offers no such operation, so the deletion is done on its files
    /// (`SessionDeletion`); the list is then read again, which no longer
    /// finds the session in them.
    func deleteArchivedSession(_ id: String) async {
        guard isArchived(id), let summary = sessions[id], !summary.running else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                try SessionDeletion.deleteArchivedSessionFiles(of: id)
            }.value
        } catch {
            showToast(String(localized: "删除失败，数据未作改动"), tone: .warning)
            return
        }
        DraftStore.shared.write(nil, for: id)
        showToast(String(localized: "已删除会话"), tone: .success)
        await refreshSessions()
    }
}
