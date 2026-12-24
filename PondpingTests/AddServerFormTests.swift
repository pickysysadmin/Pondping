//
//  AddServerFormTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Which sign-in goes with which address in Add Server (#96).
@Suite("Add Server form")
struct AddServerFormTests {

    private func form(address: String) -> AddServerForm {
        var form = AddServerForm()
        form.address = address
        form.authChoice = .basic
        form.username = "eric"
        form.password = "secret"
        form.token = "tk_1"
        return form
    }

    @Test("F-0198467eaf: a pasted link to another origin clears the sign-in", arguments: [
        "ntfy://evil.example/t", "http://home.example/t", "https://home.example:8443/t",
    ])
    func f_0198467eaf_linkToAnotherServerClearsSignIn(link: String) throws {
        var form = form(address: "https://home.example")
        let pasted = try NtfyLink(parsing: link)
        form.use(pasted)
        #expect(form.address == pasted.server.string)
        #expect(form.auth == .none)
        #expect(form.username.isEmpty && form.password.isEmpty && form.token.isEmpty)
    }

    @Test("F-0198467eaf: a sign-in typed before any address isn't sent to a pasted one", arguments: ["", "not a host"])
    func f_0198467eaf_signInWithoutAnAddressIsCleared(address: String) throws {
        var form = form(address: address)
        form.use(try NtfyLink(parsing: "ntfy://evil.example/t"))
        #expect(form.auth == .none)
        #expect(form.password.isEmpty)
    }

    @Test("A pasted link to the same server keeps the sign-in", arguments: ["home.example", " HOME.example/ ", "https://home.example:443"])
    func linkToTheSameServerKeepsSignIn(address: String) throws {
        var form = form(address: address)
        form.use(try NtfyLink(parsing: "ntfy://home.example/t"))
        #expect(form.auth == .basic(username: "eric", password: "secret"))
        #expect(form.link?.topic == "t")
    }

    // THREAT-MODEL G5
    @Test("X-fbc5a0268c: a link's server is always spelled out, with the end of a long host (#121)")
    func x_fbc5a0268c_linkShowsWhereItGoes() throws {
        let host = "ntfy.example.com." + String(repeating: String(repeating: "w", count: 50) + ".", count: 3) + "evil.example"
        let opened = AddServerForm(link: try NtfyLink(parsing: "ntfy://\(host)/t"))
        #expect(opened.destination?.shown.hasSuffix("w.evil.example") == true)

        var pasted = AddServerForm()
        pasted.use(try NtfyLink(parsing: "ntfy://home.example:8080/t?secure=false"))
        #expect(pasted.destination?.shown == "http://home.example:8080")
        // The address the test goes to, not the link's.
        pasted.address = "ntf\u{443}.sh"
        #expect(pasted.destination?.shown == "xn--ntf-ffd.sh")
    }

    @Test("A typed address is spelled out only when the field might not show where it goes (#121)", arguments: [
        ("ntfy.example.com", nil), (" https://NTFY.example.com/ ", nil), ("http://ntfy.lan:8080", nil),
        ("", nil), ("not a host", nil), ("https://home.example:80000", nil),
        ("ntf\u{443}.sh", "xn--ntf-ffd.sh"),
        ("a-long-name-for-a-server.example.com", "a-long-name-for-a-server.example.com"),
    ] as [(String, String?)])
    func typedAddress(address: String, shown: String?) {
        var form = AddServerForm()
        form.address = address
        #expect(form.destination?.shown == shown)
    }
}
