//
//  AttachmentMarkdownTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Long messages that arrive as a text file are drawn as markdown (#147).
/// See `docs/notes/91-markdown-attachments.md`.
@Suite("Markdown attachments (#147)")
struct AttachmentMarkdownTests {

    private func isMarkdown(
        name: String = "38dd7d96.txt",
        type: String? = "text/plain; charset=utf-8",
        body: String? = nil,
        messageIsMarkdown: Bool = true
    ) -> Bool {
        let attachment = AttachmentSnapshot(
            name: name, type: type, size: 13_000, expires: nil, url: "https://ntfy.example/file/m1.txt", localPath: name
        )
        let message = MessageSnapshot(
            id: MessageID(subscriptionID: UUID(), ntfyID: "m1"),
            sequenceID: "m1", time: TestDate.reference, title: nil, body: body ?? "You received a file: \(name)",
            isMarkdown: messageIsMarkdown, priority: 3, tags: [], click: nil, icon: nil,
            actions: [], isRead: false, readAt: nil, attachment: attachment
        )
        return AttachmentMarkdown.isMarkdown(message, attachment, file: URL(filePath: "/tmp/\(name)"))
    }

    private func file(_ data: Data) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "markdown-\(UUID().uuidString).txt")
        try data.write(to: url)
        return url
    }

    @Test("A text file that is the message is markdown when the message is")
    func fileIsTheMessage() {
        #expect(isMarkdown())
        #expect(isMarkdown(body: ""))
        #expect(isMarkdown(type: nil))
        #expect(!isMarkdown(messageIsMarkdown: false))
    }

    @Test("A text file next to a markdown message keeps its own characters")
    func fileBesideAMessage() {
        #expect(!isMarkdown(name: "build.log", body: "**Build failed.** The log is attached."))
    }

    @Test("A file that says it's markdown is, whatever the message is")
    func fileSaysSo() {
        #expect(isMarkdown(name: "notes.md", body: "Notes", messageIsMarkdown: false))
        #expect(isMarkdown(name: "notes.MARKDOWN", body: "Notes", messageIsMarkdown: false))
        #expect(isMarkdown(name: "notes", type: "Text/Markdown; charset=utf-8", body: "Notes", messageIsMarkdown: false))
    }

    @Test("Nothing but text counts: an image, a page or a PDF opens in Quick Look")
    func otherTypes() {
        for (name, type) in [("a.png", "image/png"), ("a.html", "text/html"), ("a.pdf", "application/pdf"), ("a.pdf", nil)] {
            #expect(!isMarkdown(name: name, type: type), "\(name)")
        }
    }

    /// Apprise 2.4.0 writes `title\nbody`, with only the body escaped.
    @Test("A ChangeDetection alert Apprise sent as a file reads without its backslashes, and links")
    func appriseFile() async throws {
        let url = try file(Data(##"""
        ChangeDetection.io Notification - https://www.example.com/rev-1x/support#Bios
        https://www\.example\.com/rev\-1x/support\#Bios had a change\.
        \-\-\-
        \(changed\)          3\. Fix \[CVE\-2026\-1\] Remote Code Execution
        \(into\)          3\. Fix \[CVE\-2026\-2\] Remote Code Execution
        """##.utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let blocks = try #require(await AttachmentMarkdown.blocks(of: url))
        #expect(MarkdownDocument.plainText(blocks) == """
        ChangeDetection.io Notification - https://www.example.com/rev-1x/support#Bios
        https://www.example.com/rev-1x/support#Bios had a change.
        ---
        (changed)          3. Fix [CVE-2026-1] Remote Code Execution
        (into)          3. Fix [CVE-2026-2] Remote Code Execution
        """)
        guard case .aligned(let text) = blocks.first else {
            Issue.record("the columns should line up, as in a body"); return
        }
        #expect(PlainText.links(in: text).map(\.url.absoluteString) == [
            "https://www.example.com/rev-1x/support#Bios", "https://www.example.com/rev-1x/support#Bios",
        ])
    }

    // THREAT-MODEL I18d
    @Test("A file over the limit isn't parsed, one at it is, and both keep a body's limits")
    func sizeLimit() async throws {
        let atLimit = try file(Data(repeating: UInt8(ascii: "a"), count: AttachmentMarkdown.maxBytes))
        let over = try file(Data(repeating: UInt8(ascii: "a"), count: AttachmentMarkdown.maxBytes + 1))
        let deep = try file(Data((String(repeating: ">", count: 1_000) + " word").utf8))
        defer { for url in [atLimit, over, deep] { try? FileManager.default.removeItem(at: url) } }
        // Compared first, so a failure doesn't print 64 KB.
        let parsed = await AttachmentMarkdown.blocks(of: atLimit) != nil
        #expect(parsed)
        let refused = await AttachmentMarkdown.blocks(of: over) == nil
        #expect(refused)
        guard case .paragraph = await AttachmentMarkdown.blocks(of: deep)?.first else {
            Issue.record("quotes nested past the limit should be plain text"); return
        }
        #expect(AttachmentMarkdown.maxBytes == 64 << 10)
    }

    @Test("A missing file, or one that isn't UTF-8, is left to Quick Look")
    func unreadable() async throws {
        #expect(await AttachmentMarkdown.blocks(of: URL(filePath: "/tmp/\(UUID().uuidString)")) == nil)
        let latin1 = try file(Data([0x63, 0x61, 0x66, 0xE9]))
        defer { try? FileManager.default.removeItem(at: latin1) }
        #expect(await AttachmentMarkdown.blocks(of: latin1) == nil)
    }
}
