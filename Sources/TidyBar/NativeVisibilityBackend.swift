import Darwin
import Foundation
import NativeMenuBar
import TidyBarCore

@MainActor final class NativeMenuBarBackend: VisibilityBackend {
    var unavailableReason: String? { TBMenuBarSession.unavailableReason() }
    func makeLease() -> any VisibilityLease { NativeMenuBarLease() }
}

@MainActor private final class NativeMenuBarLease: VisibilityLease {
    private var worker: VisibilityWorkerConnection?

    func activate(allowing: [String]?, completion: @escaping @MainActor (String?) -> Void) {
        guard let allowing else {
            guard let worker else { completion(nil); return }
            worker.stop { [weak self, weak worker] in
                if let self, self.worker === worker { self.worker = nil }
                completion(nil)
            }
            return
        }
        do {
            if worker?.isRunning != true { worker = try VisibilityWorkerConnection() }
            try worker?.send(allowing, completion: completion)
        } catch {
            completion("Could not contact the menu bar helper: \(error.localizedDescription)")
        }
    }

    func invalidate() -> String? {
        worker?.stop()
        worker = nil
        return nil
    }
}

private struct VisibilityWorkerReply: Codable {
    let error: String?
}

@MainActor private final class VisibilityWorkerConnection {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var pending: (@MainActor (String?) -> Void)?
    private var stopped: [@MainActor () -> Void] = []
    private var stopping = false
    private var reader: Task<Void, Never>?

    var isRunning: Bool { process.isRunning && !stopping }

    init() throws {
        process.executableURL = Bundle.main.executableURL
        process.arguments = [NativeVisibilityWorker.argument]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.didExit() }
        }
        try process.run()
        let stream = output.fileHandleForReading.bytes
        reader = Task { [weak self] in
            do {
                for try await line in stream.lines {
                    guard let self else { return }
                    let reply = try JSONDecoder().decode(VisibilityWorkerReply.self, from: Data(line.utf8))
                    self.finish(reply.error)
                }
            } catch {
                self?.stop()
            }
        }
    }

    func send(_ bundles: [String], completion: @escaping @MainActor (String?) -> Void) throws {
        guard isRunning else { throw POSIXError(.EPIPE) }
        guard pending == nil else { throw POSIXError(.EBUSY) }
        var request = try JSONEncoder().encode(bundles)
        request.append(0x0A)
        pending = completion
        do {
            try input.fileHandleForWriting.write(contentsOf: request)
        } catch {
            pending = nil
            stop()
            throw error
        }
    }

    func stop(completion: (@MainActor () -> Void)? = nil) {
        if let completion { stopped.append(completion) }
        if !process.isRunning { didExit(); return }
        guard !stopping else { return }
        stopping = true
        try? input.fileHandleForWriting.close()
        process.terminate()
    }

    private func didExit() {
        reader?.cancel()
        reader = nil
        finish("The menu bar helper exited before confirming hiding.")
        let callbacks = stopped
        stopped.removeAll()
        for callback in callbacks { callback() }
    }

    private func finish(_ error: String?) {
        let completion = pending
        pending = nil
        completion?(error)
    }
}

@MainActor final class NativeVisibilityWorker {
    static let argument = "--native-visibility-worker"
    private let session = TBMenuBarSession()

    static func run() -> Never {
        let worker = NativeVisibilityWorker()
        DispatchQueue.global().async {
            while let line = readLine() {
                guard let bundles = try? JSONDecoder().decode([String].self, from: Data(line.utf8)) else { exit(1) }
                DispatchQueue.main.async {
                    worker.session.activateAllowingBundles(bundles) { error in
                        let reply = VisibilityWorkerReply(error: error?.localizedDescription)
                        guard var data = try? JSONEncoder().encode(reply) else { exit(1) }
                        data.append(0x0A)
                        do { try FileHandle.standardOutput.write(contentsOf: data) }
                        catch { exit(1) }
                    }
                }
            }
            exit(0)
        }
        while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 60)) }
    }
}
