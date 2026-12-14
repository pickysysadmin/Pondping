// Prints a running app's accessibility tree: role/subrole, identifier, title,
// description, value and actions, and flags any element whose AXParent isn't
// the element that lists it as a child, which is what trapped VoiceOver in
// the Mac's message list (#22).
//
//   swiftc -O scripts/accessibility/ax-tree.swift -o /tmp/ax-tree
//   /tmp/ax-tree $(pgrep -x Pondping) [filter]
//
// The terminal needs the Accessibility permission.
import ApplicationServices
import AppKit

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func str(_ e: AXUIElement, _ name: String) -> String {
    guard let v = attr(e, name) else { return "" }
    if let s = v as? String { return s }
    return "\(v)"
}
func actions(_ e: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(e, &names) == .success, let a = names as? [String] else { return [] }
    return a
}
let filter = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ""
func dump(_ e: AXUIElement, _ depth: Int, parent: AXUIElement?) {
    if depth > 40 { return }
    let role = str(e, kAXRoleAttribute)
    let sub = str(e, kAXSubroleAttribute)
    let id = str(e, "AXIdentifier")
    let title = str(e, kAXTitleAttribute)
    let desc = str(e, kAXDescriptionAttribute)
    let value = str(e, kAXValueAttribute)
    var mismatch = ""
    if let p = parent, let ep = attr(e, kAXParentAttribute) {
        if !CFEqual(ep, p) { mismatch = " !PARENT-MISMATCH(parent=\(str(ep as! AXUIElement, kAXRoleAttribute)) \(str(ep as! AXUIElement, "AXIdentifier")))" }
    }
    let line = String(repeating: "  ", count: depth) + "\(role)/\(sub) id=\(id) t=\(title.prefix(40)) d=\(desc.prefix(60)) v=\(value.prefix(30)) acts=\(actions(e).joined(separator: ","))\(mismatch)"
    if filter.isEmpty || line.contains(filter) || !mismatch.isEmpty { print(line) }
    let kids = (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    for k in kids { dump(k, depth + 1, parent: e) }
}
let pid = pid_t(CommandLine.arguments[1])!
let app = AXUIElementCreateApplication(pid)
for w in (attr(app, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { dump(w, 0, parent: app) }
