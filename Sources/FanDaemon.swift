import Darwin
import Foundation

private final class ProcessStop {
    private let lock = NSLock()
    private var requested = false
    var isRequested: Bool { lock.withLock { requested } }
    func request() { lock.withLock { requested = true } }
}

private final class FanController {
    private let smc: SMC
    private let supportsControl: Bool
    private let marker = FanSocket.directory + "/override"
    private let clock = ContinuousClock()
    private var duration: ContinuousClock.Instant?
    private var checkDue: ContinuousClock.Instant?
    private var speedDue: ContinuousClock.Instant?
    private var requested: Int?
    private var initialRPM: Int?
    private var recoveryAttempts = 0
    private var recovering = false

    init(smc: SMC) {
        self.smc = smc
        supportsControl = smc.writableSingleFan
        // The root-owned marker is created before the first mode change.
        recovering = FileManager.default.fileExists(atPath: marker)
        if recovering { restoreAuto() }
    }

    func tick() {
        if recovering { restoreAuto(); return }
        guard let duration else { return }
        if clock.now >= duration { restoreAuto(); return }
        if let checkDue, clock.now < checkDue { return }
        checkDue = clock.now + .seconds(2)
        let reading = smc.snapshot()
        guard reading.mode == 1, reading.safeToOverride, let requested, let target = reading.target,
              abs(target - requested) <= 100 else { restoreAuto(); return }
        if let speedDue, clock.now >= speedDue {
            guard let actual = reading.actual, abs(actual - requested) <= max(350, requested / 10) else {
                restoreAuto(); return
            }
        }
    }

    func restoreAuto() {
        guard duration != nil || recovering else { return }
        duration = nil
        checkDue = nil
        speedDue = nil
        requested = nil
        initialRPM = nil
        recovering = true
        // Mode 3 already belongs to macOS. Leave it alone.
        guard recoveryAttempts < 3 else { return }
        recoveryAttempts += 1
        if let mode = smc.fanMode(), mode == 0 || mode == 3 || (mode == 1 && smc.setMode(manual: false) && smc.fanMode() == 0) {
            recoveryAttempts = 0
            recovering = unlink(marker) != 0 && errno != ENOENT
        }
    }

    func handle(_ command: FanCommand) -> FanResponse {
        tick()
        var reading = smc.snapshot()
        if duration != nil && reading.mode != 1 {
            restoreAuto()
            reading = smc.snapshot()
        }
        switch command {
        case .explicitReset:
            // Revalidate the stopped, unowned condition at execution time.
            guard duration == nil, !recovering, response(reading).canResetStoppedFan else { break }
            _ = smc.setMode(manual: false)
            reading = smc.snapshot()
        case .status: break
        case .auto:
            recoveryAttempts = 0
            restoreAuto()
            reading = smc.snapshot()
        case .renew:
            if duration != nil { duration = clock.now + .seconds(8) }
        case .target(let rpm):
            guard state(reading) == .auto || state(reading) == .manual,
                  let range = reading.range, let actual = reading.actual, range.contains(rpm),
                  rpm >= (initialRPM ?? actual) else { return response(reading, failure: "Spärr före skrivning") }
            if duration == nil {
                let fd = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
                guard fd >= 0 else { return response(reading, failure: "Styrsession nekad (errno " + String(errno) + ")") }
                close(fd)
                recovering = true
                guard smc.setMode(manual: true) else {
                    let failure = smc.writeError
                    restoreAuto()
                    return response(smc.snapshot(), failure: failure)
                }
                initialRPM = actual
                let deadline = clock.now + .milliseconds(600)
                reading = smc.snapshot()
                // Observe a single accepted request. Never reassert a mode.
                while reading.mode == 0, reading.safeToOverride, clock.now + .milliseconds(25) < deadline {
                    Thread.sleep(forTimeInterval: 0.025)
                    reading = smc.snapshot()
                }
            } else {
                reading = smc.snapshot()
            }
            guard reading.mode == 1, reading.safeToOverride, reading.range?.contains(rpm) == true,
                  let measured = reading.actual, rpm >= (initialRPM ?? measured),
                  duration != nil || rpm >= measured else {
                let reason = reading.mode == 1 ? "Spärr före varvtalsmål" :
                    "Manuellt läge ej bekräftat (" + String(reading.mode ?? -1) + ")"
                restoreAuto()
                return response(smc.snapshot(), failure: reason)
            }
            guard smc.setTarget(rpm) else {
                let reason = smc.writeError
                restoreAuto()
                return response(smc.snapshot(), failure: reason)
            }
            recovering = false
            requested = rpm
            duration = clock.now + .seconds(8)
            checkDue = clock.now + .seconds(2)
            speedDue = clock.now + .seconds(10)
            reading = smc.snapshot()
        }
        return response(reading)
    }

    private func response(_ reading: FanReading, failure: String? = nil) -> FanResponse {
        var displayReading = reading
        if let initialRPM, let minimum = displayReading.minimum { displayReading.minimum = max(initialRPM, minimum) }
        return FanResponse(state: state(reading), reading: displayReading, requested: requested, diagnosticVersion: 2, failure: failure, supportsExplicitReset: true)
    }

    private func state(_ reading: FanReading) -> FanResponse.State {
        if recovering { return .recovery }
        if reading.mode == 3 { return .system }
        guard supportsControl else { return .unavailable }
        guard let mode = reading.mode, mode == 0 || mode == 1, reading.range != nil else { return .unavailable }
        if mode == 1 && duration == nil { return .busy }
        if !reading.safeToOverride { return .cooldown }
        return mode == 0 ? .auto : .manual
    }
}

@main struct FanDaemon {
    static func main() {
        guard geteuid() == 0, CommandLine.arguments.count == 2,
              let user = uid_t(CommandLine.arguments[1]), user >= 501, SMC.model == "Mac14,7" else { exit(0) }
        guard let smc = SMC() else { exit(75) }
        guard prepareEndpoint() else { exit(75) }
        let controller = FanController(smc: smc)
        guard let listener = listenForUser(user) else { exit(75) }
        defer {
            for attempt in 0..<4 {
                if attempt > 0 { Thread.sleep(forTimeInterval: 0.1) }
                controller.restoreAuto()
            }
            close(listener); unlink(FanSocket.path)
        }
        let stop = ProcessStop()
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let signals = [SIGTERM, SIGINT].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .utility))
            source.setEventHandler { stop.request() }
            source.resume()
            return source
        }
        withExtendedLifetime(signals) {
            while !stop.isRequested {
                controller.tick()
                var event = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                if poll(&event, 1, 250) > 0 && event.revents & Int16(POLLIN) != 0 {
                    let client = accept(listener, nil, nil)
                    if client >= 0 { serve(client, user: user, controller: controller) }
                }
            }
        }
    }

    private static func prepareEndpoint() -> Bool {
        guard mkdir(FanSocket.directory, 0o755) == 0 || errno == EEXIST else { return false }
        var attributes = stat()
        return lstat(FanSocket.directory, &attributes) == 0 && attributes.st_uid == 0 &&
            attributes.st_mode & S_IFMT == S_IFDIR && attributes.st_mode & 0o022 == 0
    }

    private static func listenForUser(_ user: uid_t) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        unlink(FanSocket.path)
        guard FanSocket.address({ bind(fd, $0, $1) }) == 0,
              chown(FanSocket.path, user, gid_t.max) == 0, chmod(FanSocket.path, 0o600) == 0,
              listen(fd, 4) == 0 else {
            close(fd); unlink(FanSocket.path); return nil
        }
        return fd
    }

    private static func serve(_ fd: Int32, user: uid_t, controller: FanController) {
        defer { close(fd) }
        var peer: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(fd, &peer, &group) == 0, peer == user else { return }
        FanSocket.deadline(fd, microseconds: 100_000)
        var request = [UInt8](repeating: 0, count: 3)
        guard recv(fd, &request, request.count, MSG_WAITALL) == request.count,
              let command = FanCommand(bytes: request),
              let reply = try? JSONEncoder().encode(controller.handle(command)) else { return }
        _ = FanSocket.send(Array(reply), to: fd)
    }
}
