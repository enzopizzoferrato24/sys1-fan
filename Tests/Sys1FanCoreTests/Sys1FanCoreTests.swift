import XCTest
import Foundation
@testable import Sys1FanCore

final class Sys1FanCoreTests: XCTestCase {

    // MARK: - 1. SMC ABI Layout & Codec

    func testSMCStructABILayout() {
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.stride, 80, "SMCKeyData_t must match Apple's 80-byte kernel ABI")
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.key), 0)
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.vers), 4)
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.pLimitData), 12)
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.keyInfo), 28)
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.result), 40)
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.status), 41)
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.data8), 42)
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.data32), 44)
        XCTAssertEqual(MemoryLayout<SMCKeyData_t>.offset(of: \.bytes), 48)

        // FourCC round-trip
        for key in ["#KEY", "F0Ac", "F0Tg", "F0Md", "TCMz", "PSTR", "flt "] {
            XCTAssertEqual(fromFourCC(fourCC(key)), key)
        }

        // float LE codec
        let sampleRPM: Float = 4250.5
        let encodedFloat = SMCCodec.encodeFloatLE(sampleRPM)
        XCTAssertEqual(encodedFloat.count, 4)
        let decodedFloat = SMCCodec.decodeFloat(type: "flt ", bytes: encodedFloat)
        XCTAssertNotNil(decodedFloat)
        XCTAssertEqual(decodedFloat!, Double(sampleRPM), accuracy: 1e-4)

        // ui8 codec
        let encodedU8 = SMCCodec.encodeUInt8(1)
        XCTAssertEqual(SMCCodec.decodeUInt8(type: "ui8 ", bytes: encodedU8), 1)
        XCTAssertEqual(SMCCodec.decodeUInt8(type: "ui8 ", bytes: SMCCodec.encodeUInt8(0)), 0)

        // fpe2 codec
        let encodedFPE2 = SMCCodec.encodeFPE2(3456.25)
        XCTAssertEqual(SMCCodec.decodeFloat(type: "fpe2", bytes: encodedFPE2)!, 3456.25, accuracy: 0.25)
    }

    // MARK: - 2. Two-State Thermal Model RLS Convergence

    func testTwoStateThermalModelRLSConvergence() {
        // True synthetic Mac thermal plant with perturbed parameters relative to defaults
        let trueThetaD = [0.120, 0.165, 0.065, 0.02]
        let trueThetaH = [0.028, 0.082, 0.01]
        let ambient = 24.0

        let model = TwoStateThermalModel()
        var td = 45.0
        var th = 36.0
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

        func makeSnapshot(t: TimeInterval, td: Double, th: Double, power: Double, rpm: Double) -> TelemetrySnapshot {
            let fan0 = FanReading(index: 0, actualRPM: rpm, minRPM: 2317, maxRPM: 6800, targetRPM: rpm, forcedMode: true)
            let fan1 = FanReading(index: 1, actualRPM: rpm, minRPM: 2317, maxRPM: 6800, targetRPM: rpm, forcedMode: true)
            return TelemetrySnapshot(
                timestamp: baseTime.addingTimeInterval(t),
                cpuPeakC: td,
                cpuMeanC: td - 3.0,
                gpuPeakC: td - 6.0,
                dieControlC: td,
                heatsinkC: th,
                ambientC: ambient,
                systemPowerW: power,
                cpuPowerW: power * 0.7,
                thermalPressure: .nominal,
                fans: [fan0, fan1]
            )
        }

        var prev = makeSnapshot(t: 0, td: td, th: th, power: 15.0, rpm: 2317.0)
        var earlyErrors: [Double] = []
        var lateErrors: [Double] = []

        for sec in 1...120 {
            let phase = sec % 40
            let power = phase < 20 ? 68.0 : 12.0
            let rpm = phase < 10 ? 2317.0 : (phase < 25 ? 5800.0 : 2800.0)
            let uEff = TwoStateThermalModel.effectiveCoolingEffort(
                rpmNorm: prev.averageNormalizedFanRPM,
                spinning: prev.anyFanSpinning
            )

            let dTd = trueThetaD[0] * prev.systemPowerW
                - trueThetaD[1] * (td - th)
                - trueThetaD[2] * uEff * (td - ambient)
                + trueThetaD[3]
            let dTh = trueThetaH[0] * (td - th)
                - trueThetaH[1] * uEff * (th - ambient)
                + trueThetaH[2]

            td = max(ambient, min(115.0, td + dTd))
            th = max(ambient, min(95.0, th + dTh))

            let curr = makeSnapshot(t: Double(sec), td: td, th: th, power: power, rpm: rpm)
            if let err = model.observe(prev: prev, curr: curr) {
                if sec <= 15 {
                    earlyErrors.append(abs(err.dieError))
                } else if sec >= 90 {
                    lateErrors.append(abs(err.dieError))
                }
            }
            prev = curr
        }

        let earlyMAE = earlyErrors.reduce(0.0, +) / Double(max(1, earlyErrors.count))
        let lateMAE = lateErrors.reduce(0.0, +) / Double(max(1, lateErrors.count))

        XCTAssertLessThan(lateMAE, earlyMAE, "Online RLS must reduce prediction error over 120s (early=\(earlyMAE), late=\(lateMAE))")
        XCTAssertEqual(model.sampleCount, 120)

        // Verify physical bounds
        XCTAssertGreaterThanOrEqual(model.thetaD[0], 0.02)
        XCTAssertLessThanOrEqual(model.thetaD[0], 0.35)
        XCTAssertGreaterThanOrEqual(model.thetaD[1], 0.02)
        XCTAssertLessThanOrEqual(model.thetaD[1], 0.45)
        XCTAssertGreaterThanOrEqual(model.thetaD[2], 0.004)
        XCTAssertLessThanOrEqual(model.thetaD[2], 0.18)
        XCTAssertGreaterThanOrEqual(model.thetaH[0], 0.004)
        XCTAssertLessThanOrEqual(model.thetaH[0], 0.15)
        XCTAssertGreaterThanOrEqual(model.thetaH[1], 0.003)
        XCTAssertLessThanOrEqual(model.thetaH[1], 0.18)

        // Large dt (sleep/wake) must be safely ignored
        let sleepWakeSnap = makeSnapshot(t: 500.0, td: 35.0, th: 30.0, power: 10.0, rpm: 2317.0)
        XCTAssertNil(model.observe(prev: prev, curr: sleepWakeSnap))
        XCTAssertEqual(model.sampleCount, 120)
    }

    // MARK: - 3. Closed-Loop Preemptive vs Reactive Control

    func testSystem1ControllerPreemptiveVsReactive() {
        let model = TwoStateThermalModel()
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        let minRPM = 2317.0
        let maxRPM = 6800.0
        let ambient = 24.0

        func stepPlant(td: inout Double, th: inout Double, power: Double, rpm: Double) {
            let uEff = TwoStateThermalModel.effectiveCoolingEffort(
                rpmNorm: (rpm - minRPM) / (maxRPM - minRPM),
                spinning: rpm > 100.0
            )
            let dTd = model.thetaD[0] * power
                - model.thetaD[1] * (td - th)
                - model.thetaD[2] * uEff * (td - ambient)
                + model.thetaD[3]
            let dTh = model.thetaH[0] * (td - th)
                - model.thetaH[1] * uEff * (th - ambient)
                + model.thetaH[2]
            td = max(ambient, min(115.0, td + dTd))
            th = max(ambient, min(95.0, th + dTh))
        }

        // Simulation A: System 1 controller
        let sys1 = System1Controller(profile: .balanced)
        var tdSys1 = 52.0
        var thSys1 = 38.0
        var rpmSys1 = minRPM
        var peakSys1 = tdSys1
        var preemptiveRampSeen = false
        var releasedToAuto = false
        var prevRPM = rpmSys1

        for sec in 0..<85 {
            let power = (sec >= 5 && sec < 35) ? 75.0 : 10.0
            let fan0 = FanReading(index: 0, actualRPM: rpmSys1, minRPM: minRPM, maxRPM: maxRPM, targetRPM: rpmSys1, forcedMode: true)
            let fan1 = FanReading(index: 1, actualRPM: rpmSys1, minRPM: minRPM, maxRPM: maxRPM, targetRPM: rpmSys1, forcedMode: true)
            let snap = TelemetrySnapshot(
                timestamp: baseTime.addingTimeInterval(Double(sec)),
                cpuPeakC: tdSys1,
                cpuMeanC: tdSys1 - 2.0,
                gpuPeakC: tdSys1 - 5.0,
                dieControlC: tdSys1,
                heatsinkC: thSys1,
                ambientC: ambient,
                systemPowerW: power,
                cpuPowerW: power * 0.75,
                thermalPressure: .nominal,
                fans: [fan0, fan1]
            )

            let decision = sys1.step(snapshot: snap, model: model, dt: 1.0)
            let cmdRPM = decision.fanTargetRPMs[0]

            // Check asymmetric slew limits during active System 1 mode
            if decision.mode == .activeSystem1 && sec >= 6 {
                let delta = cmdRPM - prevRPM
                XCTAssertLessThanOrEqual(delta, sys1.params.rampUpMaxRPMPerSec + 1.0, "Ramp-up slew limit violated at t=\(sec)")
                XCTAssertGreaterThanOrEqual(delta, -sys1.params.rampDownMaxRPMPerSec - 1.0, "Ramp-down slew limit violated at t=\(sec)")
            }

            if tdSys1 < 85.0 && cmdRPM > minRPM + 500.0 && sec >= 5 && sec < 35 {
                preemptiveRampSeen = true
            }
            if sec > 40 && decision.mode == .autoIdle {
                releasedToAuto = true
            }

            rpmSys1 = cmdRPM
            prevRPM = cmdRPM
            stepPlant(td: &tdSys1, th: &thSys1, power: power, rpm: rpmSys1)
            peakSys1 = max(peakSys1, tdSys1)
        }

        // Simulation B: Apple-like delayed reactive baseline
        var tdApple = 52.0
        var thApple = 38.0
        var rpmApple = minRPM
        var peakApple = tdApple

        for sec in 0..<85 {
            let power = (sec >= 5 && sec < 35) ? 75.0 : 10.0
            let targetApple: Double
            if tdApple < 88.0 {
                targetApple = minRPM
            } else {
                let frac = min(1.0, (tdApple - 88.0) / 14.0)
                targetApple = minRPM + frac * (maxRPM - minRPM)
            }
            // Slow reactive ramp (~280 RPM/s)
            if targetApple > rpmApple {
                rpmApple = min(targetApple, rpmApple + 280.0)
            } else {
                rpmApple = max(targetApple, rpmApple - 220.0)
            }
            stepPlant(td: &tdApple, th: &thApple, power: power, rpm: rpmApple)
            peakApple = max(peakApple, tdApple)
        }

        XCTAssertTrue(preemptiveRampSeen, "System 1 must ramp preemptively before die reaches 85 C")
        XCTAssertLessThan(peakSys1, peakApple, "System 1 must achieve lower peak die temp (sys1=\(peakSys1), apple=\(peakApple))")
        XCTAssertTrue(releasedToAuto, "System 1 must release back to .autoIdle after cooldown hold window")

        // Emergency check: critical pressure forces 100% maxRPM immediately
        let emrgFan = FanReading(index: 0, actualRPM: minRPM, minRPM: minRPM, maxRPM: maxRPM, targetRPM: minRPM, forcedMode: false)
        let critSnap = TelemetrySnapshot(
            timestamp: baseTime.addingTimeInterval(100),
            cpuPeakC: 70.0,
            cpuMeanC: 68.0,
            gpuPeakC: 60.0,
            dieControlC: 70.0,
            heatsinkC: 48.0,
            ambientC: ambient,
            systemPowerW: 40.0,
            cpuPowerW: 30.0,
            thermalPressure: .critical,
            fans: [emrgFan]
        )
        let critDecision = sys1.step(snapshot: critSnap, model: model, dt: 1.0)
        XCTAssertEqual(critDecision.mode, .emergencyMax)
        XCTAssertEqual(critDecision.fanTargetRPMs[0], maxRPM, accuracy: 0.1)

        // Emergency check: die >= emergency temp forces 100% maxRPM immediately
        let hotSnap = TelemetrySnapshot(
            timestamp: baseTime.addingTimeInterval(101),
            cpuPeakC: 96.0,
            cpuMeanC: 90.0,
            gpuPeakC: 75.0,
            dieControlC: 96.0,
            heatsinkC: 58.0,
            ambientC: ambient,
            systemPowerW: 50.0,
            cpuPowerW: 40.0,
            thermalPressure: .nominal,
            fans: [emrgFan]
        )
        let hotDecision = sys1.step(snapshot: hotSnap, model: model, dt: 1.0)
        XCTAssertEqual(hotDecision.mode, .emergencyMax)
        XCTAssertEqual(hotDecision.fanTargetRPMs[0], maxRPM, accuracy: 0.1)
    }

    // MARK: - 4. Composite & Peak Emergency Thresholds

    func testCompositeAndPeakEmergencyThresholds() {
        let model = TwoStateThermalModel()
        let controller = System1Controller(profile: .balanced)
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        let minRPM = 2317.0
        let maxRPM = 6800.0
        let fan = FanReading(index: 0, actualRPM: minRPM, minRPM: minRPM, maxRPM: maxRPM, targetRPM: minRPM, forcedMode: false)

        // Typical moderate load on M2 Max: mean 85C, single-core peak 98C => composite 89.55C
        let cpuMean = 85.0
        let cpuPeak = 98.0
        let composite = 0.65 * cpuMean + 0.35 * cpuPeak
        XCTAssertEqual(composite, 89.55, accuracy: 0.01)

        let modSnap = TelemetrySnapshot(
            timestamp: baseTime,
            cpuPeakC: cpuPeak,
            cpuMeanC: cpuMean,
            gpuPeakC: 77.0,
            dieControlC: composite,
            heatsinkC: 59.0,
            ambientC: 22.0,
            systemPowerW: 38.0,
            cpuPowerW: 34.0,
            thermalPressure: .nominal,
            fans: [fan]
        )

        let modDecision = controller.step(snapshot: modSnap, model: model, dt: 1.0)
        XCTAssertEqual(modDecision.mode, .activeSystem1, "Composite 89.55C with peak 98C must modulate in SYS1, not EMRG")
        XCTAssertGreaterThan(modDecision.fanTargetRPMs[0], minRPM)
        XCTAssertLessThan(modDecision.fanTargetRPMs[0], maxRPM)

        // Raw single-core peak >= 104C (even when composite < 96C) must trigger emergency_peak
        let spikeMean = 88.0
        let spikePeak = 105.0
        let spikeComposite = 0.65 * spikeMean + 0.35 * spikePeak // 93.95C < 96C
        let spikeSnap = TelemetrySnapshot(
            timestamp: baseTime.addingTimeInterval(1.0),
            cpuPeakC: spikePeak,
            cpuMeanC: spikeMean,
            gpuPeakC: 78.0,
            dieControlC: spikeComposite,
            heatsinkC: 60.0,
            ambientC: 22.0,
            systemPowerW: 42.0,
            cpuPowerW: 38.0,
            thermalPressure: .nominal,
            fans: [fan]
        )

        let spikeDecision = controller.step(snapshot: spikeSnap, model: model, dt: 1.0)
        XCTAssertEqual(spikeDecision.mode, .emergencyMax)
        XCTAssertEqual(spikeDecision.reason, "emergency_peak")
        XCTAssertEqual(spikeDecision.fanTargetRPMs[0], maxRPM, accuracy: 0.1)
    }

    // MARK: - 5. ControlConfig & DaemonStatus Persistence

    func testControlConfigAndDaemonStatusPersistence() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sys1_fan_cfg_test_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ConfigStore(configDir: tmpDir)

        // Missing file returns default enabled=true, balanced
        let initial = store.loadControl()
        XCTAssertTrue(initial.enabled)
        XCTAssertEqual(initial.profile, .balanced)

        // Save, reload, toggle off, switch profile
        let paused = ControlConfig(enabled: false, profile: .performance, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        try store.saveControl(paused)
        let loaded = store.loadControl()
        XCTAssertFalse(loaded.enabled)
        XCTAssertEqual(loaded.profile, .performance)
        XCTAssertNotNil(store.controlModificationDate())

        // Corrupt JSON gracefully falls back to safe default enabled=true
        try Data("{bad json".utf8).write(to: store.controlURL)
        let fallback = store.loadControl(defaultProfile: .quiet)
        XCTAssertTrue(fallback.enabled)
        XCTAssertEqual(fallback.profile, .quiet)

        // DaemonStatus round-trip and freshness check
        let freshStatus = DaemonStatus(
            timestamp: Date(),
            daemonPID: 12345,
            enabled: true,
            profile: .balanced,
            mode: "SYS1",
            dieControlC: 84.5,
            cpuPeakC: 91.2,
            heatsinkC: 56.8,
            systemPowerW: 36.4,
            fanActualRPMs: [3500, 3700],
            fanTargetRPMs: [3900, 3900],
            rlsDieRMSE: 1.92,
            rlsSamples: 1000,
            reason: "mpc_opt"
        )
        store.saveStatus(freshStatus)
        let reloadedStatus = store.loadStatus()
        XCTAssertNotNil(reloadedStatus)
        XCTAssertTrue(reloadedStatus!.isFresh)
        XCTAssertEqual(reloadedStatus!.mode, "SYS1")
        XCTAssertEqual(reloadedStatus!.daemonPID, 12345)

        let staleStatus = DaemonStatus(
            timestamp: Date().addingTimeInterval(-30),
            daemonPID: 12345,
            enabled: true,
            profile: .balanced,
            mode: "SYS1",
            dieControlC: 80.0,
            cpuPeakC: 86.0,
            heatsinkC: 55.0,
            systemPowerW: 30.0,
            fanActualRPMs: [2317, 2500],
            fanTargetRPMs: [2317, 2500],
            rlsDieRMSE: 2.0,
            rlsSamples: 50,
            reason: "mpc_opt"
        )
        XCTAssertFalse(staleStatus.isFresh)
    }

    // MARK: - 6. Offline Training & CSV Loading

    func testOfflineTrainingAndCSVLoading() throws {
        let tmpCSV = FileManager.default.temporaryDirectory
            .appendingPathComponent("sys1_fan_train_test_\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: tmpCSV) }

        let logger = try CSVLogger(path: tmpCSV.path)
        let dummyModel = TwoStateThermalModel()
        let trueThetaD = [0.125, 0.175, 0.068, 0.01]
        let trueThetaH = [0.030, 0.085, 0.005]
        let ambient = 23.0
        let minRPM = 2317.0
        let maxRPM = 6800.0

        var td = 50.0
        var th = 38.0
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

        for sec in 0..<120 {
            let phase = sec % 40
            let power = phase < 20 ? 55.0 : 12.0
            let rpm = phase < 10 ? 2317.0 : (phase < 25 ? 5400.0 : 2800.0)
            let fan0 = FanReading(index: 0, actualRPM: rpm, minRPM: minRPM, maxRPM: maxRPM, targetRPM: rpm, forcedMode: true)
            let fan1 = FanReading(index: 1, actualRPM: rpm, minRPM: minRPM, maxRPM: maxRPM, targetRPM: rpm, forcedMode: true)
            let snap = TelemetrySnapshot(
                timestamp: baseTime.addingTimeInterval(Double(sec)),
                cpuPeakC: td + 4.0,
                cpuMeanC: td - 2.0,
                gpuPeakC: td - 8.0,
                dieControlC: td,
                heatsinkC: th,
                ambientC: ambient,
                systemPowerW: power,
                cpuPowerW: power * 0.7,
                thermalPressure: .nominal,
                fans: [fan0, fan1]
            )
            let decision = ControlDecision(
                mode: .activeSystem1,
                targetEffort: (rpm - minRPM) / (maxRPM - minRPM),
                fanTargetRPMs: [rpm, rpm],
                predictedMaxDieC: td + 1.0,
                predictedEndDieC: td,
                dieSlopeCPerSec: 0.0,
                powerSlopeWPerSec: 0.0,
                reason: "test"
            )
            logger.log(snapshot: snap, decision: decision, model: dummyModel)

            let uEff = TwoStateThermalModel.effectiveCoolingEffort(
                rpmNorm: (rpm - minRPM) / (maxRPM - minRPM),
                spinning: true
            )
            let dTd = trueThetaD[0] * power
                - trueThetaD[1] * (td - th)
                - trueThetaD[2] * uEff * (td - ambient)
                + trueThetaD[3]
            let dTh = trueThetaH[0] * (td - th)
                - trueThetaH[1] * uEff * (th - ambient)
                + trueThetaH[2]
            td = max(ambient, min(110.0, td + dTd))
            th = max(ambient, min(90.0, th + dTh))
        }
        logger.close()

        let samples = try CSVLoader.loadSamples(from: tmpCSV.path, minRPM: minRPM, maxRPM: maxRPM)
        XCTAssertEqual(samples.count, 120)

        let result = TwoStateThermalModel.fitOffline(samples: samples, epochs: 5)
        XCTAssertGreaterThan(result.validTransitions, 100)
        XCTAssertLessThan(result.finalDieRMSE, result.initialDieRMSE)
        XCTAssertNotNil(result.model.state.hardwareModel)
    }

    // MARK: - 7. Model State Persistence Round-Trip

    func testModelStatePersistenceRoundTrip() throws {
        let model = TwoStateThermalModel()
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        let f = FanReading(index: 0, actualRPM: 3500, minRPM: 2317, maxRPM: 6800, targetRPM: 3500, forcedMode: true)
        let prev = TelemetrySnapshot(
            timestamp: baseTime,
            cpuPeakC: 60.0, cpuMeanC: 56.0, gpuPeakC: 52.0, dieControlC: 60.0,
            heatsinkC: 44.0, ambientC: 24.0, systemPowerW: 42.0, cpuPowerW: 30.0,
            thermalPressure: .nominal, fans: [f]
        )
        let curr = TelemetrySnapshot(
            timestamp: baseTime.addingTimeInterval(1.0),
            cpuPeakC: 61.5, cpuMeanC: 57.0, gpuPeakC: 53.0, dieControlC: 61.5,
            heatsinkC: 44.4, ambientC: 24.0, systemPowerW: 44.0, cpuPowerW: 31.0,
            thermalPressure: .nominal, fans: [f]
        )
        model.observe(prev: prev, curr: curr)

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sys1_fan_model_test_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        try model.save(to: tmpURL)
        let loaded = try TwoStateThermalModel.load(from: tmpURL)

        XCTAssertEqual(loaded.state.sampleCount, model.state.sampleCount)
        XCTAssertEqual(loaded.state.forgettingFactor, model.state.forgettingFactor)
        XCTAssertEqual(loaded.state.dieRMSE, model.state.dieRMSE, accuracy: 1e-9)
        XCTAssertEqual(loaded.state.heatsinkRMSE, model.state.heatsinkRMSE, accuracy: 1e-9)

        for i in 0..<4 {
            XCTAssertEqual(loaded.state.thetaD[i], model.state.thetaD[i], accuracy: 1e-9)
            for j in 0..<4 {
                XCTAssertEqual(loaded.state.covD[i][j], model.state.covD[i][j], accuracy: 1e-9)
            }
        }
        for i in 0..<3 {
            XCTAssertEqual(loaded.state.thetaH[i], model.state.thetaH[i], accuracy: 1e-9)
            for j in 0..<3 {
                XCTAssertEqual(loaded.state.covH[i][j], model.state.covH[i][j], accuracy: 1e-9)
            }
        }
    }
}
