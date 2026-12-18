//
//  ExternalURL.swift
//  Pondping
//

import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Opens a URL in whichever app handles it, from outside a view (#13): a
/// notification's view action has no `openURL` environment to use.
enum ExternalURL {
    static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url) // tap-rule: the wrapper; each caller carries its own reason
        #else
        UIApplication.shared.open(url) // tap-rule: the wrapper; each caller carries its own reason
        #endif
    }
}
