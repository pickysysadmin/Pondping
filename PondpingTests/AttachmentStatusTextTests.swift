//
//  AttachmentStatusTextTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The detail's status line keeps naming an external file's host after the
/// tap (#57), and reads as before for a file on the reader's own server.
@MainActor
@Suite("Attachment status text")
struct AttachmentStatusTextTests {

    private let now = TestDate.reference
    private let server = PushSample.server("https://ntfy.example.com")
    private let file = URL(filePath: "/tmp/abc.png")

    private func attachment(
        url: String,
        expires: Date? = TestDate.reference.addingTimeInterval(3_600)
    ) -> AttachmentSnapshot {
        AttachmentSnapshot(name: "abc.png", type: "image/png", size: 1_000, expires: expires, url: url, localPath: nil)
    }

    private var external: AttachmentSnapshot { attachment(url: "https://cdn.example/abc.png") }
    private var own: AttachmentSnapshot { attachment(url: "https://ntfy.example.com/file/abc.png") }

    private func text(_ state: AttachmentState, _ attachment: AttachmentSnapshot) -> String {
        AttachmentSection.statusText(
            for: state,
            attachment: attachment,
            origin: AttachmentSection.origin(of: attachment, server: server),
            now: now
        )
    }

    @Test("An external file names its host once downloaded")
    func externalDownloaded() {
        #expect(text(.local(file), external) == "Kept on this device. Downloaded from cdn.example.")
    }

    @Test("An external file keeps the expired-copy sentence and its host")
    func externalDownloadedAndExpired() {
        let expired = attachment(url: "https://cdn.example/abc.png", expires: now.addingTimeInterval(-60))
        #expect(text(.local(file), expired)
                == "Kept on this device. The server's copy has expired. Downloaded from cdn.example.")
    }

    @Test("An external file names its host while waiting for Wi-Fi")
    func externalWaitingForWiFi() {
        #expect(text(.waitingForWiFi, external) == "Waiting for Wi-Fi. Hosted on cdn.example.")
    }

    @Test("An external file names its host when the download failed")
    func externalFailed() {
        #expect(text(.failed("The server answered 404."), external) == "The server answered 404. Hosted on cdn.example.")
    }

    @Test("An external file still names its host before the tap")
    func externalAvailable() {
        #expect(text(.available(.external(host: "cdn.example")), external)
                == "Hosted on cdn.example. Downloading it sends a request to that host.")
    }

    @Test("F-1e24cda169: an aged-out external file names its host, and doesn't say the server has it (#98)")
    func f_1e24cda169_agedOut() {
        #expect(text(.available(.agedOut), external)
                == "Removed from this device by your attachment retention setting. Hosted on cdn.example. Downloading it sends a request to that host.")
        #expect(text(.available(.agedOut), own)
                == "Removed from this device by your attachment retention setting. The server still has it.")
        #expect(text(.available(nil), external) == "Not downloaded yet. Hosted on cdn.example.")
    }

    @Test("A file on the reader's own server reads as before")
    func ownServerUnchanged() {
        #expect(text(.local(file), own) == "Kept on this device.")
        #expect(text(.waitingForWiFi, own) == "Waiting for Wi-Fi.")
        #expect(text(.failed("The server answered 404."), own) == "The server answered 404.")
    }

    @Test("Without a known server nothing is named")
    func unknownServer() {
        #expect(AttachmentSection.origin(of: external, server: nil) == nil)
        #expect(AttachmentSection.statusText(for: .local(file), attachment: external, origin: nil, now: now)
                == "Kept on this device.")
    }
}
