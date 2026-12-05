import Foundation

enum ScanEvent {
    case sensorReady(String)
    case sensorUnavailable
    case debug(String)
    case authenticated(score: Float, mag: Float, ori: Float, detail: String)
    case rejected(score: Float, failures: Int, detail: String)
    case lockedOut(failures: Int)
    case pausedInputInactive
    case idleStopped
}

final class PalmScanner {
    var threshold: Float = 0.52
    var maxConsecutiveFailures: Int = 3
    var idleTimeoutSeconds: TimeInterval = 120.0
    var initialLockDelaySeconds: TimeInterval = 1.5

    private let lock = NSLock()
    private var stopFlag = false
    private var workerThread: Thread?

    static func defaultDBPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.palmsecure/default.pvdb"
    }

    static func enrolledTemplateCount(dbPath: String = defaultDBPath()) -> Int {
        let dbPtr = UnsafeMutablePointer<palm_db_t>.allocate(capacity: 1)
        memset(dbPtr, 0, MemoryLayout<palm_db_t>.size)
        defer { dbPtr.deallocate() }
        guard palm_db_load(dbPath, dbPtr) == 0 else { return 0 }
        return Int(dbPtr.pointee.count)
    }

    static func isSensorConnected() -> Bool {
        var dev = palm_dev_t()
        if palm_open(&dev) == 0 {
            palm_close(&dev)
            return true
        }
        return false
    }

    private func shouldStop() -> Bool {
        lock.lock()
        let v = stopFlag
        lock.unlock()
        return v
    }

    func stop() {
        lock.lock()
        stopFlag = true
        let t = workerThread
        lock.unlock()
        if let t = t, t != Thread.current {
            var waited = 0
            while !t.isFinished && waited < 40 {
                usleep(50_000)
                waited += 1
            }
        }
    }

    /// Start continuous lock-screen scanning on a dedicated worker thread.
    func startLockScreenScan(
        dbPath: String = defaultDBPath(),
        initialFailures: Int = 0,
        initialDelaySeconds: TimeInterval = 1.5,
        isInputActive: (() -> Bool)? = nil,
        onEvent: @escaping (ScanEvent) -> Void
    ) {
        stop()
        lock.lock()
        stopFlag = false
        let t = Thread { [weak self] in
            self?.runScanLoop(
                dbPath: dbPath,
                singleShotTimeout: nil,
                delayStartSeconds: initialDelaySeconds,
                initialFailures: initialFailures,
                isInputActive: isInputActive,
                onEvent: onEvent
            )
        }
        t.name = "PalmSecureScanThread"
        t.stackSize = 4 * 1024 * 1024
        workerThread = t
        lock.unlock()
        t.start()
    }

    /// Run a one-shot verification test (e.g., from menu bar "Test Verify Now").
    func runOneShotVerify(timeoutSec: TimeInterval = 8.0, dbPath: String = defaultDBPath(), completion: @escaping (Bool, Float, String) -> Void) {
        stop()
        lock.lock()
        stopFlag = false
        let t = Thread { [weak self] in
            guard let self = self else { return }
            var bestScore: Float = 0.0
            var authed = false
            var msg = "Timed out"
            self.runScanLoop(
                dbPath: dbPath,
                singleShotTimeout: timeoutSec,
                delayStartSeconds: 0.0,
                initialFailures: 0,
                isInputActive: nil
            ) { ev in
                switch ev {
                case .sensorUnavailable:
                    msg = "PalmSecure sensor not found or DB not enrolled"
                case .authenticated(let sc, let mg, let or_, _):
                    authed = true
                    bestScore = sc
                    msg = String(format: "Authenticated (score=%.3f, mag=%.3f, ori=%.3f)", sc, mg, or_)
                case .rejected(let sc, _, let detail):
                    if sc > bestScore { bestScore = sc }
                    msg = String(format: "Not matched (best=%.3f < %.2f)\n%@", bestScore, self.threshold, detail)
                case .lockedOut:
                    msg = String(format: "Rejected after max attempts (best=%.3f)", bestScore)
                default:
                    break
                }
            }
            DispatchQueue.main.async {
                completion(authed, bestScore, msg)
            }
        }
        t.name = "PalmSecureTestThread"
        t.stackSize = 4 * 1024 * 1024
        workerThread = t
        lock.unlock()
        t.start()
    }

    private func runScanLoop(
        dbPath: String,
        singleShotTimeout: TimeInterval?,
        delayStartSeconds: TimeInterval,
        initialFailures: Int,
        isInputActive: (() -> Bool)?,
        onEvent: @escaping (ScanEvent) -> Void
    ) {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "PalmSecure biometric lock-screen verification"
        )
        defer {
            ProcessInfo.processInfo.endActivity(activity)
        }

        let dbPtr = UnsafeMutablePointer<palm_db_t>.allocate(capacity: 1)
        memset(dbPtr, 0, MemoryLayout<palm_db_t>.size)
        defer { dbPtr.deallocate() }
        guard palm_db_load(dbPath, dbPtr) == 0, dbPtr.pointee.count > 0 else {
            DispatchQueue.main.async { onEvent(.sensorUnavailable) }
            return
        }

        let probePtr = UnsafeMutablePointer<palm_template_t>.allocate(capacity: 1)
        memset(probePtr, 0, MemoryLayout<palm_template_t>.size)
        defer { probePtr.deallocate() }

        // Prevent immediate re-unlock right after user locks screen manually
        if delayStartSeconds > 0 {
            let steps = Int(delayStartSeconds * 20.0)
            for _ in 0..<steps {
                if shouldStop() { return }
                usleep(50_000)
            }
        }
        if let checkInput = isInputActive, !checkInput() {
            DispatchQueue.main.async { onEvent(.pausedInputInactive) }
            return
        }

        var dev = palm_dev_t()
        guard palm_open(&dev) == 0, palm_init_session(&dev) == 0 else {
            palm_close(&dev)
            DispatchQueue.main.async { onEvent(.sensorUnavailable) }
            return
        }
        defer {
            palm_close(&dev)
        }

        let partName = withUnsafePointer(to: dev.part_number) {
            $0.withMemoryRebound(to: CChar.self, capacity: 32) { String(cString: $0) }
        }
        DispatchQueue.main.async { onEvent(.sensorReady(partName)) }

        var ch0Raw  = [UInt8](repeating: 0, count: Int(PALM_IMG_SIZE))
        var ch0On   = [UInt8](repeating: 0, count: Int(PALM_IMG_SIZE))
        var ch0Off  = [UInt8](repeating: 0, count: Int(PALM_IMG_SIZE))
        var ch0Diff = [UInt8](repeating: 0, count: Int(PALM_IMG_SIZE))
        var ch3On   = [UInt8](repeating: 0, count: Int(PALM_IMG_SIZE))
        var ch3Off  = [UInt8](repeating: 0, count: Int(PALM_IMG_SIZE))
        var ch3Diff = [UInt8](repeating: 0, count: Int(PALM_IMG_SIZE))

        palm_lights_scan(&dev, 1)

        let startTime = Date()
        var lastActivity = Date()
        var first: Int32 = 1
        var stableHits = 0
        var prevAvgDist: Double = -1.0
        var waitingHandClear = (delayStartSeconds > 0) // wait briefly if hand lingered right at lock time
        var waitClearTicks = 0
        var consecutiveFailures = initialFailures
        var detectTicks = 0

        if consecutiveFailures >= maxConsecutiveFailures {
            DispatchQueue.main.async { onEvent(.lockedOut(failures: consecutiveFailures)) }
            return
        }

        func initialExposureForDist(_ avgDist: Double) -> UInt16 {
            if avgDist <= 55.0 { return 0x5d0 }
            if avgDist <= 68.0 { return 0x440 }
            if avgDist <= 82.0 { return 0x300 }
            return 0x220
        }

        func clampExposure(_ v: Int) -> UInt16 {
            return UInt16(max(0x120, min(0x780, v)))
        }

        while !shouldStop() {
            let now = Date()
            if let to = singleShotTimeout, now.timeIntervalSince(startTime) >= to {
                break
            }
            if singleShotTimeout == nil, now.timeIntervalSince(lastActivity) >= idleTimeoutSeconds {
                DispatchQueue.main.async { onEvent(.idleStopped) }
                break
            }

            var det = palm_detect_t()
            if palm_detect(&dev, first, &det) != 0 {
                DispatchQueue.main.async { onEvent(.debug("palm_detect failed")) }
                usleep(120_000)
                continue
            }
            first = 0
            detectTicks += 1

            let distVals = [Int(det.dist.0), Int(det.dist.1), Int(det.dist.2), Int(det.dist.3)]
            let nonzeroVals = distVals.filter { $0 > 0 }
            let nonzero = nonzeroVals.count
            let avgDist = nonzero > 0 ? Double(nonzeroVals.reduce(0, +)) / Double(nonzero) : 0.0
            let handPresent = (nonzero >= 3 && avgDist >= 10.0 && avgDist <= 155.0) || (det.bg_mean >= 20.0)

            if waitingHandClear {
                waitClearTicks += 1
                if !handPresent || waitClearTicks >= 15 {
                    waitingHandClear = false
                    let m = String(format: "Scanner ready for hand (dist=%u,%u,%u,%u bg=%.1f)",
                                   det.dist.0, det.dist.1, det.dist.2, det.dist.3, det.bg_mean)
                    DispatchQueue.main.async { onEvent(.debug(m)) }
                } else {
                    usleep(100_000)
                    continue
                }
            }

            if detectTicks == 1 || (detectTicks % 25 == 0) {
                let m = String(format: "poll #%d: dist=(%u,%u,%u,%u) bg=%.1f present=%@",
                               detectTicks, det.dist.0, det.dist.1, det.dist.2, det.dist.3, det.bg_mean,
                               handPresent ? "Y" : "N")
                DispatchQueue.main.async { onEvent(.debug(m)) }
            }

            if handPresent {
                lastActivity = now
                // Require hand height to settle (motion stillness check) before capturing
                if prevAvgDist >= 0 && abs(avgDist - prevAvgDist) <= 8.0 {
                    stableHits += 1
                } else {
                    stableHits = 1
                }
                prevAvgDist = avgDist
            } else {
                stableHits = 0
                prevAvgDist = -1.0
            }

            if stableHits >= 2 {
                // Re-verify login password field is still active BEFORE capturing/counting
                if let checkInput = isInputActive, !checkInput() {
                    DispatchQueue.main.async { onEvent(.debug("Skipped capture: password input field no longer active")) }
                    DispatchQueue.main.async { onEvent(.pausedInputInactive) }
                    return
                }

                // Distance-guided initial exposure + 1-shot closed-loop Auto Exposure (AE)
                var expCh0 = initialExposureForDist(avgDist)
                var cr: Int32 = -1
                var er: Int32 = -1
                var qual = palm_quality_t()

                for aePass in 0..<2 {
                    cr = palm_capture_all(&dev, expCh0, 0x200,
                                          &ch0Raw, &ch0On, &ch0Off, &ch0Diff,
                                          &ch3On, &ch3Off, &ch3Diff)
                    if cr != 0 { break }
                    qual = palm_quality_t()
                    er = palm_extract_template(&ch0Diff, &ch3Diff, PALM_WIDTH, PALM_HEIGHT, probePtr, &qual)

                    // If overexposed (mean > 185) or underexposed (mean < 65), adjust exposure once without consuming a failure
                    let needsAE = (aePass == 0) && (
                        (er == 0 && (qual.roi_mean > 185.0 || qual.roi_mean < 65.0)) ||
                        ((er == -6 || er == -7) && qual.roi_mean > 180.0)
                    )
                    if needsAE {
                        let curMean = max(25.0, Double(qual.roi_mean))
                        let nextExp = clampExposure(Int(Double(expCh0) * 128.0 / curMean))
                        if nextExp != expCh0 {
                            let aeMsg = String(format: "AE adjust: mean=%.0f exp=0x%x -> 0x%x", qual.roi_mean, expCh0, nextExp)
                            DispatchQueue.main.async { onEvent(.debug(aeMsg)) }
                            expCh0 = nextExp
                            continue
                        }
                    }
                    break
                }

                palm_lights_scan(&dev, 1)
                first = 1

                if cr == 0 {
                    if er == 0 {
                        var match = palm_match_t()
                        palm_match_db(probePtr, dbPtr, &match)

                        let detail = String(
                            format: "mag=%.3f ori=%.3f tpl=#%d ddeg=%.0f° R=%.1f rot=%.1f° fingers=%d mean=%.0f exp=0x%x E=%.4f",
                            match.score_mag, match.score_ori, match.best_idx, match.best_deg,
                            qual.radius, qual.rot_deg, qual.finger_count, qual.roi_mean, expCh0, qual.vein_energy
                        )
                        DispatchQueue.main.async {
                            onEvent(.debug(String(format: "frame score=%.3f (%@)", match.score, detail)))
                        }

                        if match.score >= threshold &&
                           match.score_mag >= threshold * 0.85 &&
                           match.score_ori >= threshold * 0.85 {
                            if let checkInput = isInputActive, !checkInput() {
                                DispatchQueue.main.async { onEvent(.debug("Ignored match: password input field became inactive")) }
                                DispatchQueue.main.async { onEvent(.pausedInputInactive) }
                                return
                            }
                            DispatchQueue.main.async {
                                onEvent(.authenticated(score: match.score, mag: match.score_mag, ori: match.score_ori, detail: detail))
                            }
                            return
                        } else {
                            // Do NOT count a failure if the user left the password input field during capture
                            if let checkInput = isInputActive, !checkInput() {
                                DispatchQueue.main.async { onEvent(.debug("Ignored mismatch (not counted): password input field inactive")) }
                                DispatchQueue.main.async { onEvent(.pausedInputInactive) }
                                return
                            }
                            // Strictly count every valid non-matching palm frame while input field is active
                            consecutiveFailures += 1
                            let f = consecutiveFailures
                            let sc = match.score
                            DispatchQueue.main.async { onEvent(.rejected(score: sc, failures: f, detail: detail)) }
                            if consecutiveFailures >= maxConsecutiveFailures {
                                DispatchQueue.main.async { onEvent(.lockedOut(failures: f)) }
                                return
                            }
                            // Cooldown (~600ms) so user can reposition before next attempt
                            for _ in 0..<12 {
                                if shouldStop() { return }
                                usleep(50_000)
                            }
                            stableHits = 0
                            prevAvgDist = -1.0
                        }
                    } else {
                        let m = String(format: "extract err=%d (R=%.1f mean=%.0f exp=0x%x E=%.4f dot=%d dist=%u,%u,%u,%u)",
                                       er, qual.radius, qual.roi_mean, expCh0, qual.vein_energy, qual.dot_peak,
                                       det.dist.0, det.dist.1, det.dist.2, det.dist.3)
                        DispatchQueue.main.async { onEvent(.debug(m)) }
                        stableHits = 0
                    }
                } else {
                    DispatchQueue.main.async { onEvent(.debug("palm_capture_all err=\(cr)")) }
                    stableHits = 0
                }
            }
            usleep(100_000)
        }
    }
}
