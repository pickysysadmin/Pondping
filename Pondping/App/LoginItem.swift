//
//  LoginItem.swift
//  Pondping
//

#if os(macOS)
import AppKit
import Observation
import ServiceManagement

/// What `LoginItem` needs from `SMAppService`, so a test can stand in for
/// the system's login items.
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

/// Settings' Open at Login toggle on the Mac (#21).
///
/// `SMAppService.mainApp` is the source of truth, not a stored preference: the
/// reader can also add or remove Pondping in System Settings ▸ General ▸ Login
/// Items, and a copy in `UserDefaults` would disagree with that list. So the
/// status is read again whenever Settings opens.
///
/// Off by default and only ever turned on by the reader. App Review rules
/// out opening at login without consent (guideline 2.4.5).
@MainActor
@Observable
final class LoginItem {

    /// On, or on but switched off in System Settings, which `register()`
    /// can't override: only the reader can allow it there.
    private(set) var isEnabled = false
    private(set) var requiresApproval = false
    /// Why the last change didn't take, in words for Settings' footer.
    private(set) var failure: String?

    private let service: any LoginItemService

    init(service: any LoginItemService = SMAppService.mainApp) {
        self.service = service
        refresh()
    }

    func refresh() {
        let status = service.status
        isEnabled = status == .enabled || status == .requiresApproval
        requiresApproval = status == .requiresApproval
    }

    func setEnabled(_ isOn: Bool) {
        do {
            if isOn {
                try service.register()
            } else {
                try service.unregister()
            }
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        refresh()
    }

    /// Whether loginwindow opened the app as a login item, from the launch's
    /// open-application Apple Event (`keyAELaunchedAsLogInItem` in its
    /// `keyAEPropData`).
    ///
    /// The event is the only sign: `SMAppService.mainApp` launches the app
    /// itself, with no arguments or environment of Pondping's choosing. The
    /// alternative, a launch agent that passes an argument, shows in Login
    /// Items as a background item rather than as Pondping.
    nonisolated static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
    }
}
#endif
