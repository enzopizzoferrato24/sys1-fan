import Foundation
import Dispatch
import Darwin
import Sys1FanCore

struct CLIError: Error {
    let message: String
}

struct CLIOptions {
    enum Command {
        case run
        case probe
        case reset
        case toggle
        case on
        case off
        case status
        case setProfile(ControlProfile)
        case calibrate
        case train(csvPath: String)
        case help
    }

    var command: Command = .run
    var apply: Bool = false
    var daemon: Bool = false
    var stress: Bool = false
    var epochs: Int = 5
    var profile: ControlProfile = .balanced
    var interval: Double = 1.0
    var duration: Double? = nil
    var logPath: String? = nil
    var configDir: String? = nil
    var ownerUser: String? = nil
    var explicitStatePath: String? = nil
    var outPath: String? = nil
    var saveState: Bool = true
}

func printUsage() {
    print("""
    sys1-fan — Lightweight System 1 predictive fan controller for Apple Silicon

    USAGE:
      sys1-fan calibrate [options]     Collect thermal trace and fit a model for this Mac
      sys1-fan train <csv> [options]   Fit/retrain a model offline from a logged CSV
      sys1-fan toggle                  Toggle background daemon ON / OFF (no sudo)
      sys1-fan on                      Enable System 1 fan control (no sudo)
      sys1-fan off                     Pause and restore Apple AUTO mode (no sudo)
      sys1-fan profile <name>          Switch profile: balanced | performance | quiet
      sys1-fan status                  Show daemon state, temps, fans, and RLS model
      sys1-fan [run] [options]         Run predictive control loop (dry-run by default)
      sys1-fan probe                   Inspect detected fans, sensors, temps, and power
      sys1-fan reset                   Restore all fans to Apple Automatic control (sudo)

    OPTIONS:
      --apply                          Write fan targets to SMC (requires sudo)
      --dry-run                        Read-only mode (default)
      --stress                         Run multi-core FP load during calibrate load phase
      --epochs <n>                     Offline RLS fitting passes, 1..20 (default: 5)
      --out <json-path>                Output model JSON path (default: model_state.json)
      --daemon                         Watch control.json, publish status.json, quiet logs
      --profile <name>                 balanced | performance | quiet (default: balanced)
      --interval <sec>                 Loop interval in seconds, 0.5..5.0 (default: 1.0)
      --duration <sec>                 Run duration (calibrate default: 90s)
      --log <csv-path>                 Append telemetry rows to CSV file
      --config-dir <path>              Config directory (default: ~/.config/sys1-fan)
      --owner-user <username>          User who owns config files when run via launchd
      --state <json-path>              Override RLS model state path
      --no-save                        Do not save RLS model state on exit
      -h, --help                       Show this help message
    """)
}

func parseArgs(_ args: [String]) -> Result<CLIOptions, CLIError> {
    var opts = CLIOptions()
    var i = 1
    if i < args.count {
        switch args[i] {
        case "run":
            opts.command = .run
            i += 1
        case "probe":
            opts.command = .probe
            i += 1
        case "reset":
            opts.command = .reset
            i += 1
        case "toggle":
            opts.command = .toggle
            i += 1
        case "on":
            opts.command = .on
            i += 1
        case "off":
            opts.command = .off
            i += 1
        case "status":
            opts.command = .status
            i += 1
        case "calibrate":
            opts.command = .calibrate
            i += 1
        case "train":
            guard i + 1 < args.count else {
                return .failure(CLIError(message: "Missing CSV path. Usage: sys1-fan train <csv-path> [options]"))
            }
            opts.command = .train(csvPath: args[i + 1])
            i += 2
        case "profile":
            guard i + 1 < args.count else {
                return .failure(CLIError(message: "Missing profile name. Use balanced, performance, or quiet."))
            }
            guard let p = ControlProfile(rawValue: args[i + 1].lowercased()) else {
                return .failure(CLIError(message: "Unknown profile '\(args[i + 1])'. Use balanced, performance, or quiet."))
            }
            opts.command = .setProfile(p)
            i += 2
        case "-h", "--help":
            opts.command = .help
            return .success(opts)
        default:
            break
        }
    }

    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--apply":
            opts.apply = true
            i += 1
        case "--dry-run":
            opts.apply = false
            i += 1
        case "--daemon":
            opts.daemon = true
            i += 1
        case "--stress":
            opts.stress = true
            i += 1
        case "--epochs":
            guard i + 1 < args.count, let v = Int(args[i + 1]) else {
                return .failure(CLIError(message: "Invalid value for --epochs"))
            }
            opts.epochs = max(1, min(20, v))
            i += 2
        case "--out":
            guard i + 1 < args.count else { return .failure(CLIError(message: "Missing value for --out")) }
            opts.outPath = NSString(string: args[i + 1]).expandingTildeInPath
            i += 2
        case "--profile":
            guard i + 1 < args.count else { return .failure(CLIError(message: "Missing value for --profile")) }
            guard let p = ControlProfile(rawValue: args[i + 1].lowercased()) else {
                return .failure(CLIError(message: "Unknown profile '\(args[i + 1])'. Use balanced, performance, or quiet."))
            }
            opts.profile = p
            i += 2
        case "--interval":
            guard i + 1 < args.count, let v = Double(args[i + 1]) else {
                return .failure(CLIError(message: "Invalid value for --interval"))
            }
            opts.interval = max(0.5, min(5.0, v))
            i += 2
        case "--duration":
            guard i + 1 < args.count, let v = Double(args[i + 1]), v > 0 else {
                return .failure(CLIError(message: "Invalid value for --duration"))
            }
            opts.duration = v
            i += 2
        case "--log":
            guard i + 1 < args.count else { return .failure(CLIError(message: "Missing value for --log")) }
            opts.logPath = args[i + 1]
            i += 2
        case "--config-dir":
            guard i + 1 < args.count else { return .failure(CLIError(message: "Missing value for --config-dir")) }
            opts.configDir = args[i + 1]
            i += 2
        case "--owner-user":
            guard i + 1 < args.count else { return .failure(CLIError(message: "Missing value for --owner-user")) }
            opts.ownerUser = args[i + 1]
            i += 2
        case "--state":
            guard i + 1 < args.count else { return .failure(CLIError(message: "Missing value for --state")) }
            opts.explicitStatePath = NSString(string: args[i + 1]).expandingTildeInPath
            i += 2
        case "--no-save":
            opts.saveState = false
            i += 1
        case "-h", "--help":
            opts.command = .help
            return .success(opts)
        default:
            return .failure(CLIError(message: "Unknown argument '\(arg)'. Run with --help for usage."))
        }
    }
    return .success(opts)
}

func makeStore(_ opts: CLIOptions) -> ConfigStore {
    let dir = ConfigStore.resolveDefaultConfigDir(explicit: opts.configDir, ownerUser: opts.ownerUser)
    return ConfigStore(configDir: dir)
}

func isDaemonAlive(_ status: DaemonStatus) -> Bool {
    guard status.isFresh else { return false }
    if kill(status.daemonPID, 0) == 0 {
        return true
    }
    return errno == EPERM
}

func printDaemonOfflineHint(_ store: ConfigStore) {
    if let status = store.loadStatus(), isDaemonAlive(status) {
        return
    }
    print("Note: background daemon is not currently running (install with: sudo ./scripts/install.sh).")
}

func runSetEnabled(_ opts: CLIOptions, enabled: Bool?) -> Int32 {
    let store = makeStore(opts)
    var config = store.loadControl(defaultProfile: opts.profile)
    config.enabled = enabled ?? !config.enabled
    config.updatedAt = Date()
    do {
        try store.saveControl(config, ownerUser: opts.ownerUser)
    } catch {
        fputs("Error saving control.json: \(error.localizedDescription)\n", stderr)
        return 1
    }

    if config.enabled {
        print("sys1-fan: ON (\(config.profile.rawValue))")
    } else {
        print("sys1-fan: OFF (Apple AUTO)")
    }
    printDaemonOfflineHint(store)
    return 0
}

func runSetProfile(_ opts: CLIOptions, profile: ControlProfile) -> Int32 {
    let store = makeStore(opts)
    var config = store.loadControl(defaultProfile: profile)
    config.profile = profile
    config.updatedAt = Date()
    do {
        try store.saveControl(config, ownerUser: opts.ownerUser)
    } catch {
        fputs("Error saving control.json: \(error.localizedDescription)\n", stderr)
        return 1
    }
    print("sys1-fan: profile set to \(profile.rawValue) (currently \(config.enabled ? "ON" : "OFF"))")
    printDaemonOfflineHint(store)
    return 0
}

func runStatus(_ opts: CLIOptions) -> Int32 {
    let store = makeStore(opts)
    let config = store.loadControl(defaultProfile: opts.profile)

    if let status = store.loadStatus(), isDaemonAlive(status) {
        print("sys1-fan daemon: RUNNING (pid \(status.daemonPID))")
        print("  Enabled:       \(config.enabled ? "ON" : "OFF (Apple AUTO)")")
        print("  Profile:       \(config.profile.rawValue)")
        print("  Mode:          \(status.mode) (\(status.reason))")
        print(String(format: "  Die (Comp):    %.1f C  (Peak: %.1f C)", status.dieControlC, status.cpuPeakC))
        print(String(format: "  Heatsink:      %.1f C  Power: %.1f W", status.heatsinkC, status.systemPowerW))
        let actStr = status.fanActualRPMs.map { String(format: "%.0f", $0) }.joined(separator: "/")
        let tgtStr = status.enabled
            ? status.fanTargetRPMs.map { String(format: "%.0f", $0) }.joined(separator: "/")
            : "AUTO"
        print("  Fans:          \(actStr) RPM -> \(tgtStr)")
        print(String(format: "  RLS Model:     %.2f C RMSE (%d samples)", status.rlsDieRMSE, status.rlsSamples))
        return 0
    }

    print("sys1-fan daemon: NOT RUNNING")
    print("  Desired:       \(config.enabled ? "ON" : "OFF (Apple AUTO)") • \(config.profile.rawValue)")
    print("  Config dir:    \(store.configDir.path)")
    print("")
    return runProbe()
}

func runProbe() -> Int32 {
    let smc = AppleSMCClient()
    do {
        try smc.open()
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 1
    }
    defer { smc.close() }

    let collector = TelemetryCollector(smc: smc)
    let summary = collector.discoverySummary

    print("sys1-fan probe")
    print("  Fans detected: \(summary.fanCount)")
    print("  CPU peak key:  \(summary.cpuPeakKey ?? "fallback(\(summary.cpuFallbackKeys.count))")")
    print("  CPU mean key:  \(summary.cpuMeanKey ?? "fallback(\(summary.cpuFallbackKeys.count))")")
    print("  GPU keys:      \(summary.gpuKeys.count) (\(summary.gpuKeys.prefix(6).joined(separator: ", "))\(summary.gpuKeys.count > 6 ? ", ..." : ""))")
    print("  Heatsink keys: \(summary.heatsinkKeys.joined(separator: ", "))")
    print("  Ambient keys:  \(summary.ambientKeys.joined(separator: ", "))")
    print("  Power keys:    \(summary.powerKeys.joined(separator: ", "))")

    guard let snap = collector.sample() else {
        fputs("Error: Failed to read telemetry snapshot.\n", stderr)
        return 1
    }

    print("\nLive Telemetry:")
    print(String(format: "  CPU Peak / Mean: %.2f C / %.2f C", snap.cpuPeakC, snap.cpuMeanC))
    print(String(format: "  GPU Peak:        %.2f C", snap.gpuPeakC))
    print(String(format: "  Die Control:     %.2f C", snap.dieControlC))
    print(String(format: "  Heatsink:        %.2f C", snap.heatsinkC))
    print(String(format: "  Ambient:         %.2f C", snap.ambientC))
    print(String(format: "  System Power:    %.2f W (CPU rail: %.2f W)", snap.systemPowerW, snap.cpuPowerW))
    print("  Thermal State:   \(snap.thermalPressure.rawValue)")

    print("\nFans:")
    for fan in snap.fans {
        print(String(
            format: "  F%d: actual=%.0f RPM  target=%.0f RPM  range=[%.0f..%.0f]  mode=%@",
            fan.index, fan.actualRPM, fan.targetRPM, fan.minRPM, fan.maxRPM,
            fan.forcedMode ? "FORCED" : "AUTO"
        ))
    }
    return 0
}

func runReset() -> Int32 {
    guard geteuid() == 0 else {
        fputs("Error: 'reset' writes to AppleSMC and requires sudo.\n", stderr)
        return 1
    }
    let smc = AppleSMCClient()
    do {
        try smc.open()
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 1
    }
    defer { smc.close() }

    let count = smc.fanCount()
    for i in 0..<count {
        do {
            try smc.setFanMode(index: i, forced: false)
            print("Fan F\(i): restored to AUTO mode.")
        } catch {
            fputs("Error restoring F\(i): \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
    return 0
}

func runLoop(_ opts: CLIOptions) -> Int32 {
    if opts.apply && geteuid() != 0 {
        fputs("Error: --apply requires root privileges to write SMC fan targets. Re-run with sudo or use --dry-run.\n", stderr)
        return 1
    }

    let store = makeStore(opts)
    let stateURL = opts.explicitStatePath.map { URL(fileURLWithPath: $0) } ?? store.modelStateURL

    let smc = AppleSMCClient()
    do {
        try smc.open()
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 1
    }

    let collector = TelemetryCollector(smc: smc)
    let model: TwoStateThermalModel
    if FileManager.default.fileExists(atPath: stateURL.path),
       let loaded = try? TwoStateThermalModel.load(from: stateURL) {
        model = loaded
        print("Loaded RLS model state from \(stateURL.path) (\(model.sampleCount) samples, RMSE \(String(format: "%.2f", model.dieRMSE)) C).")
    } else {
        model = TwoStateThermalModel()
        let hw = model.state.hardwareModel ?? TwoStateThermalModel.currentHardwareModel()
        print("Using default physics-informed 2-state prior for \(hw) (run 'sys1-fan calibrate --stress' to fit this Mac).")
    }

    var activeConfig = store.loadControl(defaultProfile: opts.profile)
    if opts.daemon {
        if !FileManager.default.fileExists(atPath: store.controlURL.path) {
            try? store.saveControl(activeConfig, ownerUser: opts.ownerUser)
        }
    } else {
        activeConfig.enabled = true
        activeConfig.profile = opts.profile
    }
    var lastControlMTime = store.controlModificationDate()

    var csvLogger: CSVLogger? = nil
    if let logPath = opts.logPath {
        do {
            csvLogger = try CSVLogger(path: logPath)
            print("Logging telemetry CSV to \(logPath)")
        } catch {
            fputs("Warning: Failed to open CSV log '\(logPath)': \(error.localizedDescription)\n", stderr)
        }
    }

    var controller = System1Controller(profile: activeConfig.profile)

    var shouldStop = false
    let signalQueue = DispatchQueue(label: "sys1-fan.signals")
    var signalSources: [DispatchSourceSignal] = []

    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
        source.setEventHandler {
            shouldStop = true
        }
        source.resume()
        signalSources.append(source)
    }

    var isForcedActive = false
    var verifiedForcedReadback = false
    var lastModeResetWarnTime: Date = .distantPast
    var consecutiveReadFailures = 0
    var lastStatusWriteTime: Date = .distantPast
    var lastModelSaveTime: Date = Date()
    var lastHeartbeatLogTime: Date = .distantPast
    var lastLoggedMode: String = ""

    let pid = getpid()

    func writeStatus(snapshot: TelemetrySnapshot, mode: String, targetRPMs: [Double], reason: String) {
        let status = DaemonStatus(
            timestamp: snapshot.timestamp,
            daemonPID: pid,
            enabled: activeConfig.enabled,
            profile: activeConfig.profile,
            mode: mode,
            dieControlC: snapshot.dieControlC,
            cpuPeakC: snapshot.cpuPeakC,
            heatsinkC: snapshot.heatsinkC,
            systemPowerW: snapshot.systemPowerW,
            fanActualRPMs: snapshot.fans.map { $0.actualRPM },
            fanTargetRPMs: targetRPMs,
            rlsDieRMSE: model.dieRMSE,
            rlsSamples: model.sampleCount,
            reason: reason
        )
        store.saveStatus(status, ownerUser: opts.ownerUser)
        lastStatusWriteTime = snapshot.timestamp
    }

    func cleanup() {
        if opts.apply {
            smc.restoreAllFansToAuto()
            print("Restored all fans to Apple Automatic mode.")
        }
        if opts.saveState {
            do {
                try model.save(to: stateURL)
                ConfigStore.restoreOwnership(of: stateURL, ownerUser: opts.ownerUser)
                print("Saved RLS model state to \(stateURL.path) (\(model.sampleCount) samples).")
            } catch {
                fputs("Warning: Failed to save model state: \(error.localizedDescription)\n", stderr)
            }
        }
        csvLogger?.close()
        smc.close()
        for src in signalSources {
            src.cancel()
        }
        fflush(stdout)
    }

    print("sys1-fan running | mode=\(opts.apply ? "APPLY (SMC write)" : "DRY-RUN (read-only)") | daemon=\(opts.daemon) | enabled=\(activeConfig.enabled) | profile=\(activeConfig.profile.rawValue) | interval=\(String(format: "%.1f", opts.interval))s")
    if !opts.daemon {
        print("Die(C) Peak   HS     Pwr    Pred\(controller.params.horizonSeconds)s  AppleRPM     Sys1CmdRPM   Mode  RMSE   State     Reason")
    }
    fflush(stdout)

    let startTime = Date()
    var prevSnapshot: TelemetrySnapshot? = nil

    while !shouldStop {
        let tickStart = Date()
        if let duration = opts.duration, tickStart.timeIntervalSince(startTime) >= duration {
            break
        }

        var controlChangedThisTick = false
        if opts.daemon {
            let currentMTime = store.controlModificationDate()
            if currentMTime != lastControlMTime {
                lastControlMTime = currentMTime
                let updated = store.loadControl(defaultProfile: activeConfig.profile)
                if updated.enabled != activeConfig.enabled {
                    controlChangedThisTick = true
                    if !updated.enabled {
                        if opts.apply {
                            smc.restoreAllFansToAuto()
                        }
                        isForcedActive = false
                        verifiedForcedReadback = false
                        print("[\(ISO8601DateFormatter().string(from: tickStart))] Paused via control.json; restored Apple AUTO mode.")
                    } else {
                        print("[\(ISO8601DateFormatter().string(from: tickStart))] Resumed via control.json (profile=\(updated.profile.rawValue)).")
                    }
                    fflush(stdout)
                }
                if updated.profile != activeConfig.profile {
                    controlChangedThisTick = true
                    controller = System1Controller(profile: updated.profile)
                    print("[\(ISO8601DateFormatter().string(from: tickStart))] Profile switched to \(updated.profile.rawValue).")
                    fflush(stdout)
                }
                activeConfig = updated
            }
        }

        guard let snap = collector.sample(at: tickStart) else {
            consecutiveReadFailures += 1
            fputs("Warning: Telemetry sample failed (\(consecutiveReadFailures)/3).\n", stderr)
            if opts.apply && consecutiveReadFailures >= 3 {
                fputs("Error: 3 consecutive SMC read failures in --apply mode. Restoring AUTO and exiting.\n", stderr)
                cleanup()
                return 1
            }
            Thread.sleep(forTimeInterval: opts.interval)
            continue
        }
        consecutiveReadFailures = 0

        let dt: Double
        if let prev = prevSnapshot {
            dt = max(0.1, snap.timestamp.timeIntervalSince(prev.timestamp))
            _ = model.observe(prev: prev, curr: snap)
        } else {
            dt = opts.interval
        }
        prevSnapshot = snap

        let modeString: String
        let targetRPMs: [Double]
        let reasonString: String
        let decisionForLog: ControlDecision?

        if opts.daemon && !activeConfig.enabled {
            if opts.apply && isForcedActive {
                smc.restoreAllFansToAuto()
                isForcedActive = false
                verifiedForcedReadback = false
            }
            modeString = "PAUSED"
            targetRPMs = snap.fans.map { $0.actualRPM }
            reasonString = "paused"
            decisionForLog = nil
        } else {
            let decision = controller.step(snapshot: snap, model: model, dt: dt)
            modeString = decision.mode.rawValue
            targetRPMs = decision.fanTargetRPMs
            reasonString = decision.reason
            decisionForLog = decision

            if opts.apply {
                switch decision.mode {
                case .autoIdle:
                    if isForcedActive {
                        smc.restoreAllFansToAuto()
                        isForcedActive = false
                        verifiedForcedReadback = false
                    }
                case .activeSystem1, .emergencyMax:
                    if isForcedActive && verifiedForcedReadback && snap.fans.contains(where: { !$0.forcedMode }) {
                        if tickStart.timeIntervalSince(lastModeResetWarnTime) > 10.0 {
                            fputs("Warning: thermalmonitord reset fan mode to AUTO; re-asserting forced mode.\n", stderr)
                            lastModeResetWarnTime = tickStart
                        }
                    }

                    for (i, rpm) in decision.fanTargetRPMs.enumerated() {
                        do {
                            try smc.setFanMode(index: i, forced: true)
                            try smc.setFanTargetRPM(index: i, rpm: rpm)
                        } catch {
                            fputs("Error writing fan F\(i): \(error.localizedDescription). Restoring AUTO.\n", stderr)
                            cleanup()
                            return 1
                        }
                    }
                    isForcedActive = true
                    if !verifiedForcedReadback {
                        let allForced = (0..<snap.fans.count).allSatisfy { (smc.readUInt8("F\($0)Md") ?? 0) != 0 }
                        if allForced {
                            verifiedForcedReadback = true
                        } else {
                            fputs("Warning: Fan mode readback did not confirm FORCED mode.\n", stderr)
                        }
                    }
                }
            }

            csvLogger?.log(snapshot: snap, decision: decision, model: model)
        }

        if opts.daemon {
            let modeChanged = (modeString != lastLoggedMode)
            if controlChangedThisTick || modeChanged || tickStart.timeIntervalSince(lastStatusWriteTime) >= 2.0 {
                writeStatus(snapshot: snap, mode: modeString, targetRPMs: targetRPMs, reason: reasonString)
            }

            if modeChanged || tickStart.timeIntervalSince(lastHeartbeatLogTime) >= 60.0 {
                let appleStr = snap.fans.map { String(format: "%.0f", $0.actualRPM) }.joined(separator: "/")
                let cmdStr = (modeString == "AUTO" || modeString == "PAUSED")
                    ? modeString
                    : targetRPMs.map { String(format: "%.0f", $0) }.joined(separator: "/")
                print(String(
                    format: "[%@] mode=%@ profile=%@ die=%.1fC peak=%.1fC hs=%.1fC pwr=%.1fW fans=%@->%@ rmse=%.2f reason=%@",
                    ISO8601DateFormatter().string(from: tickStart),
                    modeString, activeConfig.profile.rawValue,
                    snap.dieControlC, snap.cpuPeakC, snap.heatsinkC, snap.systemPowerW,
                    appleStr, cmdStr, model.dieRMSE, reasonString
                ))
                fflush(stdout)
                lastLoggedMode = modeString
                lastHeartbeatLogTime = tickStart
            }

            if opts.saveState && tickStart.timeIntervalSince(lastModelSaveTime) >= 300.0 {
                do {
                    try model.save(to: stateURL)
                    ConfigStore.restoreOwnership(of: stateURL, ownerUser: opts.ownerUser)
                    lastModelSaveTime = tickStart
                } catch {
                    fputs("Warning: Periodic model save failed: \(error.localizedDescription)\n", stderr)
                }
            }
        } else if let decision = decisionForLog {
            let appleStr = snap.fans.map { String(format: "%.0f", $0.actualRPM) }.joined(separator: "/")
            let cmdStr = decision.mode == .autoIdle
                ? "AUTO"
                : decision.fanTargetRPMs.map { String(format: "%.0f", $0) }.joined(separator: "/")

            let line = String(
                format: "%5.1fC %5.1fC %5.1fC %5.1fW  %5.1fC   %-12s %-12s %-5s %5.2f  %-9s %@",
                snap.dieControlC,
                snap.cpuPeakC,
                snap.heatsinkC,
                snap.systemPowerW,
                decision.predictedMaxDieC,
                (appleStr as NSString).utf8String!,
                (cmdStr as NSString).utf8String!,
                (decision.mode.rawValue as NSString).utf8String!,
                model.dieRMSE,
                (snap.thermalPressure.rawValue as NSString).utf8String!,
                decision.reason
            )
            print(line)
            fflush(stdout)
        }

        let elapsed = Date().timeIntervalSince(tickStart)
        let sleepRemaining = opts.interval - elapsed
        if sleepRemaining > 0.01 && !shouldStop {
            var remaining = sleepRemaining
            while remaining > 0.0 && !shouldStop {
                if let duration = opts.duration, Date().timeIntervalSince(startTime) >= duration {
                    shouldStop = true
                    break
                }
                let chunk = min(0.1, remaining)
                Thread.sleep(forTimeInterval: chunk)
                remaining -= chunk
            }
        }
    }

    cleanup()
    return 0
}

final class AtomicFlag {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        let v = value
        lock.unlock()
        return v
    }
}

func printCalibrationReport(
    hardwareModel: String,
    fanRangeText: String,
    samples: [OfflineSample],
    result: OfflineFitResult,
    savedTo: String?
) {
    let powers = samples.map { $0.systemPowerW }
    let dies = samples.map { $0.dieControlC }
    let minP = powers.min() ?? 0.0
    let maxP = powers.max() ?? 0.0
    let minD = dies.min() ?? 0.0
    let maxD = dies.max() ?? 0.0
    let td = result.model.thetaD
    let th = result.model.thetaH

    print("")
    print("=== Calibration Report ===")
    print("  Hardware:       \(hardwareModel)")
    print("  Fan range:      \(fanRangeText)")
    print("  Samples:        \(samples.count) (\(result.validTransitions) valid transitions)")
    print(String(format: "  Power span:     %.1f W .. %.1f W", minP, maxP))
    print(String(format: "  Die (comp) span:%.1f C .. %.1f C", minD, maxD))
    print(String(format: "  Die RMSE:       %.3f C -> %.3f C", result.initialDieRMSE, result.finalDieRMSE))
    print(String(format: "  Heatsink RMSE:  %.3f C -> %.3f C", result.initialHSRMSE, result.finalHSRMSE))
    print(String(format: "  thetaD:         [%.4f, %.4f, %.4f, %.4f]", td[0], td[1], td[2], td[3]))
    print(String(format: "  thetaH:         [%.4f, %.4f, %.4f]", th[0], th[1], th[2]))
    if let savedTo = savedTo {
        print("  Saved to:       \(savedTo)")
    } else {
        print("  Saved:          skipped (--no-save / --dry-run)")
    }
}

func runCalibrate(_ opts: CLIOptions) -> Int32 {
    let store = makeStore(opts)
    let outURL = opts.outPath.map { URL(fileURLWithPath: $0) } ?? store.modelStateURL
    let duration = max(5.0, opts.duration ?? 90.0)

    if opts.apply {
        guard geteuid() == 0 else {
            fputs("Error: --apply requires root privileges to sweep fans during calibration. Re-run with sudo or use --dry-run.\n", stderr)
            return 1
        }
        if let status = store.loadStatus(), isDaemonAlive(status), status.enabled {
            fputs("Background daemon is active. Run 'sys1-fan off' first so it doesn't fight calibration, then re-run (and 'sys1-fan on' when done).\n", stderr)
            return 1
        }
    }

    let smc = AppleSMCClient()
    do {
        try smc.open()
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 1
    }

    let collector = TelemetryCollector(smc: smc)
    let hwModel = TwoStateThermalModel.currentHardwareModel()

    let stopSignal = AtomicFlag()
    let signalQueue = DispatchQueue(label: "sys1-fan.calibrate.signals")
    var signalSources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
        source.setEventHandler {
            stopSignal.set(true)
        }
        source.resume()
        signalSources.append(source)
    }

    let stressActive = AtomicFlag()
    let stressStop = AtomicFlag()
    var stressThreads: [Thread] = []

    func startStressWorkers() {
        guard opts.stress, stressThreads.isEmpty else { return }
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount - 2)
        stressActive.set(true)
        print("Starting built-in FP CPU stress on \(cores) worker thread(s)...")
        for idx in 0..<cores {
            let t = Thread {
                var x = 1.0001 + Double(idx) * 0.0013
                var y = 0.9997
                while !stressStop.get() && stressActive.get() {
                    for _ in 0..<50_000 {
                        x = x * 1.0000001 + y * 0.0000002
                        y = y * 0.9999999 + sin(x) * 0.000001
                        if x > 1e6 || !x.isFinite { x = 1.0001 }
                        if y < -1e6 || !y.isFinite { y = 0.9997 }
                    }
                }
            }
            t.qualityOfService = .userInitiated
            t.start()
            stressThreads.append(t)
        }
    }

    func stopStressWorkers() {
        stressActive.set(false)
        stressStop.set(true)
        if !stressThreads.isEmpty {
            stressThreads.removeAll()
            print("Stopped CPU stress workers.")
        }
    }

    func cleanupHardware() {
        stopStressWorkers()
        if opts.apply {
            smc.restoreAllFansToAuto()
            print("Restored all fans to Apple Automatic mode.")
        }
        smc.close()
        for src in signalSources {
            src.cancel()
        }
        fflush(stdout)
    }

    print("sys1-fan calibrate | hw=\(hwModel) | duration=\(Int(duration))s | mode=\(opts.apply ? "APPLY (active fan sweep)" : "DRY-RUN (read-only)") | stress=\(opts.stress)")
    if !opts.stress {
        print("Tip: run your own workload during the load phase (15%-55%), or pass --stress for built-in excitation.")
    }
    fflush(stdout)

    var samples: [OfflineSample] = []
    var minSeenRPM = Double.infinity
    var maxSeenRPM = 0.0
    var lastPhase = ""
    let startTime = Date()
    let totalTicks = Int(duration.rounded())

    for tick in 0..<totalTicks {
        if stopSignal.get() { break }
        let tickStart = Date()
        let frac = Double(tick) / max(1.0, Double(totalTicks))

        let phase: String
        if frac < 0.15 {
            phase = "IDLE"
        } else if frac < 0.55 {
            phase = "LOAD"
        } else {
            phase = "COOL"
        }

        if phase != lastPhase {
            lastPhase = phase
            if phase == "IDLE" {
                print("[\(tick)/\(totalTicks)s] Phase 1/3: Idle baseline")
            } else if phase == "LOAD" {
                print("[\(tick)/\(totalTicks)s] Phase 2/3: Load window" + (opts.stress ? " (built-in CPU stress)" : " (start your workload now)"))
                startStressWorkers()
            } else {
                print("[\(tick)/\(totalTicks)s] Phase 3/3: Cooldown window")
                stopStressWorkers()
            }
            fflush(stdout)
        }

        if let snap = collector.sample(at: tickStart) {
            for fan in snap.fans {
                minSeenRPM = min(minSeenRPM, fan.minRPM)
                maxSeenRPM = max(maxSeenRPM, fan.maxRPM)
            }

            if opts.apply && !snap.fans.isEmpty {
                let targetNorm: Double
                if phase == "IDLE" {
                    targetNorm = 0.10
                } else if phase == "LOAD" {
                    let loadFrac = max(0.0, min(1.0, (frac - 0.15) / 0.40))
                    targetNorm = 0.20 + 0.65 * loadFrac
                } else {
                    targetNorm = 0.70
                }
                for fan in snap.fans {
                    let rpm = fan.minRPM + targetNorm * (fan.maxRPM - fan.minRPM)
                    do {
                        try smc.setFanMode(index: fan.index, forced: true)
                        try smc.setFanTargetRPM(index: fan.index, rpm: rpm)
                    } catch {
                        fputs("Error writing fan F\(fan.index): \(error.localizedDescription). Restoring AUTO.\n", stderr)
                        cleanupHardware()
                        return 1
                    }
                }
            }

            samples.append(OfflineSample(
                timestamp: snap.timestamp,
                dieControlC: snap.dieControlC,
                heatsinkC: snap.heatsinkC,
                ambientC: snap.ambientC,
                systemPowerW: snap.systemPowerW,
                rpmNorm: snap.averageNormalizedFanRPM,
                anyFanSpinning: snap.anyFanSpinning
            ))

            if tick % 5 == 0 || tick == totalTicks - 1 {
                let fanStr = snap.fans.map { String(format: "%.0f", $0.actualRPM) }.joined(separator: "/")
                let paddedPhase = phase.padding(toLength: 4, withPad: " ", startingAt: 0)
                print(String(
                    format: "  [%3d/%ds] %@ die=%5.1fC peak=%5.1fC hs=%5.1fC pwr=%5.1fW fans=%@",
                    tick + 1, totalTicks, paddedPhase, snap.dieControlC, snap.cpuPeakC, snap.heatsinkC, snap.systemPowerW, fanStr
                ))
                fflush(stdout)
            }
        }

        let elapsed = Date().timeIntervalSince(tickStart)
        let sleepLeft = 1.0 - elapsed
        if sleepLeft > 0.01 && !stopSignal.get() {
            var remaining = sleepLeft
            while remaining > 0.0 && !stopSignal.get() {
                let chunk = min(0.1, remaining)
                Thread.sleep(forTimeInterval: chunk)
                remaining -= chunk
            }
        }
    }

    cleanupHardware()

    guard samples.count >= 2 else {
        fputs("Error: Insufficient samples collected (\(samples.count)).\n", stderr)
        return 1
    }

    let elapsedSec = Date().timeIntervalSince(startTime)
    let result = TwoStateThermalModel.fitOffline(
        samples: samples,
        epochs: opts.epochs,
        hardwareModel: hwModel
    )

    var savedPath: String? = nil
    if opts.saveState {
        do {
            try result.model.save(to: outURL)
            ConfigStore.restoreOwnership(of: outURL, ownerUser: opts.ownerUser)
            savedPath = outURL.path
        } catch {
            fputs("Error saving model state: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    let fanRangeText = (minSeenRPM.isFinite && maxSeenRPM > 0)
        ? String(format: "%.0f .. %.0f RPM", minSeenRPM, maxSeenRPM)
        : "unknown (fanless or unavailable)"

    print("Collected \(samples.count) samples in \(String(format: "%.1f", elapsedSec))s.")
    printCalibrationReport(
        hardwareModel: hwModel,
        fanRangeText: fanRangeText,
        samples: samples,
        result: result,
        savedTo: savedPath
    )
    return 0
}

func runTrain(_ opts: CLIOptions, csvPath: String) -> Int32 {
    let store = makeStore(opts)
    let outURL = opts.outPath.map { URL(fileURLWithPath: $0) } ?? store.modelStateURL
    let hwModel = TwoStateThermalModel.currentHardwareModel()

    var minRPM = 2300.0
    var maxRPM = 6800.0
    var fanRangeText = "2300 .. 6800 RPM (default fallback)"

    let smc = AppleSMCClient()
    if (try? smc.open()) != nil {
        let count = smc.fanCount()
        var mins: [Double] = []
        var maxs: [Double] = []
        for i in 0..<count {
            if let f = smc.readFan(index: i) {
                mins.append(f.minRPM)
                maxs.append(f.maxRPM)
            }
        }
        smc.close()
        if let lo = mins.min(), let hi = maxs.max(), hi > lo {
            minRPM = lo
            maxRPM = hi
            fanRangeText = String(format: "%.0f .. %.0f RPM (detected)", minRPM, maxRPM)
        }
    }

    let samples: [OfflineSample]
    do {
        samples = try CSVLoader.loadSamples(from: csvPath, minRPM: minRPM, maxRPM: maxRPM)
    } catch {
        fputs("Error reading CSV '\(csvPath)': \(error.localizedDescription)\n", stderr)
        return 1
    }

    guard samples.count >= 2 else {
        fputs("Error: CSV '\(csvPath)' contained fewer than 2 valid rows.\n", stderr)
        return 1
    }

    let result = TwoStateThermalModel.fitOffline(
        samples: samples,
        epochs: opts.epochs,
        hardwareModel: hwModel
    )

    var savedPath: String? = nil
    if opts.saveState {
        do {
            try result.model.save(to: outURL)
            ConfigStore.restoreOwnership(of: outURL, ownerUser: opts.ownerUser)
            savedPath = outURL.path
        } catch {
            fputs("Error saving model state: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    printCalibrationReport(
        hardwareModel: hwModel,
        fanRangeText: fanRangeText,
        samples: samples,
        result: result,
        savedTo: savedPath
    )
    return 0
}

// MARK: - Entrypoint

switch parseArgs(CommandLine.arguments) {
case .failure(let err):
    fputs("Error: \(err.message)\n", stderr)
    exit(1)
case .success(let opts):
    switch opts.command {
    case .help:
        printUsage()
        exit(0)
    case .probe:
        exit(runProbe())
    case .reset:
        exit(runReset())
    case .toggle:
        exit(runSetEnabled(opts, enabled: nil))
    case .on:
        exit(runSetEnabled(opts, enabled: true))
    case .off:
        exit(runSetEnabled(opts, enabled: false))
    case .status:
        exit(runStatus(opts))
    case .calibrate:
        exit(runCalibrate(opts))
    case .train(let csvPath):
        exit(runTrain(opts, csvPath: csvPath))
    case .setProfile(let p):
        exit(runSetProfile(opts, profile: p))
    case .run:
        exit(runLoop(opts))
    }
}
