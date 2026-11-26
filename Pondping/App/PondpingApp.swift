//
//  PondpingApp.swift
//  Pondping
//

import SwiftUI

/// The app entry point.
///
/// Deliberately empty for now (#2). The `AppEnvironment` that owns the
/// `ModelContainer` arrives with persistence in #4, and the split-view shell
/// with #5. A `Settings` scene for ⌘, on macOS follows Pondscroll's pattern
/// once there is a settings view to show.
@main
struct PondpingApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 800)
        #endif
    }
}
