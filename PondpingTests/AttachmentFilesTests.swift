//
//  AttachmentFilesTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Where attachment files go, and the rules that keep a stored path inside
/// `Attachments/` (#10).
@Suite("Attachment files")
struct AttachmentFilesTests {

    let root: URL
    let files: AttachmentFiles
    let subscriptionID = UUID()

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "PondpingAttachmentFiles-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        files = AttachmentFiles(root: root)
    }

    private func scratchFile(_ text: String = "bytes") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "scratch-\(UUID().uuidString)")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func path(_ ntfyID: String, name: String = "a.png", type: String? = "image/png") -> String {
        AttachmentFiles.relativePath(for: MessageID(subscriptionID: subscriptionID, ntfyID: ntfyID), name: name, type: type)
    }

    // MARK: Paths

    // THREAT-MODEL I17
    @Test("A path is Attachments/<subscription>/<id>/<name>, keeping the publisher's name")
    func layout() {
        #expect(path("sPs71M8A2T", name: "backup.log") == "Attachments/\(subscriptionID.uuidString)/sPs71M8A2T/backup.log")
        #expect(path("a1", name: "Rapport été 2026.pdf").hasSuffix("/a1/Rapport été 2026.pdf"))
        #expect(path("a1", name: "snapshot", type: "image/png").hasSuffix("/a1/snapshot.png"),
                "a name with no extension gets the MIME type's")
    }

    @Test("The extension comes from the name, else the MIME type, else none")
    func extensions() {
        #expect(AttachmentFiles.fileExtension(name: "backup.LOG", type: "text/plain") == "log")
        #expect(AttachmentFiles.fileExtension(name: "snapshot", type: "image/jpeg") == "jpeg")
        #expect(AttachmentFiles.fileExtension(name: "snapshot", type: nil) == nil)
        #expect(AttachmentFiles.fileExtension(name: "report.p$d!f", type: nil) == "pdf", "odd characters are stripped")
    }

    // THREAT-MODEL I17
    @Test("A hostile ntfy id or name can't climb out of the folder")
    func hostileID() throws {
        for hostile in [
            path("../../../Library/Preferences/x"),
            path("a1", name: "../../Pondping.store"),
            path("a1", name: ".."),
            path("a1", name: "/etc/passwd"),
        ] {
            #expect(!hostile.contains(".."), "\(hostile)")
            #expect(!hostile.contains("//"), "\(hostile)")
            #expect(hostile.hasPrefix("Attachments/\(subscriptionID.uuidString)/"))
            #expect(files.url(for: hostile) != nil, "\(hostile)")
        }
        #expect(path("", name: "").hasSuffix("/message/attachment.png"))
        #expect(path("a1", name: ".hidden", type: nil).hasSuffix("/a1/hidden"))
    }

    // THREAT-MODEL I17
    @Test("Stored paths outside Attachments resolve to nothing", arguments: [
        "Attachments/../Pondping.store",
        "Library/Preferences/x.plist",
        "/etc/passwd",
        "Attachments//x",
        "Attachments",
        "Attachments/./x",
    ])
    func rejectsTraversal(stored: String) {
        #expect(files.url(for: stored) == nil)
    }

    // MARK: Writing

    // THREAT-MODEL I17
    @Test("Install moves the file into place, excluded from backup, replacing an earlier copy")
    func install() throws {
        let relative = path("a1")
        try files.install(try scratchFile("first"), at: relative)
        let installed = try files.install(try scratchFile("second"), at: relative)

        #expect(try String(contentsOf: installed, encoding: .utf8) == "second")
        #expect(files.existingFile(for: relative) == installed)
        let values = try installed.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        // The simulator doesn't keep data protection classes at all (the
        // attribute reads back nil), so this only means something on a device.
        #if os(iOS)
        // What install asks for, which the simulator can check.
        #expect(AttachmentFiles.protection?[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication)
        #endif
        #if os(iOS) && !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: installed.path(percentEncoded: false))
        #expect(attributes[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication)
        #endif
    }

    @Test("Removing deletes the file and its emptied folder, and ignores missing ones")
    func remove() throws {
        let relative = path("a1")
        let installed = try files.install(try scratchFile(), at: relative)
        files.remove([relative, path("never-downloaded")])

        #expect(!FileManager.default.fileExists(atPath: installed.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: installed.deletingLastPathComponent().path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: installed.deletingLastPathComponent().deletingLastPathComponent().path(percentEncoded: false)),
                "the subscription's folder goes too once it's empty")
        #expect(FileManager.default.fileExists(atPath: files.directory.path(percentEncoded: false)))
    }

    @Test("The orphan sweep keeps what the store points to and deletes the rest")
    func orphans() throws {
        let kept = path("kept")
        let orphan = path("orphan")
        try files.install(try scratchFile(), at: kept)
        try files.install(try scratchFile(), at: orphan)

        #expect(files.removeFiles(notIn: [kept]) == 1)
        #expect(files.existingFile(for: kept) != nil)
        #expect(files.existingFile(for: orphan) == nil)
        #expect(files.totalSize() > 0)
    }

    @Test("X-1eaebd1f08: install dates a file by when it landed, and the orphan walk leaves recent files (#82)")
    func x_1eaebd1f08_installDateAndCutoff() throws {
        // A download that began long ago: a move would keep this date.
        let scratch = try scratchFile()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: scratch.path(percentEncoded: false))
        let before = Date.now.addingTimeInterval(-1)
        let installed = try files.install(scratch, at: path("new"))
        let modified = try #require(try installed.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        #expect(modified >= before)

        let old = try files.install(try scratchFile(), at: path("old"))
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-3_600)], ofItemAtPath: old.path(percentEncoded: false))

        #expect(files.removeFiles(notIn: [], installedBefore: Date.now.addingTimeInterval(-60)) == 1)
        #expect(files.existingFile(for: path("new")) != nil, "installed after the cutoff: the extension may not have recorded it yet")
        #expect(files.existingFile(for: path("old")) == nil)
    }
}
