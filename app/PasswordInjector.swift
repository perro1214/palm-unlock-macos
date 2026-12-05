import ApplicationServices
import CoreGraphics
import Foundation
import Security

enum InjectResult {
    case injected
    case notLocked
    case noAccessibilityPermission
    case focusNotTrustedLoginWindow(String)
    case fieldNotEmpty
    case eventPostFailed
}

struct PasswordInputStatus: Equatable {
    let isReady: Bool
    let reason: String
}

final class PasswordInjector {
    private static let loginWindowRequirement: SecRequirement? = {
        var req: SecRequirement?
        let expr = "anchor apple and identifier \"com.apple.loginwindow\"" as CFString
        guard SecRequirementCreateWithString(expr, [], &req) == errSecSuccess else {
            return nil
        }
        return req
    }()

    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    private static func isTrustedLoginWindow(pid: pid_t) -> Bool {
        guard pid > 0, let req = loginWindowRequirement else { return false }
        var code: SecCode?
        let attrs = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess,
              let guest = code else {
            return false
        }
        return SecCodeCheckValidity(guest, [], req) == errSecSuccess
    }

    private static func copyFocusedElement() -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.5)

        var obj: CFTypeRef?
        var st = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &obj)
        if st != .success {
            var appObj: CFTypeRef?
            let appSt = AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &appObj)
            if appSt == .success, let appRef = appObj, CFGetTypeID(appRef) == AXUIElementGetTypeID() {
                let appEl = unsafeDowncast(appRef, to: AXUIElement.self)
                AXUIElementSetMessagingTimeout(appEl, 0.5)
                st = AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &obj)
            }
        }
        guard st == .success, let ref = obj, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        let el = unsafeDowncast(ref, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(el, 0.5)
        return el
    }

    private static func copyStringAttr(_ attr: String, from el: AXUIElement) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
        return val as? String
    }

    private static func copyIntAttr(_ attr: String, from el: AXUIElement) -> Int? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
        return (val as? NSNumber)?.intValue
    }

    private static func copyBoolAttr(_ attr: String, from el: AXUIElement) -> Bool? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
        return (val as? NSNumber)?.boolValue
    }

    private static func isSecureTextField(_ el: AXUIElement) -> Bool {
        let role = copyStringAttr(kAXRoleAttribute, from: el) ?? ""
        let subrole = copyStringAttr(kAXSubroleAttribute, from: el) ?? ""
        return (subrole == kAXSecureTextFieldSubrole) || (role == kAXSecureTextFieldSubrole)
    }

    /// Bounded BFS inside an already-verified Apple loginwindow AX tree to locate its password field.
    private static func findSecureFieldInTrustedLoginWindow(root: AXUIElement, expectedPid: pid_t) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        let maxNodes = 120
        let maxDepth = 8

        while !queue.isEmpty && visited < maxNodes {
            let (node, depth) = queue.removeFirst()
            visited += 1

            var pid: pid_t = 0
            AXUIElementGetPid(node, &pid)
            if pid != expectedPid { continue }

            if isSecureTextField(node) {
                if let enabled = copyBoolAttr(kAXEnabledAttribute, from: node), !enabled {
                    continue
                }
                return node
            }

            if depth >= maxDepth { continue }
            var childrenObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenObj) == .success,
               let children = childrenObj as? [AXUIElement] {
                for ch in children {
                    AXUIElementSetMessagingTimeout(ch, 0.3)
                    queue.append((ch, depth + 1))
                }
            }
        }
        return nil
    }

    /// If focus is on an Apple loginwindow window/container (not yet the password field),
    /// ask loginwindow's secure text field to take focus.
    private static func tryFocusLoginWindowSecureField() -> Bool {
        guard LockScreenMonitor.querySessionIsLocked(),
              let el = copyFocusedElement() else {
            return false
        }
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        guard isTrustedLoginWindow(pid: pid) else { return false }

        if let secureEl = findSecureFieldInTrustedLoginWindow(root: el, expectedPid: pid) {
            AXUIElementSetAttributeValue(secureEl, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return true
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.4)
        if let secureEl = findSecureFieldInTrustedLoginWindow(root: appEl, expectedPid: pid) {
            AXUIElementSetAttributeValue(secureEl, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return true
        }
        return false
    }

    private static func makeCleanEventSource() -> CGEventSource? {
        if let src = CGEventSource(stateID: .privateState) {
            if let hid = CGEventSource(stateID: .hidSystemState) {
                src.keyboardType = hid.keyboardType
            }
            return src
        }
        return CGEventSource(stateID: .hidSystemState)
    }

    /// Wake screen saver / lock UI gently with a Shift key tap
    private static func postWakeShift() {
        guard let src = makeCleanEventSource(),
              let down = CGEvent(keyboardEventSource: src, virtualKey: 56, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: 56, keyDown: false) else {
            return
        }
        down.post(tap: .cghidEventTap)
        usleep(15_000)
        up.post(tap: .cghidEventTap)
    }

    /// Strictly verify lock-screen password field is focused by Apple-signed loginwindow and empty
    private static func verifyLoginWindowPasswordField() -> InjectResult? {
        guard isAccessibilityTrusted(prompt: false) else {
            return .noAccessibilityPermission
        }
        guard LockScreenMonitor.querySessionIsLocked() else {
            return .notLocked
        }
        guard let el = copyFocusedElement() else {
            return .focusNotTrustedLoginWindow("no focused element")
        }

        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        guard isTrustedLoginWindow(pid: pid) else {
            return .focusNotTrustedLoginWindow("pid=\(pid) is not Apple loginwindow")
        }

        guard isSecureTextField(el) else {
            let role = copyStringAttr(kAXRoleAttribute, from: el) ?? ""
            let subrole = copyStringAttr(kAXSubroleAttribute, from: el) ?? ""
            return .focusNotTrustedLoginWindow("not secure text field (role=\(role), subrole=\(subrole))")
        }
        if let enabled = copyBoolAttr(kAXEnabledAttribute, from: el), !enabled {
            return .focusNotTrustedLoginWindow("secure field disabled")
        }
        if let count = copyIntAttr(kAXNumberOfCharactersAttribute, from: el), count > 0 {
            return .fieldNotEmpty
        }
        return nil // OK!
    }

    /// Public non-intrusive probe: returns true ONLY when macOS is locked AND the focused UI element
    /// is an enabled, empty AXSecureTextField owned by Apple-signed com.apple.loginwindow.
    static func checkPasswordInputStatus() -> PasswordInputStatus {
        if let err = verifyLoginWindowPasswordField() {
            switch err {
            case .notLocked:
                return PasswordInputStatus(isReady: false, reason: "not locked")
            case .noAccessibilityPermission:
                return PasswordInputStatus(isReady: false, reason: "no AX permission")
            case .focusNotTrustedLoginWindow(let r):
                return PasswordInputStatus(isReady: false, reason: r)
            case .fieldNotEmpty:
                return PasswordInputStatus(isReady: false, reason: "manual input in progress")
            default:
                return PasswordInputStatus(isReady: false, reason: "not ready")
            }
        }
        return PasswordInputStatus(isReady: true, reason: "loginwindow secure field ready")
    }

    /// Fail-closed lock-screen password injection. Never types outside Apple-signed locked loginwindow.
    static func injectPassword(_ password: String, allowWakeAndFocusFallback: Bool = true) -> InjectResult {
        if let err = verifyLoginWindowPasswordField() {
            if allowWakeAndFocusFallback, case .focusNotTrustedLoginWindow = err, LockScreenMonitor.querySessionIsLocked() {
                // Step 1: If loginwindow window is focused, explicitly move AX focus to its secure text field
                if tryFocusLoginWindowSecureField() {
                    usleep(120_000)
                }
                if let err2 = verifyLoginWindowPasswordField() {
                    // Step 2: If lock UI is still asleep behind screen saver, wake with Shift and retry
                    if case .focusNotTrustedLoginWindow = err2, LockScreenMonitor.querySessionIsLocked() {
                        postWakeShift()
                        usleep(350_000)
                        _ = tryFocusLoginWindowSecureField()
                        usleep(120_000)
                        if let err3 = verifyLoginWindowPasswordField() {
                            return err3
                        }
                    } else {
                        return err2
                    }
                }
            } else {
                return err
            }
        }

        guard let src = makeCleanEventSource() else {
            return .eventPostFailed
        }

        for scalar in password.unicodeScalars {
            guard LockScreenMonitor.querySessionIsLocked() else {
                return .notLocked
            }
            var units = Array(String(scalar).utf16)
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                return .eventPostFailed
            }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            down.post(tap: .cghidEventTap)
            usleep(6_000)
            up.post(tap: .cghidEventTap)
            usleep(8_000)
        }

        guard LockScreenMonitor.querySessionIsLocked() else {
            return .notLocked
        }
        usleep(25_000)
        guard let retDown = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true),
              let retUp = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false) else {
            return .eventPostFailed
        }
        retDown.flags = []
        retUp.flags = []
        retDown.post(tap: .cghidEventTap)
        usleep(12_000)
        retUp.post(tap: .cghidEventTap)

        return .injected
    }
}
