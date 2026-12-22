//
//  AddServerForm.swift
//  Pondping
//

import Foundation

/// What Add Server's fields hold (#96). Apart from the view so its rules can
/// be tested, and in one value so a test result can be tied to all of it.
nonisolated struct AddServerForm: Equatable, Sendable {

    enum AuthChoice: String, CaseIterable, Identifiable, Sendable {
        case none, basic, token
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: "None"
            case .basic: "Username & Password"
            case .token: "Access Token"
            }
        }
    }

    /// The topic link the form was opened with or had pasted into it.
    private(set) var link: NtfyLink?
    var address: String
    var authChoice = AuthChoice.none
    var username = ""
    var password = ""
    var token = ""

    init(link: NtfyLink? = nil) {
        self.link = link
        address = link?.server.string ?? ""
    }

    var auth: ServerAuthInput {
        switch authChoice {
        case .none: .none
        case .basic: .basic(username: username.trimmingCharacters(in: .whitespaces), password: password)
        case .token: .token(token.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    var isComplete: Bool {
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch authChoice {
        case .none: return true
        case .basic: return !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
        case .token: return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Takes a pasted link's server and topic (#14).
    ///
    /// A sign-in belongs to the address it was typed for, so a link to any
    /// other origin clears it (F-0198467eaf). Kept, the next test sent one
    /// server's password to whichever server the link named. The hidden
    /// fields are cleared too, since switching the picker brings them back.
    mutating func use(_ pasted: NtfyLink) {
        let current = try? NtfyServerURL(address)
        if current?.hasSameOrigin(as: pasted.server) != true {
            authChoice = .none
            username = ""
            password = ""
            token = ""
        }
        link = pasted
        address = pasted.server.string
    }
}
