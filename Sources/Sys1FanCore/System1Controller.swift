import Foundation

public enum ControlProfile: String, CaseIterable, Codable {
    case balanced
    case performance
    case quiet

    public var parameters: ProfileParameters {
        switch self {
        case .balanced:
            return ProfileParameters(
                dieTargetC: 76.0,
                dieWarnC: 86.0,
                dieEmergencyC: 96.0,
                cpuPeakEmergencyC: 104.0,
                heatsinkTargetC: 58.0,
                wSoft: 1.0,
                wHard: 8.0,
                wHeatsink: 0.8,
                wAcoustic: 35.0,
                wDelta: 20.0,
                horizonSeconds: 12,
                rampUpMaxRPMPerSec: 650.0,
                rampDownMaxRPMPerSec: 180.0,
                engageDieC: 72.0,
                engagePredC: 77.0,
                engagePowerW: 30.0,
                releaseDieC: 63.0,
                releasePredC: 66.0,
                releasePowerW: 18.0,
                releaseHoldSeconds: 15.0,
                powerFloorScale: 1.0
            )
        case .performance:
            return ProfileParameters(
                dieTargetC: 68.0,
                dieWarnC: 78.0,
                dieEmergencyC: 92.0,
                cpuPeakEmergencyC: 101.0,
                heatsinkTargetC: 52.0,
                wSoft: 1.6,
                wHard: 12.0,
                wHeatsink: 1.2,
                wAcoustic: 12.0,
                wDelta: 12.0,
                horizonSeconds: 14,
                rampUpMaxRPMPerSec: 900.0,
                rampDownMaxRPMPerSec: 140.0,
                engageDieC: 65.0,
                engagePredC: 70.0,
                engagePowerW: 22.0,
                releaseDieC: 56.0,
                releasePredC: 60.0,
                releasePowerW: 14.0,
                releaseHoldSeconds: 20.0,
                powerFloorScale: 1.15
            )
        case .quiet:
            return ProfileParameters(
                dieTargetC: 82.0,
                dieWarnC: 90.0,
                dieEmergencyC: 97.0,
                cpuPeakEmergencyC: 105.0,
                heatsinkTargetC: 62.0,
                wSoft: 0.7,
                wHard: 7.0,
                wHeatsink: 0.6,
                wAcoustic: 65.0,
                wDelta: 30.0,
                horizonSeconds: 10,
                rampUpMaxRPMPerSec: 500.0,
                rampDownMaxRPMPerSec: 220.0,
                engageDieC: 78.0,
                engagePredC: 83.0,
                engagePowerW: 36.0,
                releaseDieC: 68.0,
                releasePredC: 71.0,
                releasePowerW: 20.0,
                releaseHoldSeconds: 12.0,
                powerFloorScale: 0.85
            )
        }
    }
}

public struct ProfileParameters: Equatable, Codable {
    public let dieTargetC: Double
    public let dieWarnC: Double
    public let dieEmergencyC: Double
    public let cpuPeakEmergencyC: Double
    public let heatsinkTargetC: Double
    public let wSoft: Double
    public let wHard: Double
    public let wHeatsink: Double
    public let wAcoustic: Double
    public let wDelta: Double
    public let horizonSeconds: Int
    public let rampUpMaxRPMPerSec: Double
    public let rampDownMaxRPMPerSec: Double
    public let engageDieC: Double
    public let engagePredC: Double
    public let engagePowerW: Double
    public let releaseDieC: Double
    public let releasePredC: Double
    public let releasePowerW: Double
    public let releaseHoldSeconds: Double
    public let powerFloorScale: Double
}

public enum ControlMode: String, Codable, Equatable {
    case autoIdle = "AUTO"
    case activeSystem1 = "SYS1"
    case emergencyMax = "EMRG"
}

public struct ControlDecision: Equatable {
    public let mode: ControlMode
    public let targetEffort: Double
    public let fanTargetRPMs: [Double]
    public let predictedMaxDieC: Double
    public let predictedEndDieC: Double
    public let dieSlopeCPerSec: Double
    public let powerSlopeWPerSec: Double
    public let reason: String

    public init(
        mode: ControlMode,
        targetEffort: Double,
        fanTargetRPMs: [Double],
        predictedMaxDieC: Double,
        predictedEndDieC: Double,
        dieSlopeCPerSec: Double,
        powerSlopeWPerSec: Double,
        reason: String
    ) {
        self.mode = mode
        self.targetEffort = targetEffort
        self.fanTargetRPMs = fanTargetRPMs
        self.predictedMaxDieC = predictedMaxDieC
        self.predictedEndDieC = predictedEndDieC
        self.dieSlopeCPerSec = dieSlopeCPerSec
        self.powerSlopeWPerSec = powerSlopeWPerSec
        self.reason = reason
    }
}

public final class System1Controller {
    public let profile: ControlProfile
    public let params: ProfileParameters

    private var smoothedDieC: Double?
    private var smoothedPowerW: Double?
    private var lastDieSlope: Double = 0.0
    private var lastPowerSlope: Double = 0.0

    private var currentMode: ControlMode = .autoIdle
    private var prevEffort: Double = 0.0
    private var prevFanRPMs: [Double] = []
    private var cooldownElapsed: Double = 0.0

    private static let emaTauSeconds = 1.5

    public init(profile: ControlProfile = .balanced) {
        self.profile = profile
        self.params = profile.parameters
    }

    public func step(
        snapshot: TelemetrySnapshot,
        model: TwoStateThermalModel,
        dt rawDt: Double
    ) -> ControlDecision {
        let dt = max(0.1, min(5.0, rawDt))

        // 1. Update EMAs and bounded derivative estimates
        let alpha = 1.0 - exp(-dt / Self.emaTauSeconds)
        let prevDieEMA = smoothedDieC
        let prevPowerEMA = smoothedPowerW

        let newDieEMA: Double
        if let prev = prevDieEMA {
            newDieEMA = prev + alpha * (snapshot.dieControlC - prev)
        } else {
            newDieEMA = snapshot.dieControlC
        }

        let newPowerEMA: Double
        if let prev = prevPowerEMA {
            newPowerEMA = prev + alpha * (snapshot.systemPowerW - prev)
        } else {
            newPowerEMA = snapshot.systemPowerW
        }

        if let prev = prevDieEMA {
            lastDieSlope = max(-20.0, min(20.0, (newDieEMA - prev) / dt))
        }
        if let prev = prevPowerEMA {
            lastPowerSlope = max(-80.0, min(80.0, (newPowerEMA - prev) / dt))
        }

        smoothedDieC = newDieEMA
        smoothedPowerW = newPowerEMA

        let predPowerW = max(snapshot.systemPowerW, newPowerEMA)

        // 2. Emergency ceiling check
        if snapshot.dieControlC >= params.dieEmergencyC
            || snapshot.cpuPeakC >= params.cpuPeakEmergencyC
            || snapshot.thermalPressure == .critical {
            currentMode = .emergencyMax
            cooldownElapsed = 0.0
            let fullRPMs = snapshot.fans.map { $0.maxRPM }
            let pred = model.predict(
                dieC: snapshot.dieControlC,
                heatsinkC: snapshot.heatsinkC,
                ambientC: snapshot.ambientC,
                powerW: predPowerW,
                powerRateWPerSec: lastPowerSlope,
                candidateEffort: 1.0,
                horizonSeconds: params.horizonSeconds
            )
            prevEffort = 1.0
            prevFanRPMs = fullRPMs
            let reason: String
            if snapshot.thermalPressure == .critical {
                reason = "critical_pressure"
            } else if snapshot.cpuPeakC >= params.cpuPeakEmergencyC && snapshot.dieControlC < params.dieEmergencyC {
                reason = "emergency_peak"
            } else {
                reason = "emergency_temp"
            }
            return ControlDecision(
                mode: .emergencyMax,
                targetEffort: 1.0,
                fanTargetRPMs: fullRPMs,
                predictedMaxDieC: pred.maxDieC,
                predictedEndDieC: pred.endDieC,
                dieSlopeCPerSec: lastDieSlope,
                powerSlopeWPerSec: lastPowerSlope,
                reason: reason
            )
        }

        // Baseline prediction at zero commanded effort (for engage/release gating)
        let predZero = model.predict(
            dieC: snapshot.dieControlC,
            heatsinkC: snapshot.heatsinkC,
            ambientC: snapshot.ambientC,
            powerW: predPowerW,
            powerRateWPerSec: lastPowerSlope,
            candidateEffort: 0.0,
            horizonSeconds: params.horizonSeconds
        )

        // 3. Grid search 21 candidate efforts u in 0.00, 0.05, ..., 1.00
        var bestEffort = 0.0
        var bestCost = Double.infinity

        for idx in 0...20 {
            let u = Double(idx) * 0.05
            let traj = model.predictTrajectory(
                dieC: snapshot.dieControlC,
                heatsinkC: snapshot.heatsinkC,
                ambientC: snapshot.ambientC,
                powerW: predPowerW,
                powerRateWPerSec: lastPowerSlope,
                candidateEffort: u,
                horizonSeconds: params.horizonSeconds
            )

            var cost = 0.0
            for k in 0..<traj.die.count {
                let dSoft = max(0.0, traj.die[k] - params.dieTargetC)
                let dHard = max(0.0, traj.die[k] - params.dieWarnC)
                let dHS = max(0.0, traj.heatsink[k] - params.heatsinkTargetC)
                cost += params.wSoft * dSoft * dSoft
                    + params.wHard * dHard * dHard
                    + params.wHeatsink * dHS * dHS
            }

            let deltaU = u - prevEffort
            cost += params.wAcoustic * u * u * u
                + params.wDelta * deltaU * deltaU

            if cost < bestCost {
                bestCost = cost
                bestEffort = u
            }
        }

        var reasons: [String] = []

        // 4. Leading-indicator floors
        var effortFloor = 0.0
        if predPowerW > 45.0 {
            let rawPwrFloor = max(0.0, min(0.75, (predPowerW - 35.0) / 65.0)) * params.powerFloorScale
            let pwrFloor = min(0.85, rawPwrFloor)
            if pwrFloor > effortFloor {
                effortFloor = pwrFloor
                reasons.append("power_ff")
            }
        }

        switch snapshot.thermalPressure {
        case .fair:
            if 0.25 > effortFloor {
                effortFloor = 0.25
                reasons.append("pressure_fair")
            }
        case .serious:
            if 0.55 > effortFloor {
                effortFloor = 0.55
                reasons.append("pressure_serious")
            }
        case .nominal, .critical:
            break
        }

        var targetEffort = max(bestEffort, effortFloor)

        if lastDieSlope > 1.5 && snapshot.dieControlC > 65.0 {
            let boost = min(0.25, 0.06 * (lastDieSlope - 1.5))
            targetEffort = min(1.0, targetEffort + boost)
            reasons.append("dTdt_boost")
        }

        targetEffort = max(0.0, min(1.0, targetEffort))

        // 5. Auto-mode handoff with hysteresis
        let shouldEngage = snapshot.dieControlC >= params.engageDieC
            || predZero.maxDieC >= params.engagePredC
            || snapshot.systemPowerW >= params.engagePowerW
            || snapshot.thermalPressure != .nominal

        let safeToRelease = snapshot.dieControlC < params.releaseDieC
            && predZero.maxDieC < params.releasePredC
            && snapshot.systemPowerW < params.releasePowerW
            && snapshot.thermalPressure == .nominal

        let wasAuto = (currentMode == .autoIdle)

        if currentMode == .autoIdle {
            if shouldEngage {
                currentMode = .activeSystem1
                cooldownElapsed = 0.0
                if reasons.isEmpty { reasons.append("mpc_engage") }
            } else {
                cooldownElapsed = 0.0
                prevEffort = 0.0
                prevFanRPMs = snapshot.fans.map { $0.actualRPM }
                return ControlDecision(
                    mode: .autoIdle,
                    targetEffort: 0.0,
                    fanTargetRPMs: snapshot.fans.map { $0.actualRPM },
                    predictedMaxDieC: predZero.maxDieC,
                    predictedEndDieC: predZero.endDieC,
                    dieSlopeCPerSec: lastDieSlope,
                    powerSlopeWPerSec: lastPowerSlope,
                    reason: "auto_idle"
                )
            }
        } else {
            // Coming from .activeSystem1 or .emergencyMax
            if currentMode == .emergencyMax {
                currentMode = .activeSystem1
            }
            if safeToRelease {
                cooldownElapsed += dt
                if cooldownElapsed >= params.releaseHoldSeconds {
                    currentMode = .autoIdle
                    cooldownElapsed = 0.0
                    prevEffort = 0.0
                    prevFanRPMs = snapshot.fans.map { $0.actualRPM }
                    return ControlDecision(
                        mode: .autoIdle,
                        targetEffort: 0.0,
                        fanTargetRPMs: snapshot.fans.map { $0.actualRPM },
                        predictedMaxDieC: predZero.maxDieC,
                        predictedEndDieC: predZero.endDieC,
                        dieSlopeCPerSec: lastDieSlope,
                        powerSlopeWPerSec: lastPowerSlope,
                        reason: "cooldown_release"
                    )
                }
                reasons.append(String(format: "cooldown_%.0fs", cooldownElapsed))
            } else {
                cooldownElapsed = 0.0
            }
        }

        // 6. Asymmetric slew-rate limiting per fan
        var commandedRPMs: [Double] = []
        commandedRPMs.reserveCapacity(snapshot.fans.count)
        let maxUp = params.rampUpMaxRPMPerSec * dt
        let maxDown = params.rampDownMaxRPMPerSec * dt

        for (i, fan) in snapshot.fans.enumerated() {
            let desiredRPM = fan.minRPM + targetEffort * (fan.maxRPM - fan.minRPM)
            let startRPM: Double
            if wasAuto || i >= prevFanRPMs.count {
                startRPM = max(fan.actualRPM, fan.minRPM)
            } else {
                startRPM = max(prevFanRPMs[i], fan.minRPM)
            }

            let slewed: Double
            if desiredRPM > startRPM {
                slewed = min(desiredRPM, startRPM + maxUp)
            } else {
                slewed = max(desiredRPM, startRPM - maxDown)
            }
            commandedRPMs.append(max(fan.minRPM, min(fan.maxRPM, slewed)))
        }

        // Effective effort after slew limit
        let appliedEffort: Double
        if let first = snapshot.fans.first, let firstCmd = commandedRPMs.first {
            let span = max(1.0, first.maxRPM - first.minRPM)
            appliedEffort = max(0.0, min(1.0, (firstCmd - first.minRPM) / span))
        } else {
            appliedEffort = targetEffort
        }

        let predApplied = model.predict(
            dieC: snapshot.dieControlC,
            heatsinkC: snapshot.heatsinkC,
            ambientC: snapshot.ambientC,
            powerW: predPowerW,
            powerRateWPerSec: lastPowerSlope,
            candidateEffort: appliedEffort,
            horizonSeconds: params.horizonSeconds
        )

        prevEffort = appliedEffort
        prevFanRPMs = commandedRPMs

        if reasons.isEmpty {
            reasons.append("mpc_opt")
        }

        return ControlDecision(
            mode: currentMode,
            targetEffort: appliedEffort,
            fanTargetRPMs: commandedRPMs,
            predictedMaxDieC: predApplied.maxDieC,
            predictedEndDieC: predApplied.endDieC,
            dieSlopeCPerSec: lastDieSlope,
            powerSlopeWPerSec: lastPowerSlope,
            reason: reasons.joined(separator: "+")
        )
    }
}
