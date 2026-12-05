import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let keychain = KeychainStore()
    private let monitor = LockScreenMonitor()
    private let scanner = PalmScanner()

    private var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "PalmUnlockEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "PalmUnlockEnabled") }
    }

    private var soundEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "PalmUnlockSound") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "PalmUnlockSound") }
    }

    private var keepDisabledOnLockout: Bool {
        get { UserDefaults.standard.object(forKey: "PalmUnlockKeepDisabledOnLockout") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "PalmUnlockKeepDisabledOnLockout") }
    }

    private var onlyWhenInputFocused: Bool {
        get { UserDefaults.standard.object(forKey: "PalmUnlockOnlyWhenInputFocused") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "PalmUnlockOnlyWhenInputFocused") }
    }

    private var maxFailedAttempts: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: "PalmUnlockMaxFailures")
            return (v >= 1 && v <= 10) ? v : 3
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "PalmUnlockMaxFailures")
            scanner.maxConsecutiveFailures = newValue
        }
    }

    private var isPersistentLockedOut: Bool {
        get { UserDefaults.standard.bool(forKey: "PalmUnlockLockedOut") }
        set { UserDefaults.standard.set(newValue, forKey: "PalmUnlockLockedOut") }
    }

    private var lastStatusLine = "Idle (ready)"
    private var unlockCount = 0
    private var isSessionLockedOut = false
    private var sessionFailureCount = 0
    private var lastLockedAt: Date?
    private var isScanningOnLockScreen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        scanner.maxConsecutiveFailures = maxFailedAttempts
        if isPersistentLockedOut {
            isSessionLockedOut = true
            lastStatusLine = "LOCKED OUT (reset required)"
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon(locked: false, scanning: false)
        rebuildMenu()

        monitor.onChange = { [weak self] state in
            self?.handleLockStateChange(state)
        }
        monitor.start()

        let kcStatus = keychain.checkAccessStatus()
        logMsg("PalmUnlock started. DB templates=\(PalmScanner.enrolledTemplateCount()), keychain=\(kcStatus), axTrusted=\(PasswordInjector.isAccessibilityTrusted())")

        // If a Keychain item already exists from a previous build/signature, proactively trigger
        // macOS Keychain approval on the unlocked desktop right now rather than blocking behind the lock screen.
        if kcStatus == .needsApproval && !LockScreenMonitor.querySessionIsLocked() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.authorizeKeychainOnDesktop(isAutoPrompt: true)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.stop()
        scanner.stop()
    }

    private func logMsg(_ msg: String) {
        let df = ISO8601DateFormatter()
        let line = "[\(df.string(from: Date()))] \(msg)\n"
        fputs(line, stderr)
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".palmsecure/palmunlock.log")
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logURL.path) {
                if let fh = try? FileHandle(forWritingTo: logURL) {
                    fh.seekToEndOfFile()
                    fh.write(data)
                    fh.closeFile()
                }
            } else {
                try? FileManager.default.createDirectory(
                    at: logURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? data.write(to: logURL)
            }
        }
    }

    private func playSound(_ name: String) {
        guard soundEnabled else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    private func updateStatusIcon(locked: Bool, scanning: Bool) {
        guard let btn = statusItem.button else { return }
        let sym: String
        if !isEnabled || isSessionLockedOut || isPersistentLockedOut {
            sym = "hand.raised.slash"
        } else if scanning {
            sym = "hand.wave.fill"
        } else if locked {
            sym = "lock.fill"
        } else {
            sym = "hand.raised.fill"
        }
        if let img = NSImage(systemSymbolName: sym, accessibilityDescription: "PalmUnlock") {
            img.isTemplate = true
            btn.image = img
            btn.title = ""
        } else {
            btn.image = nil
            btn.title = "Palm"
        }
    }

    private func handleLockStateChange(_ state: LockState) {
        logMsg("Lock state changed: isLocked=\(state.isLocked), displayAsleep=\(state.isDisplayAsleep), saver=\(state.isScreenSaverActive), inputReady=\(state.isPasswordInputReady) (\(state.inputReason))")
        if !state.isLocked {
            scanner.stop()
            isScanningOnLockScreen = false
            lastLockedAt = nil
            sessionFailureCount = 0
            if isPersistentLockedOut && keepDisabledOnLockout {
                // Keep disabled after lockout until user explicitly clicks Reset Lockout
                isSessionLockedOut = true
                lastStatusLine = "LOCKED OUT (manual reset required)"
                logMsg("Unlocked manually while locked out; keeping PalmUnlock paused until Reset Lockout.")
            } else {
                isSessionLockedOut = false
                isPersistentLockedOut = false
                lastStatusLine = "Unlocked (sensor idle)"
            }
            updateStatusIcon(locked: false, scanning: false)
            rebuildMenu()
            return
        }

        if lastLockedAt == nil {
            lastLockedAt = Date()
        }

        if state.isDisplayAsleep {
            if isScanningOnLockScreen {
                scanner.stop()
                isScanningOnLockScreen = false
            }
            lastStatusLine = "Display asleep (sensor paused)"
            updateStatusIcon(locked: true, scanning: false)
            return
        }

        if isSessionLockedOut || isPersistentLockedOut {
            if isScanningOnLockScreen {
                scanner.stop()
                isScanningOnLockScreen = false
            }
            logMsg("Skipping lock scan: PalmUnlock is LOCKED OUT (password/Touch ID required).")
            lastStatusLine = "LOCKED OUT (use password)"
            updateStatusIcon(locked: true, scanning: false)
            return
        }
        guard isEnabled else {
            if isScanningOnLockScreen {
                scanner.stop()
                isScanningOnLockScreen = false
            }
            return
        }

        // Core gate: when onlyWhenInputFocused is enabled, keep sensor completely OFF (and never count)
        // unless the loginwindow password input field is actually focused and empty.
        if onlyWhenInputFocused && !state.isPasswordInputReady {
            if isScanningOnLockScreen {
                logMsg("Pausing lock-screen scanner (password field not active: \(state.inputReason)).")
                scanner.stop()
                isScanningOnLockScreen = false
            }
            lastStatusLine = "Locked (waiting for password input)"
            updateStatusIcon(locked: true, scanning: false)
            return
        }

        // Already scanning for this lock session — avoid restarting on minor state changes
        if isScanningOnLockScreen { return }

        guard PasswordInjector.isAccessibilityTrusted(prompt: false) else {
            logMsg("Skipping lock scan: Accessibility permission not granted.")
            lastStatusLine = "Missing Accessibility permission"
            return
        }
        guard keychain.checkAccessStatus() == .ready else {
            let st = keychain.checkAccessStatus()
            logMsg("Skipping lock scan: Keychain status is \(st) (must be .ready before locking).")
            lastStatusLine = (st == .needsApproval) ? "Keychain needs approval" : "Login password not set"
            return
        }
        guard PalmScanner.enrolledTemplateCount() > 0 else {
            logMsg("Skipping lock scan: No enrolled palm templates.")
            lastStatusLine = "No enrolled palm templates"
            return
        }

        // If user JUST locked the screen (< 2s ago), keep a short 1.5s guard against instant re-unlock;
        // if returning later from screensaver/sleep into the password prompt, start scanning immediately.
        let sinceLock = lastLockedAt.map { Date().timeIntervalSince($0) } ?? 0.0
        let delaySec: TimeInterval = (sinceLock < 2.0) ? 1.5 : 0.0
        let requireInputActive = onlyWhenInputFocused

        scanner.maxConsecutiveFailures = maxFailedAttempts
        isScanningOnLockScreen = true
        updateStatusIcon(locked: true, scanning: true)
        lastStatusLine = "Scanning on lock screen..."
        scanner.startLockScreenScan(
            initialFailures: sessionFailureCount,
            initialDelaySeconds: delaySec,
            isInputActive: requireInputActive ? { PasswordInjector.checkPasswordInputStatus().isReady } : nil
        ) { [weak self] event in
            self?.handleScanEvent(event)
        }
    }

    private func handleScanEvent(_ event: ScanEvent) {
        switch event {
        case .sensorReady(let part):
            logMsg("Lock-screen scanner active (\(part), failures=\(sessionFailureCount)/\(maxFailedAttempts)).")
        case .sensorUnavailable:
            logMsg("Sensor unavailable on lock screen.")
            isScanningOnLockScreen = false
            lastStatusLine = "Sensor unavailable"
            updateStatusIcon(locked: true, scanning: false)
        case .debug(let msg):
            logMsg("Scan: \(msg)")
        case .authenticated(let score, _, _, let detail):
            guard !isSessionLockedOut && !isPersistentLockedOut else { return }
            logMsg(String(format: "Palm matched! score=%.3f (%@). Unlocking...", score, detail))
            sessionFailureCount = 0
            isScanningOnLockScreen = false
            scanner.stop()
            performUnlock(score: score)
        case .rejected(let score, let failures, let detail):
            sessionFailureCount = failures
            logMsg(String(format: "Palm rejected (score=%.3f, failures=%d/%d, %@).", score, failures, maxFailedAttempts, detail))
            playSound("Basso")
        case .lockedOut(let failures):
            sessionFailureCount = failures
            logMsg("LOCKED OUT after \(failures)/\(maxFailedAttempts) failed attempts. PalmUnlock disabled until reset.")
            isSessionLockedOut = true
            if keepDisabledOnLockout {
                isPersistentLockedOut = true
            }
            isScanningOnLockScreen = false
            scanner.stop()
            lastStatusLine = "LOCKED OUT (use password)"
            updateStatusIcon(locked: true, scanning: false)
            playSound("Funk")
            rebuildMenu()
        case .pausedInputInactive:
            isScanningOnLockScreen = false
            lastStatusLine = "Locked (waiting for password input)"
            updateStatusIcon(locked: true, scanning: false)
        case .idleStopped:
            logMsg("Lock-screen scanner paused after idle timeout.")
            isScanningOnLockScreen = false
            lastStatusLine = "Idle paused"
            updateStatusIcon(locked: true, scanning: false)
        }
    }

    private func performUnlock(score: Float) {
        do {
            // Strictly non-interactive on lock screen: NEVER pop a Keychain modal behind the lock screen!
            let password = try keychain.loadPassword(allowUI: false)
            let res = PasswordInjector.injectPassword(password, allowWakeAndFocusFallback: !onlyWhenInputFocused)
            switch res {
            case .injected:
                unlockCount += 1
                lastStatusLine = String(format: "Last unlock OK (score=%.2f, total=%d)", score, unlockCount)
                logMsg("Password injected into loginwindow successfully.")
                playSound("Glass")
            case .notLocked:
                logMsg("Aborted inject: session already unlocked.")
            case .noAccessibilityPermission:
                logMsg("Aborted inject: Accessibility permission missing.")
            case .focusNotTrustedLoginWindow(let reason):
                logMsg("Aborted inject (safety): \(reason)")
                scheduleRescanIfStillLocked()
            case .fieldNotEmpty:
                logMsg("Aborted inject (safety): password field already has manual input.")
                scheduleRescanIfStillLocked()
            case .eventPostFailed:
                logMsg("Failed to post keyboard CGEvent.")
                scheduleRescanIfStillLocked()
            }
        } catch KeychainStoreError.interactionRequired {
            logMsg("Aborted inject: Keychain requires user approval (blocked UI on lock screen). Authorize from menu bar after unlocking.")
            lastStatusLine = "Keychain needs approval"
            playSound("Funk")
        } catch {
            logMsg("Failed to read password from Keychain: \(error)")
        }
        rebuildMenu()
    }

    private func scheduleRescanIfStillLocked() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self else { return }
            let st = self.monitor.state
            let inputOK = !self.onlyWhenInputFocused || PasswordInjector.checkPasswordInputStatus().isReady
            if LockScreenMonitor.querySessionIsLocked() && !st.isDisplayAsleep && inputOK && self.isEnabled && !self.isSessionLockedOut && !self.isPersistentLockedOut && !self.isScanningOnLockScreen {
                let requireInputActive = self.onlyWhenInputFocused
                self.isScanningOnLockScreen = true
                self.updateStatusIcon(locked: true, scanning: true)
                self.scanner.startLockScreenScan(
                    initialFailures: self.sessionFailureCount,
                    initialDelaySeconds: 0.0,
                    isInputActive: requireInputActive ? { PasswordInjector.checkPasswordInputStatus().isReady } : nil
                ) { [weak self] ev in
                    self?.handleScanEvent(ev)
                }
            }
        }
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        let tplCount = PalmScanner.enrolledTemplateCount()
        let kcStatus = keychain.checkAccessStatus()
        let axOK = PasswordInjector.isAccessibilityTrusted(prompt: false)

        let kcLabel: String
        switch kcStatus {
        case .ready: kcLabel = "OK"
        case .needsApproval: kcLabel = "Needs Approval!"
        case .notConfigured: kcLabel = "Not Set"
        }

        let titleItem = NSMenuItem(title: "PalmUnlock — \(lastStatusLine)", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)

        let infoStr = "Templates: \(tplCount) | Keychain: \(kcLabel) | AX: \(axOK ? "OK" : "Required")"
        let infoItem = NSMenuItem(title: infoStr, action: nil, keyEquivalent: "")
        infoItem.isEnabled = false
        menu.addItem(infoItem)

        if isSessionLockedOut || isPersistentLockedOut {
            menu.addItem(NSMenuItem.separator())
            let resetLockoutItem = NSMenuItem(title: "Reset Lockout & Resume PalmUnlock", action: #selector(resetLockout), keyEquivalent: "")
            resetLockoutItem.target = self
            menu.addItem(resetLockoutItem)
        }

        menu.addItem(NSMenuItem.separator())

        let enableItem = NSMenuItem(title: "Enable Palm Lock-Screen Unlock", action: #selector(toggleEnabled), keyEquivalent: "")
        enableItem.target = self
        enableItem.state = isEnabled ? .on : .off
        menu.addItem(enableItem)

        let inputOnlyItem = NSMenuItem(title: "Only Scan When Password Field Active", action: #selector(toggleOnlyWhenInputFocused), keyEquivalent: "")
        inputOnlyItem.target = self
        inputOnlyItem.state = onlyWhenInputFocused ? .on : .off
        menu.addItem(inputOnlyItem)

        let keepOffItem = NSMenuItem(title: "Stay Disabled After Lockout (Manual Reset)", action: #selector(toggleKeepDisabledOnLockout), keyEquivalent: "")
        keepOffItem.target = self
        keepOffItem.state = keepDisabledOnLockout ? .on : .off
        menu.addItem(keepOffItem)

        let limitMenu = NSMenu()
        for n in [2, 3, 5] {
            let item = NSMenuItem(title: "\(n) failed attempts", action: #selector(selectMaxFailures(_:)), keyEquivalent: "")
            item.target = self
            item.tag = n
            item.state = (maxFailedAttempts == n) ? .on : .off
            limitMenu.addItem(item)
        }
        let limitRoot = NSMenuItem(title: "Lockout Limit (\(maxFailedAttempts) attempts)", action: nil, keyEquivalent: "")
        limitRoot.submenu = limitMenu
        menu.addItem(limitRoot)

        let soundItem = NSMenuItem(title: "Sound Feedback", action: #selector(toggleSound), keyEquivalent: "")
        soundItem.target = self
        soundItem.state = soundEnabled ? .on : .off
        menu.addItem(soundItem)

        menu.addItem(NSMenuItem.separator())

        let testItem = NSMenuItem(title: "Test Palm Verify Now...", action: #selector(testVerifyNow), keyEquivalent: "t")
        testItem.target = self
        menu.addItem(testItem)

        if kcStatus == .needsApproval {
            let authKcItem = NSMenuItem(title: "Authorize Keychain Access (Click Always Allow)...",
                                        action: #selector(authorizeKeychainClicked), keyEquivalent: "")
            authKcItem.target = self
            menu.addItem(authKcItem)
        }

        let pwItem = NSMenuItem(title: kcStatus != .notConfigured ? "Update Login Password in Keychain..." : "Set Login Password in Keychain...",
                                action: #selector(promptSetPassword), keyEquivalent: "")
        pwItem.target = self
        menu.addItem(pwItem)

        if kcStatus != .notConfigured {
            let delPwItem = NSMenuItem(title: "Remove Stored Password", action: #selector(removePassword), keyEquivalent: "")
            delPwItem.target = self
            menu.addItem(delPwItem)
        }

        let axItem = NSMenuItem(title: axOK ? "Accessibility Permission: Granted" : "Grant Accessibility Permission...",
                                action: #selector(openAccessibilitySettings), keyEquivalent: "")
        axItem.target = self
        menu.addItem(axItem)

        let refreshItem = NSMenuItem(title: "Refresh Status", action: #selector(refreshStatus), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let logItem = NSMenuItem(title: "Open Log File", action: #selector(openLogFile), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit PalmUnlock", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func toggleEnabled() {
        isEnabled = !isEnabled
        if !isEnabled { scanner.stop() }
        updateStatusIcon(locked: monitor.state.isLocked, scanning: false)
        rebuildMenu()
    }

    @objc private func toggleSound() {
        soundEnabled = !soundEnabled
        rebuildMenu()
    }

    @objc private func toggleKeepDisabledOnLockout() {
        keepDisabledOnLockout = !keepDisabledOnLockout
        rebuildMenu()
    }

    @objc private func toggleOnlyWhenInputFocused() {
        onlyWhenInputFocused = !onlyWhenInputFocused
        logMsg("Updated onlyWhenInputFocused=\(onlyWhenInputFocused).")
        rebuildMenu()
    }

    @objc private func selectMaxFailures(_ sender: NSMenuItem) {
        maxFailedAttempts = sender.tag
        logMsg("Updated lockout limit to \(maxFailedAttempts) attempts.")
        rebuildMenu()
    }

    @objc private func resetLockout() {
        isSessionLockedOut = false
        isPersistentLockedOut = false
        sessionFailureCount = 0
        lastStatusLine = "Lockout reset (ready)"
        logMsg("Lockout manually reset by user.")
        updateStatusIcon(locked: monitor.state.isLocked, scanning: false)
        rebuildMenu()
    }

    @objc private func refreshStatus() {
        rebuildMenu()
    }

    @objc private func testVerifyNow() {
        NSApp.activate(ignoringOtherApps: true)
        lastStatusLine = "Testing palm (hold hand 8s)..."
        updateStatusIcon(locked: false, scanning: true)
        rebuildMenu()

        scanner.runOneShotVerify(timeoutSec: 8.0) { [weak self] ok, _, msg in
            guard let self = self else { return }
            self.lastStatusLine = ok ? "Test OK" : "Test Failed"
            self.updateStatusIcon(locked: false, scanning: false)
            self.rebuildMenu()
            self.playSound(ok ? "Glass" : "Basso")

            let alert = NSAlert()
            alert.messageText = ok ? "PalmSecure: Verified" : "PalmSecure: Not Verified"
            alert.informativeText = msg
            alert.alertStyle = ok ? .informational : .warning
            alert.runModal()
        }
    }

    @objc private func authorizeKeychainClicked() {
        authorizeKeychainOnDesktop(isAutoPrompt: false)
    }

    private func authorizeKeychainOnDesktop(isAutoPrompt: Bool) {
        guard !LockScreenMonitor.querySessionIsLocked() else { return }
        NSApp.activate(ignoringOtherApps: true)
        if isAutoPrompt {
            let info = NSAlert()
            info.messageText = "Keychain Approval Needed"
            info.informativeText = "PalmUnlock was updated and needs Keychain read approval before you lock the screen. In the next macOS dialog, enter your password and click \"Always Allow\" (常に許可)."
            info.addButton(withTitle: "Authorize Now")
            info.addButton(withTitle: "Later")
            if info.runModal() != .alertFirstButtonReturn {
                lastStatusLine = "Keychain needs approval"
                rebuildMenu()
                return
            }
        }
        do {
            _ = try keychain.loadPassword(allowUI: true)
            // Verify silent access now succeeds
            if keychain.checkAccessStatus() == .ready {
                lastStatusLine = "Keychain approved & ready"
                logMsg("Keychain access authorized on desktop (silent read verified).")
            } else {
                lastStatusLine = "Click 'Always Allow' (not 'Allow')"
                logMsg("Keychain read succeeded once, but silent read still requires 'Always Allow'.")
                let warn = NSAlert()
                warn.messageText = "Please click \"Always Allow\" (常に許可)"
                warn.informativeText = "Clicking \"Allow\" only permits a single read. Please authorize again and click \"Always Allow\" so lock-screen unlock works without prompts."
                warn.alertStyle = .warning
                warn.runModal()
            }
        } catch {
            lastStatusLine = "Keychain approval cancelled"
            logMsg("Keychain desktop approval failed/cancelled: \(error)")
        }
        rebuildMenu()
    }

    @objc private func promptSetPassword() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Store macOS Login Password"
        alert.informativeText = "Your password is stored locally in macOS Keychain (ThisDeviceOnly, no iCloud sync) and is only entered into Apple-signed loginwindow while the screen is locked."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "macOS login password"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        if alert.runModal() == .alertFirstButtonReturn {
            let pw = field.stringValue
            if !pw.isEmpty {
                do {
                    try keychain.savePassword(pw)
                    // Immediately verify silent read access while unlocked
                    if keychain.checkAccessStatus() != .ready {
                        _ = try keychain.loadPassword(allowUI: true)
                    }
                    let ready = (keychain.checkAccessStatus() == .ready)
                    lastStatusLine = ready ? "Password saved & ready" : "Keychain needs 'Always Allow'"
                    logMsg("Login password saved in local Keychain (silentReady=\(ready)).")
                } catch {
                    let errAlert = NSAlert()
                    errAlert.messageText = "Keychain Error"
                    errAlert.informativeText = "Failed to save/verify password: \(error)"
                    errAlert.runModal()
                }
            }
        }
        rebuildMenu()
    }

    @objc private func removePassword() {
        keychain.deletePassword()
        lastStatusLine = "Stored password removed"
        logMsg("Login password removed from Keychain.")
        rebuildMenu()
    }

    @objc private func openAccessibilitySettings() {
        _ = PasswordInjector.isAccessibilityTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        rebuildMenu()
    }

    @objc private func openLogFile() {
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".palmsecure/palmunlock.log")
        NSWorkspace.shared.open(logURL)
    }

    @objc private func quitApp() {
        scanner.stop()
        NSApp.terminate(nil)
    }
}
