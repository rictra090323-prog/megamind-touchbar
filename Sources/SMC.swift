import Darwin
import Foundation
import IOKit

struct FanReading: Codable {
    var cpu: Double?
    var gpu: Double?
    var actual: Int?
    var minimum: Int?
    var maximum: Int?
    var mode: Int?
    var target: Int?

    var range: ClosedRange<Int>? {
        guard let minimum, let maximum, minimum >= 800, maximum > minimum, maximum <= 12_000 else { return nil }
        return minimum...maximum
    }

    var safeToOverride: Bool {
        guard let cpu, let gpu, max(cpu, gpu) < 92, range != nil, actual != nil else { return false }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal, .fair: return true
        default: return false
        }
    }
}

/// The AppleSMC request ABI is reported by the open-source Mac fan tools.
/// https://github.com/VargaGergo-Git/macbook-fan-control/blob/main/docs/SMC-KEYS.md
final class SMC {
    private(set) var writeError = "okänt svar"
    private var connection: io_connect_t = 0
    private var metadata: [String: (size: UInt32, type: UInt32)] = [:]
    private let cpuKeys = ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j", "Tp1h", "Tp1t", "Tp1p", "Tp1l"]
    private let gpuKeys = ["Tg0f", "Tg0j"]
    private lazy var modeKey = ["F0Md", "F0md"].first {
        guard let field = info($0) else { return false }
        return field.type == Self.code("ui8 ") && field.size == 1
    }

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit { IOServiceClose(connection) }

    static var model: String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1, size < 128 else { return nil }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &value, &size, nil, 0) == 0 else { return nil }
        return String(cString: value)
    }

    func snapshot() -> FanReading {
        FanReading(cpu: peak(cpuKeys), gpu: peak(gpuKeys), actual: rpm("F0Ac"), minimum: rpm("F0Mn"),
                   maximum: rpm("F0Mx"), mode: fanMode(), target: rpm("F0Tg"))
    }

    var writableSingleFan: Bool {
        Self.model == "Mac14,7" && read("FNum") == 1 && modeKey != nil &&
            info("F0Tg")?.type == Self.code("flt ") && info("F0Tg")?.size == 4
    }

    func fanMode() -> Int? { modeKey.flatMap(read).map(Int.init) }

    // Only the two operations used by the privileged controller can write to SMC.
    func setMode(manual: Bool) -> Bool {
        guard let modeKey else { return false }
        return write(modeKey, bytes: [manual ? 1 : 0])
    }

    func setTarget(_ rpm: Int) -> Bool {
        write("F0Tg", bytes: withUnsafeBytes(of: Float(rpm).bitPattern.littleEndian) { Array($0) })
    }

    private func peak(_ keys: [String]) -> Double? {
        keys.compactMap(read).filter { (15...120).contains($0) }.max()
    }

    private func rpm(_ key: String) -> Int? {
        guard let value = read(key), (0...12_000).contains(value) else { return nil }
        return Int(value.rounded())
    }

    private static func code(_ key: String) -> UInt32 {
        key.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private func info(_ key: String) -> (size: UInt32, type: UInt32)? {
        if let cached = metadata[key] { return cached }
        guard let reply = call(key, operation: 9) else { return nil }
        let size = Self.word(reply, at: 28)
        guard (1...32).contains(size) else { return nil }
        let result = (size, Self.word(reply, at: 32))
        metadata[key] = result
        return result
    }

    private func read(_ key: String) -> Double? {
        guard let field = info(key), let reply = call(key, operation: 5, size: field.size) else { return nil }
        let value: Double
        switch (field.type, field.size) {
        case (Self.code("flt "), 4): value = Double(Float(bitPattern: Self.word(reply, at: 48)))
        case (Self.code("ui8 "), 1): value = Double(reply[48])
        case (Self.code("fpe2"), 2): value = Double(UInt16(reply[48]) << 8 | UInt16(reply[49])) / 4
        case (Self.code("sp78"), 2): value = Double(Int16(bitPattern: UInt16(reply[48]) << 8 | UInt16(reply[49]))) / 256
        default: return nil
        }
        return value.isFinite ? value : nil
    }

    private func write(_ key: String, bytes: [UInt8]) -> Bool {
        guard let field = info(key), bytes.count == Int(field.size) else { return false }
        return call(key, operation: 6, size: field.size, payload: bytes) != nil
    }

    private func call(_ key: String, operation: UInt8, size: UInt32 = 0, payload: [UInt8] = []) -> [UInt8]? {
        var input = [UInt8](repeating: 0, count: 80)
        var output = input
        var length = output.count
        withUnsafeBytes(of: Self.code(key).littleEndian) { input.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: size.littleEndian) { input.replaceSubrange(28..<32, with: $0) }
        input[42] = operation
        input.replaceSubrange(48..<(48 + payload.count), with: payload)
        let status = input.withUnsafeBytes { request in
            output.withUnsafeMutableBytes { reply in
                IOConnectCallStructMethod(connection, 2, request.baseAddress, request.count, reply.baseAddress, &length)
            }
        }
        if operation == 6 {
            writeError = String(format: "%@ IO=%08x SMC=%02x", key, status, output[40])
        }
        guard status == KERN_SUCCESS, length == output.count, output[40] == 0 else { return nil }
        return output
    }

    private static func word(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (0..<4).reduce(0) { result, offset in result | UInt32(bytes[index + offset]) << (8 * offset) }
    }
}
