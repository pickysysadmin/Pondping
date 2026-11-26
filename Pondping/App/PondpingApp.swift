//
//  PondpingApp.swift
//  Pondping
//

import SwiftUI

/// The app entry point.
///
/// Builds the one `AppEnvironment`, which owns the `ModelContainer` (#4). It's
/// passed down through the SwiftUI environment rather than installing the
/// container with `.modelContainer`, because views read through the store
/// protocols, never a `ModelContext`. The split-view shell arrives with #5, and
/// a `Settings` scene for ⌘, on macOS follows Pondscroll's pattern once there is
/// a settings view to show.
@main
struct PondpingApp: App {
    @State private var environment = AppEnvironment()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(environment)
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 800)
        #endif
    }
}
