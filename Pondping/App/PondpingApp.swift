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
/// protocols, never a `ModelContext`.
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

        #if os(macOS)
        // ⌘, and the Pondping ▸ Settings… menu item, both for free, so the
        // sidebar draws no gear on macOS (#5, as in Pondscroll). A second scene
        // doesn't inherit the `WindowGroup`'s environment, so it's handed over.
        Settings {
            SettingsView()
                .environment(environment)
                .frame(minWidth: 520, minHeight: 400)
        }
        #endif
    }
}
