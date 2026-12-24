//
//  AttachmentFiles.swift
//  Pondping
//

import Foundation
import UniformTypeIdentifiers

/// Where downloaded attachments live on disk (#10), and the only code that
/// creates or deletes them. The store keeps a path relative to `root`
/// (`Message.attachmentLocalPath`) and never touches files itself.
///
/// The layout is `Attachments/<subscription id>/<ntfy id>/<name>` under the
/// App Group container, so the Notification Service Extension (#12) writes to
/// the same place. The file keeps the publisher's name, because the share
/// sheet and Quick Look show it, and `sPs71M8A2T.png` means nothing to whoever
/// receives a shared `backup.log`. The folder per message keeps two messages
/// with the same file name apart.
///
/// Nonisolated and `Sendable`, so the extension and background work can use it
/// without the main actor.
nonisolated struct AttachmentFiles: Sendable {

    /// The folder relative paths resolve against: the App Group container in
    /// the app, a scratch folder in tests.
    let root: URL

    static let folderName = "Attachments"

    var directory: URL { root.appending(path: Self.folderName, directoryHint: .isDirectory) }

    /// The App Group container, or nil when the entitlement is missing, in
    /// which case nothing is downloaded rather than stored somewhere the
    /// extension can't see.
    static func appGroup() -> AttachmentFiles? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: PondpingSchema.appGroupIdentifier)
            .map(AttachmentFiles.init(root:))
    }

    // MARK: - Paths

    /// The relative path a message's attachment is stored at.
    ///
    /// The ntfy id and the name come from the server and the publisher, so
    /// both are reduced to characters that can't climb out of the folder. Real
    /// ids are 12 letters and digits and pass through unchanged. A name with no
    /// extension gets the MIME type's, because Quick Look goes by it.
    static func relativePath(for id: MessageID, name: String, type: String?) -> String {
        var folder = sanitized(id.ntfyID, limit: 64)
        if folder.isEmpty { folder = "message" }

        var file = safeFileName(name)
        if file.isEmpty { file = "attachment" }
        if (file as NSString).pathExtension.isEmpty, let ext = fileExtension(name: "", type: type) {
            file += "." + ext
        }
        return "\(folderName)/\(id.subscriptionID.uuidString)/\(folder)/\(file)"
    }

    /// The file for a stored path, or nil when the path isn't one this type
    /// would have written. A store row is only as trustworthy as the process
    /// that wrote it, so a path that tries to leave the folder resolves to
    /// nothing rather than to whatever it names.
    func url(for relativePath: String) -> URL? {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.first == Substring(Self.folderName),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else { return nil }
        return root.appending(path: relativePath, directoryHint: .notDirectory)
    }

    /// The file, when it's on disk.
    func existingFile(for relativePath: String?) -> URL? {
        guard let relativePath, let url = url(for: relativePath),
              FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        return url
    }

    // MARK: - Writing

    /// Moves a finished download into place, replacing any earlier copy.
    ///
    /// Each file is excluded from backup: it's a cache of something the
    /// reader can't get back from the server, but it's also a cache, and a
    /// backup of every attachment would grow without bound. And it gets
    /// `completeUntilFirstUserAuthentication`, so the extension can write while
    /// the device is locked (#12), which `complete` protection would refuse.
    @discardableResult
    func install(_ temporaryFile: URL, at relativePath: String) throws -> URL {
        guard let destination = url(for: relativePath) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let manager = FileManager.default
        let folder = destination.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: Self.protection)
        if manager.fileExists(atPath: destination.path(percentEncoded: false)) {
            try manager.removeItem(at: destination)
        }
        try manager.moveItem(at: temporaryFile, to: destination)
        // The modification date says when the file was installed, not when
        // its download began (a move keeps the old one), so the orphan sweep
        // can leave a file that arrived while it ran (#82, X-1eaebd1f08).
        var attributes = Self.protection ?? [:]
        attributes[.modificationDate] = Date.now
        try manager.setAttributes(attributes, ofItemAtPath: destination.path(percentEncoded: false))
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = destination
        try excluded.setResourceValues(values)
        return destination
    }

    /// Deletes stored paths. Missing files are fine: a path the store reported
    /// may never have finished downloading. The app uses `removeOffMain`.
    func remove(_ relativePaths: [String]) {
        for path in relativePaths {
            guard let url = url(for: path) else { continue }
            try? FileManager.default.removeItem(at: url)
            removeFolderIfEmpty(url.deletingLastPathComponent())
        }
    }

    /// `remove` off the main actor: a trim or prune after a flood can hand
    /// over thousands of files (#105, X-ff67ee3148).
    @concurrent
    func removeOffMain(_ relativePaths: [String]) async {
        remove(relativePaths)
    }

    /// The launch sweep, off the main actor for the same reason (#105,
    /// X-9f4dd122ec): `removeFiles(notIn:installedBefore:)`, then which of
    /// `kept` have no file.
    @concurrent
    func sweepOrphans(keeping kept: Set<String>, installedBefore cutoff: Date) async -> Set<String> {
        removeFiles(notIn: kept, installedBefore: cutoff)
        return kept.filter { existingFile(for: $0) == nil }
    }

    /// Deletes every file under `Attachments/` that no message points to, and
    /// returns how many went.
    ///
    /// Catches what the per-delete cleanup can't: a download whose store
    /// write failed, and a crash between a store write and its cleanup.
    ///
    /// - Parameter installedBefore: only files installed before this go
    ///   (#82, X-1eaebd1f08). The extension installs and records files
    ///   without telling the app, so a file it installed after `kept` was
    ///   read, or before but recorded after, looked like an orphan and went,
    ///   while its row kept the path. Nil checks no date, for tests and
    ///   callers that hold every writer off.
    @discardableResult
    func removeFiles(notIn kept: Set<String>, installedBefore cutoff: Date? = nil) -> Int {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else { return 0 }

        let rootPath = root.standardizedFileURL.path(percentEncoded: false)
        var removed = 0
        var folders: [URL] = []
        for case let url as URL in enumerator {
            let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            guard isFile else {
                folders.append(url)
                continue
            }
            let fullPath = url.standardizedFileURL.path(percentEncoded: false)
            guard fullPath.hasPrefix(rootPath) else { continue }
            let relative = String(fullPath.dropFirst(rootPath.count)).trimmingPrefix("/")
            if !kept.contains(String(relative)) {
                if let cutoff {
                    // A file whose date can't be read is left too: when in
                    // doubt, keep. The next launch looks again.
                    guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                          modified < cutoff else { continue }
                }
                try? manager.removeItem(at: url)
                removed += 1
            }
        }
        for folder in folders.reversed() { removeFolderIfEmpty(folder) }
        return removed
    }

    /// Everything under `Attachments/`, in bytes. It walks every file, so the
    /// app asks through `measureStorage`, off the main actor.
    func totalSize() -> Int64 {
        Self.allocatedSize(of: directory)
    }

    /// The room automatic downloads have left (#71): this folder's size, each
    /// topic's part of it (#126), and what the volume can give to something
    /// nonessential.
    ///
    /// `@concurrent` because it walks every file, which can be thousands
    /// after a flood: the app's sweep calls it from the main actor, and the
    /// walk mustn't hold up the UI.
    @concurrent
    func measureStorage() async -> AttachmentStorage {
        let sizes = folderSizes()
        return AttachmentStorage(usedBytes: sizes.total, availableBytes: availableCapacity(), usedByTopic: sizes.byTopic)
    }

    /// The total and each topic's part, in one walk: every file is read once,
    /// a topic folder at a time, so knowing the parts costs the extension
    /// nothing over knowing the total (#126).
    private func folderSizes() -> (total: Int64, byTopic: [UUID: Int64]) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return (0, [:]) }
        var total: Int64 = 0
        var byTopic: [UUID: Int64] = [:]
        for entry in entries {
            let isFolder = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let size = isFolder ? Self.allocatedSize(of: entry) : Self.allocatedSize(ofFile: entry)
            total = total > .max - size ? .max : total + size
            if isFolder, let id = UUID(uuidString: entry.lastPathComponent) { byTopic[id] = size }
        }
        return (total, byTopic)
    }

    /// The opportunistic capacity, which leaves room the system keeps for
    /// what the reader asked for (Apple's guidance for nonessential files).
    /// Asked of the nearest folder that exists, since a path that doesn't
    /// answers nothing, and `Attachments/` isn't made until the first file.
    /// Nil when the volume doesn't say.
    func availableCapacity() -> Int64? {
        let key = URLResourceKey.volumeAvailableCapacityForOpportunisticUsageKey
        var folder = directory.standardizedFileURL
        while true {
            if let capacity = try? folder.resourceValues(forKeys: [key]).volumeAvailableCapacityForOpportunisticUsage {
                return capacity
            }
            let parent = folder.deletingLastPathComponent()
            if parent.path(percentEncoded: false) == folder.path(percentEncoded: false) { return nil }
            folder = parent
        }
    }

    /// The size of each subscription's folder, for Settings' usage by topic
    /// (#11). Keyed by the folder name, which `relativePath` makes the
    /// subscription id. A folder that isn't a UUID is left out.
    /// `@concurrent` like `measureStorage` (#105, X-9f4dd122ec).
    @concurrent
    func sizeBySubscription() async -> [UUID: Int64] {
        folderSizes().byTopic
    }

    // MARK: - Helpers

    /// One file's allocated size, or 0 when it can't be read.
    static func allocatedSize(ofFile file: URL) -> Int64 {
        Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }

    private static func allocatedSize(of folder: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        // A pool per file, around `nextObject()` too: the enumerator's URLs
        // are autoreleased, and the extension walks this folder (#71) with a
        // memory limit of about 24 MB and thousands of files after a flood.
        var isDone = false
        while !isDone {
            autoreleasepool {
                guard let url = enumerator.nextObject() as? URL else {
                    isDone = true
                    return
                }
                let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
                if values?.isRegularFile == true {
                    let size = Int64(values?.totalFileAllocatedSize ?? 0)
                    total = total > .max - size ? .max : total + size
                }
            }
        }
        return total
    }

    /// Removes the folder if it's empty, then its parent, up to but not
    /// including `Attachments/`.
    ///
    /// `rmdir` refuses a folder with anything in it, so nothing is listed. The
    /// topic's folder has one entry per message, and listing it again for
    /// every file deleted made a trim quadratic (#105, X-ff67ee3148). It also
    /// can't take a file the extension installs in between.
    private func removeFolderIfEmpty(_ folder: URL) {
        var folder = folder.standardizedFileURL
        let top = directory.standardizedFileURL.path(percentEncoded: false)
        while folder.path(percentEncoded: false).hasPrefix(top),
              folder.path(percentEncoded: false).count > top.count,
              rmdir(folder.path(percentEncoded: false)) == 0 {
            folder = folder.deletingLastPathComponent()
        }
    }

    /// File protection exists on iOS and iPadOS. On the Mac, FileVault covers
    /// the whole disk and the attribute does nothing. Not private, so a test
    /// can check it on the simulator, which drops protection classes from the
    /// files themselves (#45, THREAT-MODEL I17).
    static var protection: [FileAttributeKey: Any]? {
        #if os(iOS)
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        nil
        #endif
    }

    /// The name's own extension when it has a sensible one, else the MIME
    /// type's preferred one, else none.
    static func fileExtension(name: String, type: String?) -> String? {
        let fromName = sanitized((name as NSString).pathExtension, limit: 10).lowercased()
        if !fromName.isEmpty { return fromName }
        if let type, let preferred = UTType(mimeType: type)?.preferredFilenameExtension {
            let clean = sanitized(preferred, limit: 10)
            return clean.isEmpty ? nil : clean
        }
        return nil
    }

    /// Letters (any script), digits, spaces, `-`, `_` and `.`, with no
    /// leading dot, so the result is never `.`, `..` or a hidden file.
    ///
    /// Leading dots and spaces go together, one scalar at a time (#101,
    /// F-e98e4e1928). Dots first and spaces after turned `! ..` into `..`,
    /// which `url(for:)` refuses, so a publisher could make every install
    /// fail. And a dot with a combining mark is one `Character` that isn't
    /// ".", but the file system still sees a name that starts with a dot.
    ///
    /// **Every name this returns can be installed** (#126, X-f55c727aee). A
    /// publisher who found one that couldn't made each replayed push download
    /// the file again. Measured on macOS 27.3, two things are refused: more
    /// than 255 UTF-16 units, and 32 or more combining marks in a row. Both
    /// count the name decomposed, as it's written: 86 Hangul syllables, three
    /// units each, are too many, and so is "é" with 31 more accents. So the
    /// name is decomposed here, a run of marks is cut at
    /// `maxMarksInARow`, and the length is limited in UTF-8 bytes, which is
    /// never fewer than the units.
    private static func safeFileName(_ name: String) -> String {
        let allowed = name.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || " -_.".unicodeScalars.contains(scalar)
        }
        let decomposed = String(String.UnicodeScalarView(allowed)).decomposedStringWithCanonicalMapping

        var kept = String.UnicodeScalarView()
        var marks = 0
        for scalar in decomposed.unicodeScalars {
            let isMark = scalar.properties.canonicalCombiningClass != .notReordered
            marks = isMark ? marks + 1 : 0
            guard marks <= maxMarksInARow else { continue }
            // A leading mark has no letter to sit on, and would swallow the
            // "/" before it when the path is split.
            if kept.isEmpty, scalar == "." || scalar == " " || isMark || isMarkCategory(scalar) { continue }
            kept.append(scalar)
        }
        let result = String(kept).trimmingCharacters(in: .whitespaces)
        if result.count <= maxNameCharacters, result.utf8.count <= maxNameBytes { return result }

        // Keep the extension when shortening a long name.
        let ext = prefix(of: (result as NSString).pathExtension, characters: 9, bytes: maxExtensionBytes)
        let suffix = ext.isEmpty ? "" : "." + ext
        var stem = prefix(
            of: (result as NSString).deletingPathExtension,
            characters: maxNameCharacters - 10,
            bytes: maxNameBytes - suffix.utf8.count
        )
        // Never a bare ".png", which is a hidden file.
        if stem.isEmpty { stem = "attachment" }
        return stem + suffix
    }

    /// As many whole characters as fit both limits. A character too big by
    /// itself (Hangul jamo join into one without end) is cut between scalars
    /// rather than losing the name.
    private static func prefix(of text: String, characters: Int, bytes: Int) -> String {
        var result = ""
        var used = 0
        for character in text.prefix(characters) {
            let size = String(character).utf8.count
            if used + size > bytes {
                if result.isEmpty {
                    var scalars = String.UnicodeScalarView()
                    for scalar in character.unicodeScalars {
                        used += UTF8.width(scalar)
                        guard used <= bytes else { break }
                        scalars.append(scalar)
                    }
                    return String(scalars)
                }
                break
            }
            used += size
            result.append(character)
        }
        return result
    }

    private static func isMarkCategory(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    /// Far above what writing uses, and half what the file system refuses.
    private static let maxMarksInARow = 16
    private static let maxNameCharacters = 120
    /// Under the 255 the file system takes, leaving room for the extension
    /// added from the MIME type and for what a share or a copy appends.
    private static let maxNameBytes = 200
    private static let maxExtensionBytes = 40

    private static func sanitized(_ text: String, limit: Int) -> String {
        let allowed = text.unicodeScalars.filter { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
        }
        return String(String.UnicodeScalarView(allowed.prefix(limit)))
    }
}
