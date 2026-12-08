import Foundation

/// A new build of the phone app, waiting for the user to ask for it (2026-12-07).
/// Replacing the app on the phone kills it, mid-dictation as readily as not, so
/// `mobile/app/install.sh` stages the build here instead of installing it: the
/// app is offered it (`info`'s `update`), shows "Update ready", and when the
/// user taps Install asks for it (`install-update`), and the Mac installs it and
/// opens it again — the only process that can, since an iPhone app cannot
/// install itself.
///
/// `phone-update/` in Application Support: `Voice Operator.app` and
/// `update.json` (`version`, `device`, `bundle`).
enum PhoneUpdate {
    static let directory = HistoryStore.supportDir.appendingPathComponent("phone-update", isDirectory: true)
    static var manifestURL: URL { directory.appendingPathComponent("update.json") }
    static var appURL: URL { directory.appendingPathComponent("Voice Operator.app") }

    struct Staged: Equatable {
        let version: String
        let device: String
        let bundle: String
    }

    static func staged() -> Staged? {
        guard let data = try? Data(contentsOf: manifestURL),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parse(o)
    }

    static func parse(_ o: [String: Any]) -> Staged? {
        guard let version = o["version"] as? String, !version.isEmpty,
              let device = o["device"] as? String, !device.isEmpty,
              let bundle = o["bundle"] as? String, !bundle.isEmpty else { return nil }
        return Staged(version: version, device: device, bundle: bundle)
    }

    /// What `info` offers an app of `running` version: the staged build, if it is another.
    static func offer(_ staged: Staged?, running: String?) -> Staged? {
        guard let staged, staged.version != running else { return nil }
        return staged
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var installing = false

    /// Install it and open it again, off the caller's thread; `done` with nil, or why it failed.
    static func install(_ staged: Staged, done: @escaping @Sendable (String?) -> Void) {
        let already = lock.withLock { () -> Bool in
            defer { installing = true }
            return installing
        }
        guard !already else { done("an install is already under way"); return }
        DispatchQueue.global(qos: .userInitiated).async {
            defer { lock.withLock { installing = false } }
            Log.log("phone update: installing \(staged.version) on \(staged.device)")
            let installed = run(["devicectl", "device", "install", "app", "--device", staged.device, appURL.path])
            guard installed.status == 0 else {
                Log.log("phone update: install failed — \(installed.output.suffix(300))")
                done("the install failed: \(installed.output.suffix(200))")
                return
            }
            let launched = run(["devicectl", "device", "process", "launch", "--device", staged.device, "--terminate-existing", staged.bundle])
            Log.log("phone update: installed \(staged.version)" + (launched.status == 0 ? ", and opened" : " (not opened: \(launched.output.suffix(200)))"))
            try? FileManager.default.removeItem(at: manifestURL)
            done(nil)
        }
    }

    private static func run(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
