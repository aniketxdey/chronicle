import Foundation

/// Runs `python -m chronicle serve` as a child process on 127.0.0.1 and restarts it if it stops.
///
/// The interpreter comes from, in order: `CHRONICLE_ENGINE_CMD`, `<CHRONICLE_REPO>/.venv/bin/python -m chronicle`,
/// the Python bundled in Contents/Resources/engine, then `chronicle` on PATH. Dev builds bake CHRONICLE_REPO into
/// Info.plist, since apps opened from Finder inherit almost no environment; release builds bundle the engine.
@MainActor
final class Engine {
    enum State: Equatable { case starting, ready, failed(String) }

    let port = Int(ProcessInfo.processInfo.environment["CHRONICLE_PORT"] ?? "") ?? 3030
    var base: URL { URL(string: "http://127.0.0.1:\(port)/")! }
    private(set) var state: State = .starting { didSet { onChange.forEach { $0(state) } } }
    private var onChange: [(State) -> Void] = []
    private var process: Process?
    private var stopping = false
    private var failures = 0

    func observe(_ callback: @escaping (State) -> Void) {
        onChange.append(callback)
        callback(state)
    }

    func start() {
        stopping = false
        Task {
            if await healthy() {
                state = .failed("Another Chronicle is already running on port \(port). Quit it (for example the one in Terminal), then reopen Chronicle so recording runs under this app's permissions.")
                return
            }
            launch()
        }
    }

    func stop() {
        stopping = true
        guard let process, process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(4)
        while process.isRunning && Date() < deadline { usleep(50_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    func restart() {
        stop()
        failures = 0
        start()
    }

    private var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let baked = Bundle.main.object(forInfoDictionaryKey: "ChronicleEngineEnv") as? [String: String] {
            for (key, value) in baked where env[key] == nil { env[key] = value }
        }
        return env
    }

    private func command(_ env: [String: String]) -> [String]? {
        if let custom = env["CHRONICLE_ENGINE_CMD"], !custom.isEmpty { return custom.split(separator: " ").map(String.init) }
        if let repo = env["CHRONICLE_REPO"] {
            let python = "\(repo)/.venv/bin/python"
            if FileManager.default.isExecutableFile(atPath: python) { return [python, "-m", "chronicle"] }
        }
        if let bundled = Engine.bundledPython { return [bundled, "-m", "chronicle"] }
        if let chronicle = which("chronicle") { return [chronicle] }
        return nil
    }

    private func launch() {
        var env = environment
        guard let command = command(env) else {
            state = .failed("Chronicle's engine wasn't found. Download the latest Chronicle.dmg from github.com/aniketxdey/chronicle/releases and reinstall the app.")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst()) + ["serve", "--port", String(port)]
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin", env["PATH"] ?? ""].joined(separator: ":")
        env["PYTHONUNBUFFERED"] = "1"
        if command[0] == Engine.bundledPython { env["PYTHONDONTWRITEBYTECODE"] = "1" }
        env["CHRONICLE_APP"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        if let helper = Bundle.main.resourceURL?.appendingPathComponent("bin/axdump").path,
           FileManager.default.isExecutableFile(atPath: helper), env["CHRONICLE_AX_HELPER"] == nil {
            env["CHRONICLE_AX_HELPER"] = helper
        }
        if let repo = env["CHRONICLE_REPO"], FileManager.default.isReadableFile(atPath: repo) {
            process.currentDirectoryURL = URL(fileURLWithPath: repo)
        } else {
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        process.environment = env
        let log = Engine.logFile()
        process.standardOutput = log
        process.standardError = log
        process.terminationHandler = { [weak self] finished in
            Task { @MainActor in self?.exited(finished.terminationStatus) }
        }
        do {
            try process.run()
            self.process = process
            state = .starting
            Task { await waitUntilHealthy() }
        } catch {
            state = .failed("Couldn't start Chronicle's engine: \(error.localizedDescription)")
        }
    }

    private func exited(_ status: Int32) {
        process = nil
        if stopping { return }
        failures += 1
        if failures > 5 {
            state = .failed("Chronicle's engine keeps stopping (exit \(status)). See ~/Library/Logs/Chronicle/engine.log.")
            return
        }
        state = .starting
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(min(30, 1 << failures))) { [weak self] in self?.launch() }
    }

    private func waitUntilHealthy() async {
        for _ in 0..<240 {
            if await healthy() {
                failures = 0
                state = .ready
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            if process == nil { return }
        }
        state = .failed("Chronicle's engine didn't start in time. See ~/Library/Logs/Chronicle/engine.log.")
    }

    private func healthy() async -> Bool {
        let request = URLRequest(url: base.appendingPathComponent("health"), timeoutInterval: 1.5)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["status"] as? String == "ok"
    }

    static func logFile() -> FileHandle {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Chronicle")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("engine.log")
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 20_000_000 {
            try? FileManager.default.removeItem(at: file)
        }
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let handle = (try? FileHandle(forWritingTo: file)) ?? FileHandle.nullDevice
        handle.seekToEndOfFile()
        return handle
    }

    static var bundledPython: String? {
        guard let path = Bundle.main.resourceURL?.appendingPathComponent("engine/bin/python3").path,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    private func which(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"]
        return paths.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
