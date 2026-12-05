import AppKit
import CoreGraphics
import Foundation

struct LockState: Equatable {
    let isLocked: Bool
    let isDisplayAsleep: Bool
    let isScreenSaverActive: Bool
    let isPasswordInputReady: Bool
    let inputReason: String
}

final class LockScreenMonitor {
    var onChange: ((LockState) -> Void)?

    private(set) var state: LockState
    private var dncTokens: [NSObjectProtocol] = []
    private var wsTokens: [NSObjectProtocol] = []
    private var pollTimer: Timer?

    init() {
        let locked = Self.querySessionIsLocked()
        let inputStatus = locked ? PasswordInjector.checkPasswordInputStatus()
                                 : PasswordInputStatus(isReady: false, reason: "unlocked")
        self.state = LockState(
            isLocked: locked,
            isDisplayAsleep: false,
            isScreenSaverActive: false,
            isPasswordInputReady: inputStatus.isReady,
            inputReason: inputStatus.reason
        )
    }

    deinit {
        stop()
    }

    static func querySessionIsLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let val = dict["CGSSessionScreenIsLocked"] as? Bool {
            return val
        }
        if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return num.boolValue
        }
        return false
    }

    func start() {
        let dnc = DistributedNotificationCenter.default()
        let lockedNames: [Notification.Name] = [
            Notification.Name("com.apple.screenIsLocked"),
            Notification.Name("com.apple.screenLockUIIsShown")
        ]
        let unlockedNames: [Notification.Name] = [
            Notification.Name("com.apple.screenIsUnlocked"),
            Notification.Name("com.apple.screenLockUIIsHidden")
        ]

        for name in lockedNames {
            let tok = dnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.recalibrate(hintLocked: true)
            }
            dncTokens.append(tok)
        }
        for name in unlockedNames {
            let tok = dnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.recalibrate(hintLocked: false)
            }
            dncTokens.append(tok)
        }

        dncTokens.append(dnc.addObserver(forName: Notification.Name("com.apple.screensaver.didstart"), object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.refreshState(isLocked: Self.querySessionIsLocked() || self.state.isLocked,
                              isDisplayAsleep: self.state.isDisplayAsleep,
                              isScreenSaverActive: true)
        })
        dncTokens.append(dnc.addObserver(forName: Notification.Name("com.apple.screensaver.didstop"), object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.refreshState(isLocked: Self.querySessionIsLocked(),
                              isDisplayAsleep: self.state.isDisplayAsleep,
                              isScreenSaverActive: false)
        })

        let wsnc = NSWorkspace.shared.notificationCenter
        wsTokens.append(wsnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.refreshState(isLocked: Self.querySessionIsLocked(),
                              isDisplayAsleep: true,
                              isScreenSaverActive: self.state.isScreenSaverActive)
        })
        wsTokens.append(wsnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.refreshState(isLocked: Self.querySessionIsLocked(),
                              isDisplayAsleep: false,
                              isScreenSaverActive: self.state.isScreenSaverActive)
        })
        wsTokens.append(wsnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.refreshState(isLocked: true, isDisplayAsleep: true, isScreenSaverActive: false)
        })
        wsTokens.append(wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self = self else { return }
                self.refreshState(isLocked: Self.querySessionIsLocked(),
                                  isDisplayAsleep: false,
                                  isScreenSaverActive: false)
            }
        })

        // While locked & display awake, poll every 0.35s to detect transition into/out of
        // the loginwindow password input field (and catch any missed unlock notifications).
        // While unlocked, this timer is essentially a no-op (single boolean check).
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.state.isLocked && !self.state.isDisplayAsleep {
                let lockedNow = Self.querySessionIsLocked()
                self.refreshState(isLocked: lockedNow,
                                  isDisplayAsleep: false,
                                  isScreenSaverActive: lockedNow ? self.state.isScreenSaverActive : false)
            }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        let dnc = DistributedNotificationCenter.default()
        for t in dncTokens { dnc.removeObserver(t) }
        dncTokens.removeAll()
        let wsnc = NSWorkspace.shared.notificationCenter
        for t in wsTokens { wsnc.removeObserver(t) }
        wsTokens.removeAll()
    }

    private func recalibrate(hintLocked: Bool) {
        let nowLocked = Self.querySessionIsLocked()
        refreshState(isLocked: nowLocked || hintLocked,
                     isDisplayAsleep: state.isDisplayAsleep,
                     isScreenSaverActive: (nowLocked || hintLocked) ? state.isScreenSaverActive : false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self else { return }
            let locked = Self.querySessionIsLocked()
            self.refreshState(isLocked: locked,
                              isDisplayAsleep: self.state.isDisplayAsleep,
                              isScreenSaverActive: locked ? self.state.isScreenSaverActive : false)
        }
    }

    private func refreshState(isLocked: Bool, isDisplayAsleep: Bool, isScreenSaverActive: Bool) {
        let inputStatus: PasswordInputStatus
        if !isLocked {
            inputStatus = PasswordInputStatus(isReady: false, reason: "unlocked")
        } else if isDisplayAsleep {
            inputStatus = PasswordInputStatus(isReady: false, reason: "display asleep")
        } else if isScreenSaverActive {
            inputStatus = PasswordInputStatus(isReady: false, reason: "screensaver active")
        } else {
            inputStatus = PasswordInjector.checkPasswordInputStatus()
        }

        let next = LockState(
            isLocked: isLocked,
            isDisplayAsleep: isDisplayAsleep,
            isScreenSaverActive: isLocked ? isScreenSaverActive : false,
            isPasswordInputReady: inputStatus.isReady,
            inputReason: inputStatus.reason
        )
        if next != state {
            state = next
            onChange?(next)
        }
    }
}
