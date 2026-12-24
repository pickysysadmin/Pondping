//
//  HTTPActionSheetClickTests.swift
//  PondpingTests
//

#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import Pondping

/// Send Request and the second click of a double click, on the Mac (#129).
/// The clicks are posted inside the app, so nobody has to be at the machine.
/// `MessageFlowTests` does it with real ones, on a sheet that really arrives.
@Suite("Clicks on the http action's sheet")
struct HTTPActionSheetClickTests {

    // THREAT-MODEL I19
    @Test("A click as the sheet arrives doesn't send, even let go of later, and one after that does (#129)")
    func arrivingClicksDoNotSend() async throws {
        let request = try #require(HTTPActionRequest(
            NtfyAction(kind: .http, label: "Go", url: "https://pond.example/x")))
        var sent = 0
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 440, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HTTPActionSheet(request: request) { sent += 1 })
        window.orderFrontRegardless()
        defer { window.close() }
        let shown = ContinuousClock.now
        let ready = Duration.seconds(ArrivingClicksIgnored.arrival + NSEvent.doubleClickInterval)

        // Every height, since the button's place depends on the text above it.
        try await Task.sleep(until: shown + .milliseconds(150))
        for y in stride(from: 10.0, to: 390, by: 15) { post(.leftMouseDown, y, window); post(.leftMouseUp, y, window) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(sent == 0, "a click as the sheet arrives")

        try await Task.sleep(until: shown + ready + .seconds(1))
        var button: Double?
        for y in stride(from: 10.0, to: 390, by: 15) where button == nil {
            post(.leftMouseDown, y, window)
            post(.leftMouseUp, y, window)
            try await Task.sleep(for: .milliseconds(100))
            if sent > 0 { button = y }
        }
        // The control: without it, clicks that miss would pass the first half.
        let height = try #require(button, "a click on the settled sheet should send")

        // Pressed too early and let go of once clicks count.
        sent = 0
        window.contentView = NSHostingView(rootView: HTTPActionSheet(request: request) { sent += 1 })
        let again = ContinuousClock.now
        try await Task.sleep(until: again + .milliseconds(200))
        post(.leftMouseDown, height, window)
        try await Task.sleep(until: again + ready + .milliseconds(500))
        post(.leftMouseUp, height, window)
        try await Task.sleep(for: .milliseconds(200))
        #expect(sent == 0, "a press that began too early")
    }

    /// The guard is for clicks only: what VoiceOver and Switch Control do is a
    /// press through accessibility, which `disabled` would have refused.
    @Test("A press through accessibility sends while clicks are still ignored (#129)")
    func accessibilityPressIsNotHeldUp() async throws {
        let request = try #require(HTTPActionRequest(
            NtfyAction(kind: .http, label: "Go", url: "https://pond.example/x")))
        var sent = 0
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 440, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HTTPActionSheet(request: request) { sent += 1 })
        window.orderFrontRegardless()
        defer { window.close() }
        let shown = ContinuousClock.now

        try await Task.sleep(for: .milliseconds(150))
        let button = try #require(element("detail.action.confirm", under: window, depth: 0))
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        #expect(unsafeBitCast(button.method(for: press), to: Press.self)(button, press))
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent == 1)
        #expect(ContinuousClock.now - shown < .seconds(ArrivingClicksIgnored.arrival + NSEvent.doubleClickInterval),
                "too slow to say anything: clicks counted by now")
    }

    /// By selector: SwiftUI's elements answer these without declaring
    /// `NSAccessibilityProtocol`, so a cast to it finds nothing.
    private func element(_ identifier: String, under parent: NSObject, depth: Int) -> NSObject? {
        let name = #selector(NSAccessibilityProtocol.accessibilityIdentifier)
        let children = #selector(NSAccessibilityProtocol.accessibilityChildren)
        if parent.responds(to: name),
           parent.perform(name)?.takeUnretainedValue() as? String == identifier { return parent }
        guard depth < 40, parent.responds(to: children),
              let all = parent.perform(children)?.takeUnretainedValue() as? [Any]
        else { return nil }
        for case let child as NSObject in all {
            if let found = element(identifier, under: child, depth: depth + 1) { return found }
        }
        return nil
    }

    private func post(_ type: NSEvent.EventType, _ y: Double, _ window: NSWindow) {
        guard let event = NSEvent.mouseEvent(
            with: type, location: NSPoint(x: 220, y: y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
        else { return }
        NSApp.postEvent(event, atStart: false)
    }
}
#endif
