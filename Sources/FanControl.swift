import Darwin
import Foundation

struct FanResponse: Codable {
    enum State: String, Codable {
        case auto, manual, system, cooldown, unavailable, busy, recovery
    }
    let state: State
    let reading: FanReading?
    let requested: Int?

    var diagnosticVersion: Int? = nil
    var failure: String? = nil
    var supportsExplicitReset: Bool? = nil
    var canResetStoppedFan: Bool {
        supportsExplicitReset == true && state == .busy && reading?.mode == 1 &&
            reading?.actual == 0 && reading?.target == 0
    }

    var canSet: Bool { state == .auto || state == .manual }
}

enum FanCommand {
    case status, auto, renew, explicitReset, target(Int)

    var bytes: [UInt8] {
        switch self {
        case .status: return [0, 0, 0]
        case .explicitReset: return [4, 0, 0]
        case .auto: return [1, 0, 0]
        case .renew: return [2, 0, 0]
        case .target(let rpm):
            let word = UInt16(clamping: rpm)
            return [3, UInt8(word >> 8), UInt8(word & 255)]
        }
    }

    init?(bytes: [UInt8]) {
        guard bytes.count == 3 else { return nil }
        switch bytes[0] {
        case 0 where bytes[1] == 0 && bytes[2] == 0: self = .status
        case 4 where bytes[1] == 0 && bytes[2] == 0: self = .explicitReset
        case 1 where bytes[1] == 0 && bytes[2] == 0: self = .auto
        case 2 where bytes[1] == 0 && bytes[2] == 0: self = .renew
        case 3: self = .target(Int(bytes[1]) << 8 | Int(bytes[2]))
        default: return nil
        }
    }
}

/// The daemon accepts local connections from the UID recorded at installation.
/// The protocol carries only status, Auto, renew, or one integer RPM target.
enum FanSocket {
    static let directory = "/var/run/megamind-fan"
    static let path = directory + "/control.sock"

    static func address(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        let size = MemoryLayout.size(ofValue: address)
        address.sun_len = UInt8(size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { storage in
            storage.copyBytes(from: path.utf8CString.map { UInt8(bitPattern: $0) })
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(size)) }
        }
    }

    static func deadline(_ fd: Int32, microseconds: Int32) {
        var timeout = timeval(tv_sec: Int(microseconds / 1_000_000), tv_usec: microseconds % 1_000_000)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    }

    static func send(_ bytes: [UInt8], to fd: Int32) -> Bool {
        let count = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        return count == bytes.count
    }

    static func request(_ command: FanCommand) -> FanResponse? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if case .target = command { deadline(fd, microseconds: 1_200_000) }
        else { deadline(fd, microseconds: 400_000) }
        let flags = fcntl(fd, F_GETFL)
        var peer: uid_t = uid_t.max
        var group: gid_t = 0
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              address({ connect(fd, $0, $1) }) == 0, getpeereid(fd, &peer, &group) == 0, peer == 0,
              fcntl(fd, F_SETFL, flags) == 0, send(command.bytes, to: fd) else { return nil }
        var buffer = [UInt8](repeating: 0, count: 512)
        var response = Data()
        while response.count < 1536 {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count == 0 { return try? JSONDecoder().decode(FanResponse.self, from: response) }
            guard count > 0 else { return nil }
            response.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }
}
