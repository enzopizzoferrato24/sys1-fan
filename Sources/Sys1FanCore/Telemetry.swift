import Foundation

public struct FanReading: Equatable, Codable {
    public let index: Int
    public let actualRPM: Double
    public let minRPM: Double
    public let maxRPM: Double
    public let targetRPM: Double
    public let forcedMode: Bool

    public init(
        index: Int,
        actualRPM: Double,
        minRPM: Double,
        maxRPM: Double,
        targetRPM: Double,
        forcedMode: Bool
    ) {
        self.index = index
        self.actualRPM = actualRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.targetRPM = targetRPM
        self.forcedMode = forcedMode
    }

    public var normalizedRPM: Double {
        let span = max(1.0, maxRPM - minRPM)
        if actualRPM < 100.0 {
            return 0.0
        }
        return max(0.0, min(1.0, (actualRPM - minRPM) / span))
    }
}

public enum ThermalPressure: String, Codable, Equatable {
    case nominal
    case fair
    case serious
    case critical

    public static func current() -> ThermalPressure {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }
}

public struct TelemetrySnapshot: Equatable {
    public let timestamp: Date
    public let cpuPeakC: Double
    public let cpuMeanC: Double
    public let gpuPeakC: Double
    public let dieControlC: Double
    public let heatsinkC: Double
    public let ambientC: Double
    public let systemPowerW: Double
    public let cpuPowerW: Double
    public let thermalPressure: ThermalPressure
    public let fans: [FanReading]

    public init(
        timestamp: Date,
        cpuPeakC: Double,
        cpuMeanC: Double,
        gpuPeakC: Double,
        dieControlC: Double,
        heatsinkC: Double,
        ambientC: Double,
        systemPowerW: Double,
        cpuPowerW: Double,
        thermalPressure: ThermalPressure,
        fans: [FanReading]
    ) {
        self.timestamp = timestamp
        self.cpuPeakC = cpuPeakC
        self.cpuMeanC = cpuMeanC
        self.gpuPeakC = gpuPeakC
        self.dieControlC = dieControlC
        self.heatsinkC = heatsinkC
        self.ambientC = ambientC
        self.systemPowerW = systemPowerW
        self.cpuPowerW = cpuPowerW
        self.thermalPressure = thermalPressure
        self.fans = fans
    }

    public var averageNormalizedFanRPM: Double {
        guard !fans.isEmpty else { return 0.0 }
        let sum = fans.reduce(0.0) { $0 + $1.normalizedRPM }
        return sum / Double(fans.count)
    }

    public var anyFanSpinning: Bool {
        fans.contains { $0.actualRPM > 100.0 }
    }
}

public struct SensorDiscoverySummary: Equatable {
    public let fanCount: Int
    public let cpuPeakKey: String?
    public let cpuMeanKey: String?
    public let cpuFallbackKeys: [String]
    public let gpuKeys: [String]
    public let heatsinkKeys: [String]
    public let ambientKeys: [String]
    public let powerKeys: [String]
}

public final class TelemetryCollector {
    private let smc: SMCProtocol
    private let pressureProvider: () -> ThermalPressure

    private let cachedFanCount: Int
    private let cpuPeakKey: String?
    private let cpuMeanKey: String?
    private let cpuFallbackKeys: [String]
    private let gpuKeys: [String]
    private let heatsinkKeys: [String]
    private let ambientKeys: [String]
    private let hasPSTR: Bool
    private let hasPDTR: Bool
    private let hasPHPC: Bool
    private let hasPHPS: Bool

    public let discoverySummary: SensorDiscoverySummary

    public init(
        smc: SMCProtocol,
        pressureProvider: @escaping () -> ThermalPressure = ThermalPressure.current
    ) {
        self.smc = smc
        self.pressureProvider = pressureProvider

        let allKeys = Set(smc.allKeyNames())
        let discoveredFanCount = max(0, smc.fanCount())
        self.cachedFanCount = discoveredFanCount

        func isValidTempKey(_ key: String) -> Bool {
            guard allKeys.contains(key), let v = smc.readFloat(key) else { return false }
            return v > 10.0 && v < 120.0
        }

        func isValidPowerKey(_ key: String) -> Bool {
            guard allKeys.contains(key), let v = smc.readFloat(key) else { return false }
            return v >= 0.0 && v < 300.0
        }

        self.cpuPeakKey = isValidTempKey("TCMz") ? "TCMz" : nil
        self.cpuMeanKey = isValidTempKey("TCMb") ? "TCMb" : nil

        // Exclude Tf*6 hot-spot/virtual offset keys (~110C+).
        self.cpuFallbackKeys = allKeys
            .filter { $0.hasPrefix("Tp") }
            .sorted()
            .filter { isValidTempKey($0) }

        self.gpuKeys = allKeys
            .filter { $0.hasPrefix("Tg") }
            .sorted()
            .filter { isValidTempKey($0) }

        let preferredHeatsink = ["TCHP", "TaLP", "TaRF", "TaTP", "TPDX"]
        let foundHS = preferredHeatsink.filter { isValidTempKey($0) }
        if !foundHS.isEmpty {
            self.heatsinkKeys = foundHS
        } else if isValidTempKey("TB0T") {
            self.heatsinkKeys = ["TB0T"]
        } else {
            self.heatsinkKeys = []
        }

        self.ambientKeys = ["TAOL", "Ts0P", "Ts1P"].filter { isValidTempKey($0) }

        self.hasPSTR = isValidPowerKey("PSTR")
        self.hasPDTR = isValidPowerKey("PDTR")
        self.hasPHPC = isValidPowerKey("PHPC")
        self.hasPHPS = isValidPowerKey("PHPS")

        var powerKeys: [String] = []
        if hasPSTR { powerKeys.append("PSTR") }
        if hasPDTR { powerKeys.append("PDTR") }
        if hasPHPC { powerKeys.append("PHPC") }
        if hasPHPS { powerKeys.append("PHPS") }

        self.discoverySummary = SensorDiscoverySummary(
            fanCount: discoveredFanCount,
            cpuPeakKey: cpuPeakKey,
            cpuMeanKey: cpuMeanKey,
            cpuFallbackKeys: cpuFallbackKeys,
            gpuKeys: gpuKeys,
            heatsinkKeys: heatsinkKeys,
            ambientKeys: ambientKeys,
            powerKeys: powerKeys
        )
    }

    public func sample(at timestamp: Date = Date()) -> TelemetrySnapshot? {
        var fans: [FanReading] = []
        fans.reserveCapacity(cachedFanCount)
        for i in 0..<cachedFanCount {
            if let f = smc.readFan(index: i) {
                fans.append(f)
            }
        }

        let cpuFallbackValues = cpuFallbackKeys.compactMap { readSaneTemp($0) }

        let cpuPeakC: Double?
        if let key = cpuPeakKey, let v = readSaneTemp(key) {
            cpuPeakC = v
        } else {
            cpuPeakC = cpuFallbackValues.max()
        }

        let cpuMeanC: Double?
        if let key = cpuMeanKey, let v = readSaneTemp(key) {
            cpuMeanC = v
        } else if !cpuFallbackValues.isEmpty {
            cpuMeanC = cpuFallbackValues.reduce(0.0, +) / Double(cpuFallbackValues.count)
        } else {
            cpuMeanC = cpuPeakC
        }

        let gpuValues = gpuKeys.compactMap { readSaneTemp($0) }
        let gpuPeakC = gpuValues.max() ?? cpuMeanC ?? 0.0

        guard let resolvedCPUPeak = cpuPeakC ?? (gpuValues.isEmpty ? nil : gpuPeakC) else {
            return nil
        }
        let resolvedCPUMean = cpuMeanC ?? resolvedCPUPeak
        let cpuCompositeC = 0.65 * resolvedCPUMean + 0.35 * resolvedCPUPeak
        let dieControlC = max(cpuCompositeC, gpuPeakC)

        let hsValues = heatsinkKeys.compactMap { readSaneTemp($0) }
        let heatsinkC = hsValues.isEmpty
            ? (dieControlC - 18.0)
            : (hsValues.reduce(0.0, +) / Double(hsValues.count))

        let ambValues = ambientKeys.compactMap { readSaneTemp($0) }
        let rawAmbient = ambValues.min() ?? 25.0
        let ambientC = max(15.0, min(40.0, rawAmbient))

        let phpc = hasPHPC ? (smc.readFloat("PHPC") ?? 0.0) : 0.0
        let phps = hasPHPS ? (smc.readFloat("PHPS") ?? 0.0) : 0.0
        let pstr = hasPSTR ? (smc.readFloat("PSTR") ?? 0.0) : 0.0
        let pdtr = hasPDTR ? (smc.readFloat("PDTR") ?? 0.0) : 0.0

        let cpuPowerW = max(0.0, phpc)
        let systemPowerW: Double
        if pstr > 0.5 && pstr < 300.0 {
            systemPowerW = pstr
        } else if pdtr > 0.5 && pdtr < 300.0 {
            systemPowerW = pdtr
        } else {
            systemPowerW = max(0.0, min(300.0, phpc + phps))
        }

        return TelemetrySnapshot(
            timestamp: timestamp,
            cpuPeakC: resolvedCPUPeak,
            cpuMeanC: resolvedCPUMean,
            gpuPeakC: gpuPeakC,
            dieControlC: dieControlC,
            heatsinkC: heatsinkC,
            ambientC: ambientC,
            systemPowerW: systemPowerW,
            cpuPowerW: cpuPowerW,
            thermalPressure: pressureProvider(),
            fans: fans
        )
    }

    private func readSaneTemp(_ key: String) -> Double? {
        guard let v = smc.readFloat(key), v > 5.0 && v < 125.0 else { return nil }
        return v
    }
}
