//
//  RootView.swift
//  Pondping
//

import SwiftUI

/// A placeholder that proves the project builds and launches on iPhone, iPad
/// and Mac (#2).
///
/// #5 replaces it with the two-pane `NavigationSplitView` shell. The
/// `root.placeholder` identifier exists only so `LaunchTests` has something
/// to find, and goes away with this view.
struct RootView: View {
    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        ContentUnavailableView(
            AppInfo.name,
            systemImage: "bell.badge",
            description: Text("Notifications, read like a feed.")
        )
        .accessibilityIdentifier("root.placeholder")
        .task { await environment.seedUITestFixtureIfRequested() }
    }
}

/// Values the app shows about itself.
///
/// Kept apart from the view so the unit tests have a real piece of app code to
/// exercise before there are features (#2).
enum AppInfo {
    static let name = "Pondping"
}

#Preview {
    RootView()
        .environment(AppEnvironment(location: .inMemory))
}
