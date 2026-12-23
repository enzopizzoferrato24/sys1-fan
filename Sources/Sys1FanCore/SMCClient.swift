import Foundation
import IOKit

// MARK: - AppleSMC 80-byte C ABI Structs
// Naive Swift structs pack SMCKeyData_t to 76 bytes and fail with 0xe00002c2 (kIOReturnBadArgument).
// Explicit padding matches Apple's kernel ABI:
//   key=0, vers=4, pLimitData=12, keyInfo=28, result=40, status=41, data8=42, data32=44, bytes=48, stride=80.

public struct SMCKeyData_vers_t {
    public var major: UInt8 = 0
    public var minor: UInt8 = 0
    public var build: UInt8 = 0
    public var reserved: UInt8 = 0
    public var release: UInt16 = 0
    public var _pad: UInt16 = 0

    public init() {}
}

public struct SMCKeyData_pLimitData_t {
    public var version: UInt16 = 0
    public var length: UInt16 = 0
    public var cpuPLimit: UInt32 = 0
    public var gpuPLimit: UInt32 = 0
    public var memPLimit: UInt32 = 0

    public init() {}
}

public struct SMCKeyData_keyInfo_t {
    public var dataSize: UInt32 = 0
    public var dataType: UInt32 = 0
    public var dataAttributes: UInt8 = 0
    public var _pad1: UInt8 = 0
    public var _pad2: UInt8 = 0
    public var _pad3: UInt8 = 0

    public init() {}
}

public typealias SMCBytes = (
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
)

public struct SMCKeyData_t {
    public var key: UInt32 = 0
    public var vers = SMCKeyData_vers_t()
    public var pLimitData = SMCKeyData_pLimitData_t()
    public var keyInfo = SMCKeyData_keyInfo_t()
    public var result: UInt8 = 0
    public var status: UInt8 = 0
    public var data8: UInt8 = 0
    public var _pad: UInt8 = 0
    public var data32: UInt32 = 0
    public var bytes: SMCBytes = (
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0
    )

    public init() {}
}

// MARK: - FourCC & Typed SMC Codecs

public func fourCC(_ s: String) -> UInt32 {
    var result: UInt32 = 0
    let utf8 = Array(s.utf8.prefix(4))
    for i in 0..<4 {
        let b = i < utf8.count ? utf8[i] : 0x20
        result = (result << 8) | UInt32(b)
    }
    return result
}

public func fromFourCC(_ value: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF)
    ]
    return String(bytes: bytes, encoding: .ascii) ?? "????"
}

public enum SMCCodec {
    public static func decodeFloat(type: String, bytes: [UInt8]) -> Double? {
        switch type {
        case "flt ":
            guard bytes.count == 4 else { return nil }
            let bits = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
            let value = Float(bitPattern: bits)
            guard value.isFinite else { return nil }
            return Double(value)
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(raw) / 4.0
        case "sp78":
            guard bytes.count >= 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
            return Double(raw) / 256.0
        case "ui8 ":
            guard bytes.count >= 1 else { return nil }
            return Double(bytes[0])
        case "ui16":
            guard bytes.count >= 2 else { return nil }
            return Double((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
        case "ui32":
            guard bytes.count >= 4 else { return nil }
            let raw = (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            return Double(raw)
        default:
            return nil
        }
    }

    public static func decodeUInt8(type: String, bytes: [UInt8]) -> UInt8? {
        guard !bytes.isEmpty else { return nil }
        switch type {
        case "ui8 ", "flag":
            return bytes[0]
        default:
            return bytes[0]
        }
    }

    public static func decodeUInt32(bytes: [UInt8]) -> UInt32? {
        guard bytes.count >= 4 else { return nil }
        return (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
    }

    public static func encodeFloatLE(_ value: Float) -> [UInt8] {
        let bits = value.bitPattern
        return [
            UInt8(bits & 0xFF),
            UInt8((bits >> 8) & 0xFF),
            UInt8((bits >> 16) & 0xFF),
            UInt8((bits >> 24) & 0xFF)
        ]
    }

    public static func encodeFPE2(_ value: Double) -> [UInt8] {
        let clamped = max(0.0, min(Double(UInt16.max) / 4.0, value))
        let raw = UInt16((clamped * 4.0).rounded())
        return [UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)]
    }

    public static func encodeUInt8(_ value: UInt8) -> [UInt8] {
        [value]
    }
}

// MARK: - Errors & Protocol

public enum SMCError: Error, LocalizedError {
    case serviceNotFound
    case openFailed(kern_return_t)
    case notOpen
    case callFailed(key: String, kr: kern_return_t, smcResult: UInt8)
    case invalidKeyData(key: String)
    case unsupportedType(key: String, type: String)
    case permissionDenied(key: String)

    public var errorDescription: String? {
        switch self {
        case .serviceNotFound:
            return "AppleSMC IOKit service not found."
        case .openFailed(let kr):
            return String(format: "Failed to open AppleSMC (0x%08x).", UInt32(bitPattern: kr))
        case .notOpen:
            return "AppleSMC connection is not open."
        case .callFailed(let key, let kr, let result):
            return String(format: "SMC call failed for '%@' (kr=0x%08x, result=%u).", key, UInt32(bitPattern: kr), result)
        case .invalidKeyData(let key):
            return "Invalid SMC key data for '\(key)'."
        case .unsupportedType(let key, let type):
            return "Unsupported SMC data type '\(type)' for key '\(key)'."
        case .permissionDenied(let key):
            return "Permission denied writing SMC key '\(key)'. Run with sudo."
        }
    }
}

public struct SMCKeyInfo: Equatable {
    public let dataSize: UInt32
    public let dataType: String
    public let dataAttributes: UInt8

    public init(dataSize: UInt32, dataType: String, dataAttributes: UInt8) {
        self.dataSize = dataSize
        self.dataType = dataType
        self.dataAttributes = dataAttributes
    }
}

public struct SMCKeyValue: Equatable {
    public let key: String
    public let type: String
    public let size: Int
    public let attributes: UInt8
    public let bytes: [UInt8]

    public init(key: String, type: String, size: Int, attributes: UInt8, bytes: [UInt8]) {
        self.key = key
        self.type = type
        self.size = size
        self.attributes = attributes
        self.bytes = bytes
    }
}

public protocol SMCProtocol: AnyObject {
    func open() throws
    func close()
    func allKeyNames() -> [String]
    func readKeyInfo(_ key: String) -> SMCKeyInfo?
    func readKey(_ key: String) -> SMCKeyValue?
    func writeKey(_ key: String, bytes: [UInt8]) throws
    func readFloat(_ key: String) -> Double?
    func readUInt8(_ key: String) -> UInt8?
    func fanCount() -> Int
    func readFan(index: Int) -> FanReading?
    func setFanMode(index: Int, forced: Bool) throws
    func setFanTargetRPM(index: Int, rpm: Double) throws
    func restoreAllFansToAuto()
}

// MARK: - Live AppleSMC Client

public final class AppleSMCClient: SMCProtocol {
    private static let kSMCUserClientOpen: UInt32 = 2
    private static let kSMCHandleYPCEvent: UInt32 = 2
    private static let kSMCReadKey: UInt8 = 5
    private static let kSMCWriteKey: UInt8 = 6
    private static let kSMCGetKeyFromIndex: UInt8 = 8
    private static let kSMCReadKeyInfo: UInt8 = 9

    private var connection: io_connect_t = 0
    private var isOpen = false
    private let lock = NSLock()

    public init() {}

    deinit {
        close()
    }

    public func open() throws {
        lock.lock()
        defer { lock.unlock() }
        if isOpen { return }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw SMCError.serviceNotFound }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == kIOReturnSuccess else { throw SMCError.openFailed(kr) }
        connection = conn
        isOpen = true
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if isOpen {
            IOServiceClose(connection)
            connection = 0
            isOpen = false
        }
    }

    private func callSMC(_ input: inout SMCKeyData_t) -> (kern_return_t, SMCKeyData_t) {
        var output = SMCKeyData_t()
        let inSize = MemoryLayout<SMCKeyData_t>.stride
        var outSize = MemoryLayout<SMCKeyData_t>.stride
        let kr = IOConnectCallStructMethod(
            connection,
            Self.kSMCHandleYPCEvent,
            &input,
            inSize,
            &output,
            &outSize
        )
        return (kr, output)
    }

    private func readKeyInfoUnlocked(_ key: String) -> SMCKeyInfo? {
        guard isOpen else { return nil }
        var input = SMCKeyData_t()
        input.key = fourCC(key)
        input.data8 = Self.kSMCReadKeyInfo
        let (kr, output) = callSMC(&input)
        guard kr == kIOReturnSuccess, output.result == 0 else { return nil }
        return SMCKeyInfo(
            dataSize: output.keyInfo.dataSize,
            dataType: fromFourCC(output.keyInfo.dataType),
            dataAttributes: output.keyInfo.dataAttributes
        )
    }

    public func readKeyInfo(_ key: String) -> SMCKeyInfo? {
        lock.lock()
        defer { lock.unlock() }
        return readKeyInfoUnlocked(key)
    }

    public func readKey(_ key: String) -> SMCKeyValue? {
        lock.lock()
        defer { lock.unlock() }
        guard isOpen else { return nil }
        guard let info = readKeyInfoUnlocked(key), info.dataSize <= 32 else { return nil }

        var input = SMCKeyData_t()
        input.key = fourCC(key)
        input.keyInfo.dataSize = info.dataSize
        input.data8 = Self.kSMCReadKey
        let (kr, output) = callSMC(&input)
        guard kr == kIOReturnSuccess, output.result == 0 else { return nil }

        let size = Int(info.dataSize)
        let raw = withUnsafeBytes(of: output.bytes) { Array($0.prefix(size)) }
        return SMCKeyValue(key: key, type: info.dataType, size: size, attributes: info.dataAttributes, bytes: raw)
    }

    public func writeKey(_ key: String, bytes: [UInt8]) throws {
        lock.lock()
        defer { lock.unlock() }
        guard isOpen else { throw SMCError.notOpen }
        guard let info = readKeyInfoUnlocked(key) else {
            throw SMCError.invalidKeyData(key: key)
        }
        guard bytes.count == Int(info.dataSize), bytes.count <= 32 else {
            throw SMCError.invalidKeyData(key: key)
        }

        var input = SMCKeyData_t()
        input.key = fourCC(key)
        input.keyInfo.dataSize = info.dataSize
        input.data8 = Self.kSMCWriteKey
        withUnsafeMutableBytes(of: &input.bytes) { ptr in
            for i in 0..<bytes.count {
                ptr[i] = bytes[i]
            }
        }
        let (kr, output) = callSMC(&input)
        if kr == kIOReturnNotPrivileged || output.result == 0x84 {
            throw SMCError.permissionDenied(key: key)
        }
        guard kr == kIOReturnSuccess, output.result == 0 else {
            throw SMCError.callFailed(key: key, kr: kr, smcResult: output.result)
        }
    }

    public func allKeyNames() -> [String] {
        guard let countVal = readKey("#KEY"),
              let total = SMCCodec.decodeUInt32(bytes: countVal.bytes) else {
            return []
        }

        lock.lock()
        defer { lock.unlock() }
        guard isOpen else { return [] }

        var names: [String] = []
        names.reserveCapacity(Int(total))
        for i in 0..<total {
            var input = SMCKeyData_t()
            input.data8 = Self.kSMCGetKeyFromIndex
            input.data32 = i
            let (kr, output) = callSMC(&input)
            if kr == kIOReturnSuccess && output.result == 0 {
                names.append(fromFourCC(output.key))
            }
        }
        return names
    }

    public func readFloat(_ key: String) -> Double? {
        guard let val = readKey(key) else { return nil }
        return SMCCodec.decodeFloat(type: val.type, bytes: val.bytes)
    }

    public func readUInt8(_ key: String) -> UInt8? {
        guard let val = readKey(key) else { return nil }
        return SMCCodec.decodeUInt8(type: val.type, bytes: val.bytes)
    }

    public func fanCount() -> Int {
        Int(readUInt8("FNum") ?? 0)
    }

    public func readFan(index: Int) -> FanReading? {
        let prefix = "F\(index)"
        guard let actual = readFloat("\(prefix)Ac"),
              let minRPM = readFloat("\(prefix)Mn"),
              let maxRPM = readFloat("\(prefix)Mx") else {
            return nil
        }
        let target = readFloat("\(prefix)Tg") ?? actual
        let forced = (readUInt8("\(prefix)Md") ?? 0) != 0
        return FanReading(
            index: index,
            actualRPM: actual,
            minRPM: minRPM,
            maxRPM: maxRPM,
            targetRPM: target,
            forcedMode: forced
        )
    }

    public func setFanMode(index: Int, forced: Bool) throws {
        try writeKey("F\(index)Md", bytes: SMCCodec.encodeUInt8(forced ? 1 : 0))
    }

    public func setFanTargetRPM(index: Int, rpm: Double) throws {
        let key = "F\(index)Tg"
        guard let info = readKeyInfo(key) else {
            throw SMCError.invalidKeyData(key: key)
        }
        let bytes: [UInt8]
        switch info.dataType {
        case "flt ":
            bytes = SMCCodec.encodeFloatLE(Float(rpm))
        case "fpe2":
            bytes = SMCCodec.encodeFPE2(rpm)
        default:
            throw SMCError.unsupportedType(key: key, type: info.dataType)
        }
        try writeKey(key, bytes: bytes)
    }

    public func restoreAllFansToAuto() {
        let count = fanCount()
        for i in 0..<count {
            try? setFanMode(index: i, forced: false)
        }
    }
}
