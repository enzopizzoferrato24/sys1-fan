import Foundation
import Darwin

public struct ControlConfig: Codable, Equatable {
    public var enabled: Bool
    public var profile: ControlProfile
    public var updatedAt: Date

    public init(enabled: Bool = true, profile: ControlProfile = .balanced, updatedAt: Date = Date()) {
        self.enabled = enabled
        self.profile = profile
        self.updatedAt = updatedAt
    }
}

public struct DaemonStatus: Codable, Equatable {
    public let timestamp: Date
    public let daemonPID: Int32
    public let enabled: Bool
    public let profile: ControlProfile
    public let mode: String
    public let dieControlC: Double
    public let cpuPeakC: Double
    public let heatsinkC: Double
    public let systemPowerW: Double
    public let fanActualRPMs: [Double]
    public let fanTargetRPMs: [Double]
    public let rlsDieRMSE: Double
    public let rlsSamples: Int
    public let reason: String

    public init(
        timestamp: Date,
        daemonPID: Int32,
        enabled: Bool,
        profile: ControlProfile,
        mode: String,
        dieControlC: Double,
        cpuPeakC: Double,
        heatsinkC: Double,
        systemPowerW: Double,
        fanActualRPMs: [Double],
        fanTargetRPMs: [Double],
        rlsDieRMSE: Double,
        rlsSamples: Int,
        reason: String
    ) {
        self.timestamp = timestamp
        self.daemonPID = daemonPID
        self.enabled = enabled
        self.profile = profile
        self.mode = mode
        self.dieControlC = dieControlC
        self.cpuPeakC = cpuPeakC
        self.heatsinkC = heatsinkC
        self.systemPowerW = systemPowerW
        self.fanActualRPMs = fanActualRPMs
        self.fanTargetRPMs = fanTargetRPMs
        self.rlsDieRMSE = rlsDieRMSE
        self.rlsSamples = rlsSamples
        self.reason = reason
    }

    public var isFresh: Bool {
        abs(Date().timeIntervalSince(timestamp)) < 8.0
    }
}

public final class ConfigStore {
    public let configDir: URL
    public var controlURL: URL { configDir.appendingPathComponent("control.json") }
    public var statusURL: URL { configDir.appendingPathComponent("status.json") }
    public var modelStateURL: URL { configDir.appendingPathComponent("model_state.json") }

    public init(configDir: URL) {
        self.configDir = configDir
    }

    public static func resolveDefaultConfigDir(explicit: String? = nil, ownerUser: String? = nil) -> URL {
        if let explicit = explicit, !explicit.isEmpty {
            let expanded = NSString(string: explicit).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }

        let effectiveUser: String?
        if let ownerUser = ownerUser, !ownerUser.isEmpty {
            effectiveUser = ownerUser
        } else if geteuid() == 0,
                  let sudoUser = ProcessInfo.processInfo.environment["SUDO_USER"],
                  !sudoUser.isEmpty {
            effectiveUser = sudoUser
        } else {
            effectiveUser = nil
        }

        if let user = effectiveUser,
           let pw = getpwnam(user),
           let homePtr = pw.pointee.pw_dir {
            let home = String(cString: homePtr)
            return URL(fileURLWithPath: "\(home)/.config/sys1-fan")
        }

        let fallback = NSString(string: "~/.config/sys1-fan").expandingTildeInPath
        return URL(fileURLWithPath: fallback)
    }

    public static func restoreOwnership(of url: URL, ownerUser: String? = nil) {
        guard geteuid() == 0 else { return }

        var targetUID: uid_t?
        var targetGID: gid_t?

        if let user = ownerUser, !user.isEmpty, let pw = getpwnam(user) {
            targetUID = pw.pointee.pw_uid
            targetGID = pw.pointee.pw_gid
        } else {
            let env = ProcessInfo.processInfo.environment
            if let uidStr = env["SUDO_UID"], let gidStr = env["SUDO_GID"],
               let uid = uid_t(uidStr), let gid = gid_t(gidStr) {
                targetUID = uid
                targetGID = gid
            } else if let sudoUser = env["SUDO_USER"], !sudoUser.isEmpty,
                      let pw = getpwnam(sudoUser) {
                targetUID = pw.pointee.pw_uid
                targetGID = pw.pointee.pw_gid
            }
        }

        guard let uid = targetUID, let gid = targetGID else { return }
        let dirURL = url.deletingLastPathComponent()
        _ = chown(dirURL.path, uid, gid)
        _ = chown(url.path, uid, gid)
    }

    public func ensureDirectory(ownerUser: String? = nil) throws {
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        if geteuid() == 0 {
            Self.restoreOwnership(of: configDir.appendingPathComponent("."), ownerUser: ownerUser)
        }
    }

    public func loadControl(defaultProfile: ControlProfile = .balanced) -> ControlConfig {
        guard let data = try? Data(contentsOf: controlURL) else {
            return ControlConfig(enabled: true, profile: defaultProfile, updatedAt: Date())
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(ControlConfig.self, from: data) {
            return decoded
        }
        return ControlConfig(enabled: true, profile: defaultProfile, updatedAt: Date())
    }

    public func saveControl(_ config: ControlConfig, ownerUser: String? = nil) throws {
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(config)
        try data.write(to: controlURL, options: .atomic)
        Self.restoreOwnership(of: controlURL, ownerUser: ownerUser)
    }

    public func controlModificationDate() -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: controlURL.path) else {
            return nil
        }
        return attrs[.modificationDate] as? Date
    }

    public func loadStatus() -> DaemonStatus? {
        guard let data = try? Data(contentsOf: statusURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DaemonStatus.self, from: data)
    }

    public func saveStatus(_ status: DaemonStatus, ownerUser: String? = nil) {
        do {
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(status)
            try data.write(to: statusURL, options: .atomic)
            Self.restoreOwnership(of: statusURL, ownerUser: ownerUser)
        } catch {
            // Non-fatal heartbeat error
        }
    }
}
