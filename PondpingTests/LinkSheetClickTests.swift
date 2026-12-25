//
//  LinkSheetClickTests.swift
//  PondpingTests
//

#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import Pondping

/// Subscribe and Add Server, opened by a link in a message, and the second
/// click of the double click that opened it (#135). In a real sheet, because
/// most of the buttons are in its toolbar. The import step's Subscribe is here
/// too, for the double click on Add that brings it up (#138). The clicks are posted inside the
/// app, so nobody has to be at the machine; `LinkTests` does it with real ones.
@Suite("Clicks on the sheets a link opens")
struct LinkSheetClickTests {

    /// Every button there that adds something or contacts a server.
    enum Target: String, CaseIterable {
        case subscribe = "subscribe.submit"
        case add = "addServer.add"
        case test = "addServer.test"
        case importTopics = "importTopics.submit"
    }

    // THREAT-MODEL I22, I28
    @Test("A click as the sheet arrives does nothing, and one after that works (#135, #138 F-c1f9d2a2c7)", arguments: Target.allCases)
    func arrivingClicksDoNothing(_ target: Target) async throws {
        let environment = AppEnvironment(location: .inMemory, defaultsSuite: "ca.pickysysadmin.Pondping.linkSheetClickTests")
        var serverID: UUID?
        if target == .subscribe || target == .importTopics {
            serverID = try await environment.store.addServer(
                NtfyServerURL("https://pond.example"), authKind: .none, usesRelay: false).id
        }
        let address = target == .subscribe ? "ntfy://pond.example/reeds" : "ntfy://other.example/reeds"
        let link = try NtfyLink(parsing: address)

        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Color.clear
            .sheet(isPresented: .constant(true)) {
                Group {
                    switch target {
                    case .subscribe:
                        SubscribeView(initialServerID: serverID, link: link)
                    case .importTopics:
                        if let serverID {
                            // As Add Server shows it: already read, and ticked.
                            NavigationStack {
                                ImportTopicsView(serverID: serverID, preloaded: AccountImport(
                                    topics: [NtfyAccount.Entry(baseURL: "https://pond.example", topic: "reeds")],
                                    alreadyHere: 0, elsewhere: 0
                                )) {}
                            }
                        }
                    case .add, .test:
                        AddServerView(link: link)
                    }
                }
                .environment(environment)
            })
        window.orderFrontRegardless()
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }

        let (sheet, button) = try await arrived(target, in: window)
        let shown = ContinuousClock.now
        let ready = Duration.seconds(ArrivingClicksIgnored.arrival + NSEvent.doubleClickInterval)
        try click(button, in: sheet)
        try await Task.sleep(for: .milliseconds(300))
        #expect(ContinuousClock.now - shown < ready, "too slow to say anything: clicks counted by now")
        #expect(try await !hasRun(target, environment, sheet), "a click as the sheet arrives")

        // The control: without it, a click that misses would pass the above.
        try await Task.sleep(until: shown + ready + .seconds(1))
        try click(button, in: sheet)
        var ran = false
        for _ in 0..<30 where !ran {
            try await Task.sleep(for: .milliseconds(100))
            ran = try await hasRun(target, environment, sheet)
        }
        #expect(ran, "a click on the settled sheet should work")
    }

    /// The sheet and the button, as soon as the button is there and enabled.
    private func arrived(_ target: Target, in window: NSWindow) async throws -> (NSWindow, NSObject) {
        for _ in 0..<200 {
            if let sheet = window.attachedSheet,
               let button = HTTPActionSheetClickTests.element(target.rawValue, under: sheet),
               button.value(forKey: "accessibilityEnabled") as? Bool == true,
               try frame(of: button).width > 0 { return (sheet, button) }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Missing()
    }

    private struct Missing: Error {}

    private func frame(of button: NSObject) throws -> NSRect {
        try #require(button.value(forKey: "accessibilityFrame") as? NSRect)
    }

    private func hasRun(_ target: Target, _ environment: AppEnvironment, _ sheet: NSWindow) async throws -> Bool {
        switch target {
        case .subscribe, .importTopics: try await !environment.store.subscriptions().isEmpty
        case .add: try await !environment.store.servers().isEmpty
        case .test: HTTPActionSheetClickTests.element("addServer.connected", under: sheet) != nil
        }
    }

    private func click(_ button: NSObject, in sheet: NSWindow) throws {
        let frame = try frame(of: button)
        let point = sheet.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            NSApp.postEvent(event, atStart: false)
        }
    }
}
#endif
