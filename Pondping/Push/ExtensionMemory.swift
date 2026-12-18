//
//  ExtensionMemory.swift
//  Pondping
//

import Foundation
import os

/// The Notification Service Extension's memory, measured at each step of a
/// push and kept for the app to show (#24).
///
/// iOS ends an extension that goes past about 24 MB, silently: the reader
/// just gets the relay's generic text. #17 logged the footprint with
/// `os.Logger`, but the line never showed up in a device's log archive, so a
/// release build couldn't be checked without a debugger, and a debugger adds
/// its own overhead. The report goes to the App Group suite instead, where the
/// app reads it back (Settings → About) and `devicectl device copy from
/// --domain-type appGroupDataContainer` can fetch it over USB.
///
/// Only sizes, step names and the outcome are kept, never anything about the
/// message.
nonisolated struct ExtensionMemoryReport: Codable, Sendable, Equatable {

    struct Step: Codable, Sendable, Equatable {
        var name: String
        /// `phys_footprint` after the step, in bytes.
        var footprint: UInt64
    }

    var date: Date
    var steps: [Step]
    /// The process's peak footprint, which is what jetsam compares to the
    /// limit. It catches a spike between two steps.
    var peak: UInt64
    var outcome: String

    static let key = "ca.pickysysadmin.Pondping.diagnostics.extensionMemory"

    /// The last report the extension wrote, if any.
    static func load(from storage: any SettingsStoring) -> ExtensionMemoryReport? {
        guard let json = storage.string(forKey: key), let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ExtensionMemoryReport.self, from: data)
    }

    func save(to storage: any SettingsStoring) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        storage.setString(String(decoding: data, as: UTF8.self), forKey: Self.key)
    }

    /// "12.3 MB", the way Settings and the log show a size.
    static func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}

/// Collects one push's steps. The extension's work runs on a task while the
/// timeout comes from another thread, so the steps are behind a lock.
nonisolated final class MemoryProbe: Sendable {

    private static let logger = Logger(subsystem: "ca.pickysysadmin.Pondping.NotificationService", category: "memory")

    private let steps = OSAllocatedUnfairLock<[ExtensionMemoryReport.Step]>(initialState: [])

    init() {}

    func mark(_ name: String) {
        guard let (current, _) = MemoryFootprint.read() else { return }
        steps.withLock { $0.append(.init(name: name, footprint: current)) }
    }

    /// Marks the last step and returns the report. Also logged, for a Mac
    /// where `log stream` reaches the extension.
    func finish(outcome: String) -> ExtensionMemoryReport? {
        mark("done")
        guard let (_, peak) = MemoryFootprint.read() else { return nil }
        let report = ExtensionMemoryReport(date: .now, steps: steps.withLock { $0 }, peak: peak, outcome: outcome)
        let last = report.steps.last?.footprint ?? 0
        // log-rule: memory figures in megabytes.
        Self.logger.notice("Footprint \(ExtensionMemoryReport.megabytes(last), privacy: .public), peak \(ExtensionMemoryReport.megabytes(peak), privacy: .public)")
        return report
    }
}

/// The process's memory as jetsam counts it (#17).
nonisolated enum MemoryFootprint {

    /// The footprint now and at its peak, in bytes.
    static func read() -> (current: UInt64, peak: UInt64)? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (info.phys_footprint, UInt64(max(info.ledger_phys_footprint_peak, 0)))
    }
}
