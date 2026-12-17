//
//  AppSettingsTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// `AppSettings` (#9): defaults, persistence across a relaunch (a second
/// instance over the same storage), clamping, reset, and the keys #5 and #8
/// already wrote.
@Suite("App settings")
@MainActor
struct AppSettingsTests {

    @Test("A fresh install starts at the defaults")
    func defaults() {
        let settings = AppSettings(storage: InMemorySettingsStore())
        #expect(settings.listFontSize == 17)
        #expect(settings.listFontFamily == .system)
        #expect(settings.bodyFontSize == 17)
        #expect(settings.bodyFontFamily == .system)
        #expect(settings.theme == .automatic)
        #expect(settings.sidebarSort == .recentActivity)
        #expect(settings.hidesReadTopics == false)
        #expect(settings.messageOrder == .newestFirst)
        #expect(settings.marksReadOnOpen == true)
        #expect(settings.rendersMarkdown == true)
        #expect(settings.syncsReadState == true)
        #expect(settings.syncsDeletes == false, "a delete stays on the device unless the reader opts in (#42)")
        #expect(settings.isListTypographyDefault)
        #expect(settings.isBodyTypographyDefault)
    }

    @Test("Every setting survives a relaunch")
    func roundTrip() {
        let storage = InMemorySettingsStore()
        let first = AppSettings(storage: storage)
        first.listFontSize = 20
        first.listFontFamily = .serif
        first.bodyFontSize = 14
        first.bodyFontFamily = .monospaced
        first.theme = .dark
        first.sidebarSort = .name
        first.hidesReadTopics = true
        first.messageOrder = .oldestFirst
        first.marksReadOnOpen = false
        first.rendersMarkdown = false
        first.syncsReadState = false
        first.syncsDeletes = true

        let second = AppSettings(storage: storage)
        #expect(second.listFontSize == 20)
        #expect(second.listFontFamily == .serif)
        #expect(second.bodyFontSize == 14)
        #expect(second.bodyFontFamily == .monospaced)
        #expect(second.theme == .dark)
        #expect(second.sidebarSort == .name)
        #expect(second.hidesReadTopics == true)
        #expect(second.messageOrder == .oldestFirst)
        #expect(second.marksReadOnOpen == false)
        #expect(second.rendersMarkdown == false)
        #expect(second.syncsReadState == false)
        #expect(second.syncsDeletes == true)
    }

    @Test("The list and the body are separate settings")
    func listAndBodyAreIndependent() {
        let settings = AppSettings(storage: InMemorySettingsStore())
        settings.increaseListFontSize()
        settings.bodyFontFamily = .rounded
        #expect(settings.listFontSize == 18)
        #expect(settings.bodyFontSize == 17)
        #expect(settings.listFontFamily == .system)
        #expect(settings.listTypography == ListTypography(fontSize: 18, family: .system))
        #expect(settings.bodyTypography == ListTypography(fontSize: 17, family: .rounded))
    }

    @Test("Sizes are clamped on write and on read, and the step buttons stop at the ends")
    func clamping() {
        let storage = InMemorySettingsStore()
        let settings = AppSettings(storage: storage)
        settings.listFontSize = 99
        #expect(settings.listFontSize == AppSettings.fontSizeRange.upperBound)
        #expect(!settings.canIncreaseListFontSize)
        settings.bodyFontSize = 2
        #expect(settings.bodyFontSize == AppSettings.fontSizeRange.lowerBound)
        #expect(!settings.canDecreaseBodyFontSize)
        settings.decreaseBodyFontSize()
        #expect(settings.bodyFontSize == AppSettings.fontSizeRange.lowerBound)
        // The clamped value is what was stored.
        #expect(AppSettings(storage: storage).listFontSize == AppSettings.fontSizeRange.upperBound)

        let wide = InMemorySettingsStore(doubles: [AppSettings.Key.bodyFontSize: 64])
        #expect(AppSettings(storage: wide).bodyFontSize == AppSettings.fontSizeRange.upperBound)
    }

    @Test("Reset puts back only its own pair")
    func reset() {
        let settings = AppSettings(storage: InMemorySettingsStore())
        settings.listFontSize = 22
        settings.listFontFamily = .serif
        settings.bodyFontSize = 22
        settings.theme = .light
        settings.resetListTypography()
        #expect(settings.isListTypographyDefault)
        #expect(settings.bodyFontSize == 22)
        #expect(settings.theme == .light)
        settings.resetBodyTypography()
        #expect(settings.isBodyTypographyDefault)
    }

    @Test("Unknown stored values fall back to the defaults")
    func unknownValues() {
        let storage = InMemorySettingsStore(strings: [
            AppSettings.Key.sidebarSort: "byColour",
            AppSettings.Key.theme: "sepia",
            AppSettings.Key.listFontFamily: "comicSans",
            AppSettings.Key.messageOrder: "random",
        ])
        let settings = AppSettings(storage: storage)
        #expect(settings.sidebarSort == .recentActivity)
        #expect(settings.theme == .automatic)
        #expect(settings.listFontFamily == .system)
        #expect(settings.messageOrder == .newestFirst)
    }

    @Test("#5's and #8's keys are read unchanged")
    func earlierKeys() {
        let storage = InMemorySettingsStore(
            strings: [
                "ca.pickysysadmin.Pondping.sidebar.sort": "name",
                "ca.pickysysadmin.Pondping.messages.order": "oldestFirst",
            ],
            bools: ["ca.pickysysadmin.Pondping.sidebar.hidesRead": true]
        )
        let settings = AppSettings(storage: storage)
        #expect(settings.sidebarSort == .name)
        #expect(settings.hidesReadTopics == true)
        #expect(settings.messageOrder == .oldestFirst)
    }

    @Test("Themes map to the colour scheme preferredColorScheme wants")
    func themeColorScheme() {
        #expect(AppTheme.automatic.colorScheme == nil)
        #expect(AppTheme.light.colorScheme == .light)
        #expect(AppTheme.dark.colorScheme == .dark)
    }

    @Test("A server's settings row counts its topics and says when push is missing")
    func serverDetail() {
        let one = SidebarModel.ServerSection(id: .init(), host: "ntfy.sh", lacksInstantPush: true, topics: [])
        #expect(SettingsView.serverDetail(one) == "0 topics · No instant push")
    }

    @Test("The version rows degrade to a dash")
    func appVersion() {
        #expect(AppVersion.describeShort(info: ["CFBundleShortVersionString": "1.0"]) == "1.0")
        #expect(AppVersion.describeBuild(info: ["CFBundleVersion": "  "]) == "—")
        #expect(AppVersion.describeShort(info: nil) == "—")
    }

    @Test("The build date reads as an ISO date and 24-hour time in the reader's zone")
    func builtStamp() throws {
        let key = AppVersion.buildDateKey
        // A fixed offset, not a named zone, so a tz database change can't move it.
        let pacific = try #require(TimeZone(secondsFromGMT: -8 * 3600))
        let utc = try #require(TimeZone(identifier: "UTC"))
        let stamp = [key: "2026-12-17T03:02:09Z"]
        #expect(AppVersion.describeBuilt(info: stamp, timeZone: utc) == "2026-12-17 03:02")
        #expect(AppVersion.describeBuilt(info: stamp, timeZone: pacific) == "2026-12-16 19:02")
        #expect(AppVersion.describeBuilt(info: [key: "2026-12-16T13:05:00Z"], timeZone: utc) == "2026-12-16 13:05")
    }

    @Test("The build date degrades to a dash", arguments: [
        nil, [:], ["PondpingBuildDate": "  "], ["PondpingBuildDate": "yesterday"], ["PondpingBuildDate": 42],
    ] as [[String: any Sendable]?])
    func builtStampMissing(info: [String: any Sendable]?) {
        #expect(AppVersion.describeBuilt(info: info) == "—")
    }
}
