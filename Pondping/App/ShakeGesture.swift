//
//  ShakeGesture.swift
//  Pondping
//

import Foundation
#if os(iOS)
import UIKit
#endif

/// Shake to undo a delete (#42), Eric's ask on top of the banner.
///
/// **Why not the system's shake-to-undo.** UIKit offers it through the first
/// responder's `undoManager`, and a SwiftUI list has no first responder, so
/// a delete registered with SwiftUI's `\.undoManager` drew nothing when the
/// simulator was shaken (`notifyutil -p com.apple.UIKit.SimulatorShake`).
/// The window still gets the motion event, so it's caught here and
/// `UndoBanner` asks the system's own question, "Undo Delete Message".
/// On iOS the delete isn't registered with the undo manager at all
/// (`MessageDeleter.menuUndoManager`), so the two can never both ask.
nonisolated enum ShakeGesture {
    static let notification = Notification.Name("ca.pickysysadmin.Pondping.deviceDidShake")
}

#if os(iOS)
extension UIWindow {
    /// Every window, sheets included, so a shake works wherever the reader
    /// is. `super` first: a text field's own Undo Typing still works.
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        if motion == .motionShake {
            NotificationCenter.default.post(name: ShakeGesture.notification, object: self)
        }
    }
}
#endif
