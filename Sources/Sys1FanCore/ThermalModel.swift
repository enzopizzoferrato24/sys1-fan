import Foundation
import Darwin

public struct OfflineSample: Equatable {
    public let timestamp: Date
    public let dieControlC: Double
    public let heatsinkC: Double
    public let ambientC: Double
    public let systemPowerW: Double
    public let rpmNorm: Double
    public let anyFanSpinning: Bool

    public init(
        timestamp: Date,
        dieControlC: Double,
        heatsinkC: Double,
        ambientC: Double,
        systemPowerW: Double,
        rpmNorm: Double,
        anyFanSpinning: Bool
    ) {
        self.timestamp = timestamp
        self.dieControlC = dieControlC
        self.heatsinkC = heatsinkC
        self.ambientC = ambientC
        self.systemPowerW = systemPowerW
        self.rpmNorm = rpmNorm
        self.anyFanSpinning = anyFanSpinning
    }
}

public struct OfflineFitResult {
    public let model: TwoStateThermalModel
    public let initialDieRMSE: Double
    public let finalDieRMSE: Double
    public let initialHSRMSE: Double
    public let finalHSRMSE: Double
    public let validTransitions: Int
}

public struct ModelState: Codable, Equatable {
    public var hardwareModel: String?
    public var thetaD: [Double] // [powerGain, dieToHS, fanCooling, bias]
    public var thetaH: [Double] // [dieToHS, fanCooling, bias]
    public var covD: [[Double]] // 4x4 covariance
    public var covH: [[Double]] // 3x3 covariance
    public var forgettingFactor: Double
    public var dieRMSE: Double
    public var heatsinkRMSE: Double
    public var sampleCount: Int
    public var lastUpdated: Date?

    public init(
        hardwareModel: String? = nil,
        thetaD: [Double],
        thetaH: [Double],
        covD: [[Double]],
        covH: [[Double]],
        forgettingFactor: Double,
        dieRMSE: Double,
        heatsinkRMSE: Double,
        sampleCount: Int,
        lastUpdated: Date?
    ) {
        self.hardwareModel = hardwareModel
        self.thetaD = thetaD
        self.thetaH = thetaH
        self.covD = covD
        self.covH = covH
        self.forgettingFactor = forgettingFactor
        self.dieRMSE = dieRMSE
        self.heatsinkRMSE = heatsinkRMSE
        self.sampleCount = sampleCount
        self.lastUpdated = lastUpdated
    }
}

public struct ThermalPrediction: Equatable {
    public let maxDieC: Double
    public let endDieC: Double
    public let maxHeatsinkC: Double
    public let trajectoryDieC: [Double]
}

public final class TwoStateThermalModel {
    private static let dieMinBounds: [Double] = [0.02, 0.02, 0.004, -0.5]
    private static let dieMaxBounds: [Double] = [0.35, 0.45, 0.18, 0.5]
    private static let hsMinBounds: [Double] = [0.004, 0.003, -0.2]
    private static let hsMaxBounds: [Double] = [0.15, 0.18, 0.2]
    private static let minCovDiag = 1e-6
    private static let maxCovDiag = 1.0

    public private(set) var state: ModelState

    public var thetaD: [Double] { state.thetaD }
    public var thetaH: [Double] { state.thetaH }
    public var dieRMSE: Double { state.dieRMSE }
    public var heatsinkRMSE: Double { state.heatsinkRMSE }
    public var sampleCount: Int { state.sampleCount }

    public init(state: ModelState? = nil) {
        if let state = state,
           state.thetaD.count == 4,
           state.thetaH.count == 3,
           state.covD.count == 4,
           state.covH.count == 3 {
            self.state = state
        } else {
            // Physics-informed starting prior for Apple Silicon active-cooled Macs;
            // adapts automatically online via RLS or offline via `calibrate` / `train`.
            self.state = ModelState(
                hardwareModel: Self.currentHardwareModel(),
                thetaD: [0.095, 0.140, 0.050, 0.0],
                thetaH: [0.022, 0.068, 0.0],
                covD: Self.diagonalMatrix(size: 4, value: 0.05),
                covH: Self.diagonalMatrix(size: 3, value: 0.05),
                forgettingFactor: 0.995,
                dieRMSE: 0.0,
                heatsinkRMSE: 0.0,
                sampleCount: 0,
                lastUpdated: nil
            )
        }
    }

    public static func currentHardwareModel() -> String {
        var size: Int = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else {
            return "UnknownMac"
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            return "UnknownMac"
        }
        return String(cString: buffer)
    }

    public static func fitOffline(
        samples: [OfflineSample],
        epochs: Int = 5,
        hardwareModel: String? = nil
    ) -> OfflineFitResult {
        _ = epochs // Kept for API compatibility; offline fit uses closed-form MAP ridge regression.
        let prior = TwoStateThermalModel()
        let initialEval = evaluateRMSE(thetaD: prior.thetaD, thetaH: prior.thetaH, samples: samples)

        let regD: [Double] = [500.0, 500.0, 2000.0, 50.0]
        let regH: [Double] = [500.0, 2000.0, 50.0]

        var aD = diagonalMatrix(size: 4, value: 0.0)
        var bD = Array(repeating: 0.0, count: 4)
        for i in 0..<4 {
            aD[i][i] = regD[i]
            bD[i] = regD[i] * prior.thetaD[i]
        }

        var aH = diagonalMatrix(size: 3, value: 0.0)
        var bH = Array(repeating: 0.0, count: 3)
        for i in 0..<3 {
            aH[i][i] = regH[i]
            bH[i] = regH[i] * prior.thetaH[i]
        }

        var validCount = 0
        if samples.count >= 2 {
            for i in 1..<samples.count {
                let prev = samples[i - 1]
                let curr = samples[i]
                let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
                guard dt >= 0.2 && dt <= 5.0 else { continue }
                guard isValidSample(prev), isValidSample(curr) else { continue }

                let uEff = effectiveCoolingEffort(rpmNorm: prev.rpmNorm, spinning: prev.anyFanSpinning)
                let phiD: [Double] = [prev.systemPowerW, -(prev.dieControlC - prev.heatsinkC), -uEff * (prev.dieControlC - prev.ambientC), 1.0]
                let yD = (curr.dieControlC - prev.dieControlC) / dt

                let phiH: [Double] = [prev.dieControlC - prev.heatsinkC, -uEff * (prev.heatsinkC - prev.ambientC), 1.0]
                let yH = (curr.heatsinkC - prev.heatsinkC) / dt

                for r in 0..<4 {
                    bD[r] += phiD[r] * yD
                    for c in 0..<4 {
                        aD[r][c] += phiD[r] * phiD[c]
                    }
                }
                for r in 0..<3 {
                    bH[r] += phiH[r] * yH
                    for c in 0..<3 {
                        aH[r][c] += phiH[r] * phiH[c]
                    }
                }
                validCount += 1
            }
        }

        var solvedD = prior.thetaD
        if let rawD = solveLinearSystem(A: aD, b: bD) {
            solvedD = (0..<4).map { max(dieMinBounds[$0], min(dieMaxBounds[$0], rawD[$0])) }
        }

        var solvedH = prior.thetaH
        if let rawH = solveLinearSystem(A: aH, b: bH) {
            solvedH = (0..<3).map { max(hsMinBounds[$0], min(hsMaxBounds[$0], rawH[$0])) }
        }

        // Guard against degenerate/clamped solutions increasing error
        let dieEval = evaluateRMSE(thetaD: solvedD, thetaH: prior.thetaH, samples: samples)
        if validCount == 0 || dieEval.dieRMSE > initialEval.dieRMSE {
            solvedD = prior.thetaD
        }
        let hsEval = evaluateRMSE(thetaD: prior.thetaD, thetaH: solvedH, samples: samples)
        if validCount == 0 || hsEval.hsRMSE > initialEval.hsRMSE {
            solvedH = prior.thetaH
        }

        let finalEval = evaluateRMSE(thetaD: solvedD, thetaH: solvedH, samples: samples)
        let fitState = ModelState(
            hardwareModel: hardwareModel ?? currentHardwareModel(),
            thetaD: solvedD,
            thetaH: solvedH,
            covD: diagonalMatrix(size: 4, value: 0.02),
            covH: diagonalMatrix(size: 3, value: 0.02),
            forgettingFactor: 0.995,
            dieRMSE: finalEval.dieRMSE,
            heatsinkRMSE: finalEval.hsRMSE,
            sampleCount: validCount,
            lastUpdated: samples.last?.timestamp ?? Date()
        )
        let model = TwoStateThermalModel(state: fitState)

        return OfflineFitResult(
            model: model,
            initialDieRMSE: initialEval.dieRMSE,
            finalDieRMSE: finalEval.dieRMSE,
            initialHSRMSE: initialEval.hsRMSE,
            finalHSRMSE: finalEval.hsRMSE,
            validTransitions: validCount
        )
    }

    private static func solveLinearSystem(A matrix: [[Double]], b rhs: [Double]) -> [Double]? {
        let n = rhs.count
        guard n > 0, matrix.count == n else { return nil }
        var aug = matrix.enumerated().map { idx, row in row + [rhs[idx]] }

        for col in 0..<n {
            // Partial pivoting
            var pivotRow = col
            var maxVal = abs(aug[col][col])
            for r in (col + 1)..<n {
                let v = abs(aug[r][col])
                if v > maxVal {
                    maxVal = v
                    pivotRow = r
                }
            }
            guard maxVal > 1e-12 else { return nil }
            if pivotRow != col {
                aug.swapAt(col, pivotRow)
            }

            let pivot = aug[col][col]
            for c in col...n {
                aug[col][c] /= pivot
            }

            for r in 0..<n where r != col {
                let factor = aug[r][col]
                for c in col...n {
                    aug[r][c] -= factor * aug[col][c]
                }
            }
        }

        let x = (0..<n).map { aug[$0][n] }
        return x.allSatisfy { $0.isFinite } ? x : nil
    }

    private static func evaluateRMSE(
        thetaD: [Double],
        thetaH: [Double],
        samples: [OfflineSample]
    ) -> (dieRMSE: Double, hsRMSE: Double, count: Int) {
        guard samples.count >= 2 else { return (0.0, 0.0, 0) }
        var sumDieSq = 0.0
        var sumHSSq = 0.0
        var count = 0

        for i in 1..<samples.count {
            let prev = samples[i - 1]
            let curr = samples[i]
            let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
            guard dt >= 0.2 && dt <= 5.0 else { continue }
            guard isValidSample(prev), isValidSample(curr) else { continue }

            let uEff = effectiveCoolingEffort(rpmNorm: prev.rpmNorm, spinning: prev.anyFanSpinning)
            let phiD: [Double] = [prev.systemPowerW, -(prev.dieControlC - prev.heatsinkC), -uEff * (prev.dieControlC - prev.ambientC), 1.0]
            let phiH: [Double] = [prev.dieControlC - prev.heatsinkC, -uEff * (prev.heatsinkC - prev.ambientC), 1.0]

            let obsDieRate = (curr.dieControlC - prev.dieControlC) / dt
            let obsHSRate = (curr.heatsinkC - prev.heatsinkC) / dt
            let errDieC = (obsDieRate - dot(thetaD, phiD)) * dt
            let errHSC = (obsHSRate - dot(thetaH, phiH)) * dt

            sumDieSq += errDieC * errDieC
            sumHSSq += errHSC * errHSC
            count += 1
        }

        guard count > 0 else { return (0.0, 0.0, 0) }
        return (sqrt(sumDieSq / Double(count)), sqrt(sumHSSq / Double(count)), count)
    }

    private static func isValidSample(_ s: OfflineSample) -> Bool {
        s.dieControlC > 10.0 && s.dieControlC < 120.0
            && s.heatsinkC > 10.0 && s.heatsinkC < 105.0
            && s.systemPowerW >= 0.0 && s.systemPowerW < 300.0
    }

    public static func effectiveCoolingEffort(rpmNorm: Double, spinning: Bool) -> Double {
        guard spinning else { return 0.05 }
        let clamped = max(0.0, min(1.0, rpmNorm))
        return 0.15 + 0.85 * clamped
    }

    @discardableResult
    public func observe(prev: TelemetrySnapshot, curr: TelemetrySnapshot) -> (dieError: Double, heatsinkError: Double)? {
        let p = OfflineSample(
            timestamp: prev.timestamp,
            dieControlC: prev.dieControlC,
            heatsinkC: prev.heatsinkC,
            ambientC: prev.ambientC,
            systemPowerW: prev.systemPowerW,
            rpmNorm: prev.averageNormalizedFanRPM,
            anyFanSpinning: prev.anyFanSpinning
        )
        let c = OfflineSample(
            timestamp: curr.timestamp,
            dieControlC: curr.dieControlC,
            heatsinkC: curr.heatsinkC,
            ambientC: curr.ambientC,
            systemPowerW: curr.systemPowerW,
            rpmNorm: curr.averageNormalizedFanRPM,
            anyFanSpinning: curr.anyFanSpinning
        )
        return observeSample(prev: p, curr: c)
    }

    @discardableResult
    public func observeSample(prev: OfflineSample, curr: OfflineSample) -> (dieError: Double, heatsinkError: Double)? {
        let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
        guard dt >= 0.2 && dt <= 5.0 else { return nil }
        guard Self.isValidSample(prev), Self.isValidSample(curr) else {
            return nil
        }

        let uEff = Self.effectiveCoolingEffort(
            rpmNorm: prev.rpmNorm,
            spinning: prev.anyFanSpinning
        )
        let td = prev.dieControlC
        let th = prev.heatsinkC
        let ta = prev.ambientC
        let power = prev.systemPowerW

        let dTdObservedRate = (curr.dieControlC - td) / dt
        let dThObservedRate = (curr.heatsinkC - th) / dt

        let phiD: [Double] = [power, -(td - th), -uEff * (td - ta), 1.0]
        let phiH: [Double] = [td - th, -uEff * (th - ta), 1.0]

        // 1-step-ahead prediction error BEFORE updating weights
        let predDieRate = Self.dot(state.thetaD, phiD)
        let predHSRate = Self.dot(state.thetaH, phiH)
        let errDieC = (dTdObservedRate - predDieRate) * dt
        let errHSC = (dThObservedRate - predHSRate) * dt

        // Update exponential moving RMSE
        let alpha = state.sampleCount < 20 ? (1.0 / Double(state.sampleCount + 1)) : 0.05
        let dieMSE = (1.0 - alpha) * (state.dieRMSE * state.dieRMSE) + alpha * (errDieC * errDieC)
        let hsMSE = (1.0 - alpha) * (state.heatsinkRMSE * state.heatsinkRMSE) + alpha * (errHSC * errHSC)
        state.dieRMSE = sqrt(max(0.0, dieMSE))
        state.heatsinkRMSE = sqrt(max(0.0, hsMSE))
        state.sampleCount += 1
        state.lastUpdated = curr.timestamp

        // Online forgetting-factor RLS update with physical bounds
        let lambda = state.forgettingFactor
        var thetaD = state.thetaD
        var covD = state.covD
        Self.rlsUpdate(
            theta: &thetaD,
            cov: &covD,
            phi: phiD,
            target: dTdObservedRate,
            lambda: lambda,
            minBounds: Self.dieMinBounds,
            maxBounds: Self.dieMaxBounds
        )
        state.thetaD = thetaD
        state.covD = covD

        var thetaH = state.thetaH
        var covH = state.covH
        Self.rlsUpdate(
            theta: &thetaH,
            cov: &covH,
            phi: phiH,
            target: dThObservedRate,
            lambda: lambda,
            minBounds: Self.hsMinBounds,
            maxBounds: Self.hsMaxBounds
        )
        state.thetaH = thetaH
        state.covH = covH

        return (errDieC, errHSC)
    }

    public func predict(
        dieC: Double,
        heatsinkC: Double,
        ambientC: Double,
        powerW: Double,
        powerRateWPerSec: Double,
        candidateEffort: Double,
        horizonSeconds: Int,
        stepSeconds: Double = 1.0
    ) -> ThermalPrediction {
        let clampedEffort = max(0.0, min(1.0, candidateEffort))
        // Candidate effort 0..1 maps to spinning fan effort (minRPM..maxRPM).
        let uEff = Self.effectiveCoolingEffort(rpmNorm: clampedEffort, spinning: true)
        let td0 = dieC
        let th0 = heatsinkC
        let steps = max(1, horizonSeconds)
        let dt = max(0.1, stepSeconds)

        var td = td0
        var th = th0
        var maxDie = td
        var maxHS = th
        var trajectory: [Double] = []
        trajectory.reserveCapacity(steps)

        var p = max(0.0, powerW)
        let positiveRate = max(0.0, min(35.0, powerRateWPerSec))

        for k in 0..<steps {
            // Gently decay positive power surge over the first 3s to anticipate step loads without exploding.
            let t = Double(k) * dt
            if t < 3.0 && positiveRate > 0.0 {
                let decay = exp(-t / 1.5)
                p = max(0.0, min(160.0, p + positiveRate * decay * dt))
            }

            let dTd = (
                state.thetaD[0] * p
                    - state.thetaD[1] * (td - th)
                    - state.thetaD[2] * uEff * (td - ambientC)
                    + state.thetaD[3]
            ) * dt

            let dTh = (
                state.thetaH[0] * (td - th)
                    - state.thetaH[1] * uEff * (th - ambientC)
                    + state.thetaH[2]
            ) * dt

            td = max(ambientC, min(120.0, td + dTd))
            th = max(ambientC, min(105.0, th + dTh))
            if td > maxDie { maxDie = td }
            if th > maxHS { maxHS = th }
            trajectory.append(td)
        }

        return ThermalPrediction(
            maxDieC: maxDie,
            endDieC: td,
            maxHeatsinkC: maxHS,
            trajectoryDieC: trajectory
        )
    }

    public func predictTrajectory(
        dieC: Double,
        heatsinkC: Double,
        ambientC: Double,
        powerW: Double,
        powerRateWPerSec: Double,
        candidateEffort: Double,
        horizonSeconds: Int,
        stepSeconds: Double = 1.0
    ) -> (die: [Double], heatsink: [Double]) {
        let clampedEffort = max(0.0, min(1.0, candidateEffort))
        let uEff = Self.effectiveCoolingEffort(rpmNorm: clampedEffort, spinning: true)
        let steps = max(1, horizonSeconds)
        let dt = max(0.1, stepSeconds)

        var td = dieC
        var th = heatsinkC
        var dieTraj: [Double] = []
        var hsTraj: [Double] = []
        dieTraj.reserveCapacity(steps)
        hsTraj.reserveCapacity(steps)

        var p = max(0.0, powerW)
        let positiveRate = max(0.0, min(35.0, powerRateWPerSec))

        for k in 0..<steps {
            let t = Double(k) * dt
            if t < 3.0 && positiveRate > 0.0 {
                let decay = exp(-t / 1.5)
                p = max(0.0, min(160.0, p + positiveRate * decay * dt))
            }

            let dTd = (
                state.thetaD[0] * p
                    - state.thetaD[1] * (td - th)
                    - state.thetaD[2] * uEff * (td - ambientC)
                    + state.thetaD[3]
            ) * dt

            let dTh = (
                state.thetaH[0] * (td - th)
                    - state.thetaH[1] * uEff * (th - ambientC)
                    + state.thetaH[2]
            ) * dt

            td = max(ambientC, min(120.0, td + dTd))
            th = max(ambientC, min(105.0, th + dTh))
            dieTraj.append(td)
            hsTraj.append(th)
        }

        return (dieTraj, hsTraj)
    }

    public func save(to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state)
        try data.write(to: url, options: .atomic)
    }

    public static func load(from url: URL) throws -> TwoStateThermalModel {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = try decoder.decode(ModelState.self, from: data)
        return TwoStateThermalModel(state: loaded)
    }

    // MARK: - Dense Small-Matrix RLS Helpers

    private static func diagonalMatrix(size: Int, value: Double) -> [[Double]] {
        var mat = Array(repeating: Array(repeating: 0.0, count: size), count: size)
        for i in 0..<size {
            mat[i][i] = value
        }
        return mat
    }

    private static func dot(_ a: [Double], _ b: [Double]) -> Double {
        var sum = 0.0
        for i in 0..<min(a.count, b.count) {
            sum += a[i] * b[i]
        }
        return sum
    }

    private static func rlsUpdate(
        theta: inout [Double],
        cov: inout [[Double]],
        phi: [Double],
        target: Double,
        lambda: Double,
        minBounds: [Double],
        maxBounds: [Double]
    ) {
        let n = theta.count
        var pPhi = Array(repeating: 0.0, count: n)
        for i in 0..<n {
            var s = 0.0
            for j in 0..<n {
                s += cov[i][j] * phi[j]
            }
            pPhi[i] = s
        }

        let denom = lambda + dot(phi, pPhi)
        guard denom > 1e-9, denom.isFinite else { return }

        var gain = Array(repeating: 0.0, count: n)
        for i in 0..<n {
            gain[i] = pPhi[i] / denom
        }

        let err = target - dot(theta, phi)
        // Guard against outlier spikes destabilizing the weights
        let clippedErr = max(-15.0, min(15.0, err))

        for i in 0..<n {
            let updated = theta[i] + gain[i] * clippedErr
            theta[i] = max(minBounds[i], min(maxBounds[i], updated))
        }

        // Covariance update: P <- (P - K * (phi^T * P)) / lambda
        var phiTP = Array(repeating: 0.0, count: n)
        for j in 0..<n {
            var s = 0.0
            for i in 0..<n {
                s += phi[i] * cov[i][j]
            }
            phiTP[j] = s
        }

        let invLambda = 1.0 / lambda
        for i in 0..<n {
            for j in 0..<n {
                cov[i][j] = (cov[i][j] - gain[i] * phiTP[j]) * invLambda
            }
        }

        // Symmetrize and clamp diagonals to avoid covariance windup or collapse
        for i in 0..<n {
            cov[i][i] = max(minCovDiag, min(maxCovDiag, cov[i][i]))
            for j in (i + 1)..<n {
                let sym = 0.5 * (cov[i][j] + cov[j][i])
                let maxOffDiag = 0.99 * sqrt(cov[i][i] * cov[j][j])
                let clamped = max(-maxOffDiag, min(maxOffDiag, sym))
                cov[i][j] = clamped
                cov[j][i] = clamped
            }
        }
    }
}
