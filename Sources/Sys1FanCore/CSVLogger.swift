import Foundation

public final class CSVLogger {
    private let fileHandle: FileHandle
    private let formatter: ISO8601DateFormatter

    public init(path: String) throws {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            let header = "timestamp,cpu_peak_c,cpu_mean_c,gpu_peak_c,die_ctrl_c,heatsink_c,ambient_c,power_w,thermal_pressure,f0_actual_rpm,f1_actual_rpm,f0_cmd_rpm,f1_cmd_rpm,pred_max_die_12s_c,die_slope_c_s,mode,rls_die_rmse,rls_samples\n"
            fm.createFile(atPath: url.path, contents: Data(header.utf8))
        }

        self.fileHandle = try FileHandle(forWritingTo: url)
        self.fileHandle.seekToEndOfFile()

        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.formatter = fmt
    }

    deinit {
        close()
    }

    public func log(
        snapshot: TelemetrySnapshot,
        decision: ControlDecision,
        model: TwoStateThermalModel
    ) {
        let f0Act = snapshot.fans.count > 0 ? snapshot.fans[0].actualRPM : 0.0
        let f1Act = snapshot.fans.count > 1 ? snapshot.fans[1].actualRPM : 0.0
        let f0Cmd = decision.fanTargetRPMs.count > 0 ? decision.fanTargetRPMs[0] : 0.0
        let f1Cmd = decision.fanTargetRPMs.count > 1 ? decision.fanTargetRPMs[1] : 0.0

        let line = String(
            format: "%@,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%@,%.0f,%.0f,%.0f,%.0f,%.2f,%.2f,%@,%.3f,%d\n",
            formatter.string(from: snapshot.timestamp),
            snapshot.cpuPeakC,
            snapshot.cpuMeanC,
            snapshot.gpuPeakC,
            snapshot.dieControlC,
            snapshot.heatsinkC,
            snapshot.ambientC,
            snapshot.systemPowerW,
            snapshot.thermalPressure.rawValue,
            f0Act,
            f1Act,
            f0Cmd,
            f1Cmd,
            decision.predictedMaxDieC,
            decision.dieSlopeCPerSec,
            decision.mode.rawValue,
            model.dieRMSE,
            model.sampleCount
        )

        if let data = line.data(using: .utf8) {
            try? fileHandle.write(contentsOf: data)
        }
    }

    public func close() {
        try? fileHandle.close()
    }
}

public enum CSVLoader {
    public static func loadSamples(
        from path: String,
        minRPM: Double = 2300.0,
        maxRPM: Double = 6800.0
    ) throws -> [OfflineSample] {
        let expanded = NSString(string: path).expandingTildeInPath
        let content = try String(contentsOfFile: expanded, encoding: .utf8)
        let lines = content.split(whereSeparator: \.isNewline)
        guard let headerLine = lines.first else { return [] }

        let headers = headerLine.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var colIndex: [String: Int] = [:]
        for (idx, name) in headers.enumerated() {
            colIndex[name] = idx
        }

        guard let tsIdx = colIndex["timestamp"],
              let dieIdx = colIndex["die_ctrl_c"],
              let hsIdx = colIndex["heatsink_c"],
              let ambIdx = colIndex["ambient_c"],
              let pwrIdx = colIndex["power_w"] else {
            return []
        }

        let f0Idx = colIndex["f0_actual_rpm"]
        let f1Idx = colIndex["f1_actual_rpm"]

        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]

        let span = max(1.0, maxRPM - minRPM)
        var samples: [OfflineSample] = []
        samples.reserveCapacity(max(0, lines.count - 1))

        for line in lines.dropFirst() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false).map { String($0) }
            guard tsIdx < fields.count,
                  dieIdx < fields.count,
                  hsIdx < fields.count,
                  ambIdx < fields.count,
                  pwrIdx < fields.count else {
                continue
            }

            let tsStr = fields[tsIdx]
            guard let timestamp = isoFrac.date(from: tsStr) ?? isoBasic.date(from: tsStr),
                  let dieC = Double(fields[dieIdx]),
                  let hsC = Double(fields[hsIdx]),
                  let ambC = Double(fields[ambIdx]),
                  let powerW = Double(fields[pwrIdx]) else {
                continue
            }

            var rpms: [Double] = []
            if let i0 = f0Idx, i0 < fields.count, let r0 = Double(fields[i0]) {
                rpms.append(r0)
            }
            if let i1 = f1Idx, i1 < fields.count, let r1 = Double(fields[i1]) {
                rpms.append(r1)
            }

            let spinning = rpms.contains { $0 > 100.0 }
            let rpmNorm: Double
            if rpms.isEmpty {
                rpmNorm = 0.0
            } else {
                let normSum = rpms.reduce(0.0) { acc, r in
                    r < 100.0 ? acc : acc + max(0.0, min(1.0, (r - minRPM) / span))
                }
                rpmNorm = normSum / Double(rpms.count)
            }

            samples.append(OfflineSample(
                timestamp: timestamp,
                dieControlC: dieC,
                heatsinkC: hsC,
                ambientC: ambC,
                systemPowerW: powerW,
                rpmNorm: rpmNorm,
                anyFanSpinning: spinning
            ))
        }

        return samples
    }
}
