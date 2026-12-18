import Cocoa
import Security

/// Keeps Flick up to date from its GitHub releases. A newer release's Flick.zip is
/// downloaded, and installed only if it's signed with the same key as this copy, so
/// nothing else can be slipped in, and macOS keeps Flick's permissions across the update.
/// Then Flick swaps itself in place and starts the new copy.
final class Updater: ObservableObject {
    static let shared = Updater()

    enum State: Equatable {
        case idle, checking, upToDate, downloading(String), installing(String), failed(String)
    }

    @Published private(set) var state = State.idle
    @Published private(set) var lastCheck: Date? = UserDefaults.standard.object(forKey: "lastUpdateCheck") as? Date

    private static let feed = URL(string: ProcessInfo.processInfo.environment["FLICK_UPDATEFEED"]
                                  ?? "https://api.github.com/repos/gnehciak/flick/releases/latest")!
    private static let every: TimeInterval = 6 * 3600
    private var timer: Timer?
    private var busy = false

    static var automatic: Bool {
        get { UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoUpdate") }
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Checks a little after launch, then every few hours, when automatic updates are on.
    func start() {
        let env = ProcessInfo.processInfo.environment
        // For testing the whole update with FLICK_UPDATEFEED: check straight away.
        if env["FLICK_UPDATENOW"] != nil { check(install: true); return }
        guard env["FLICK_SELFTEST"] == nil, env["FLICK_REPLACE"] == nil else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in self?.checkIfDue() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkIfDue() }
    }

    private func checkIfDue() {
        guard Self.automatic else { return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < Self.every { return }
        check(install: true)
    }

    /// Looks for a newer release, and with `install` puts it in and restarts.
    func check(install: Bool) {
        guard !busy else { return }
        busy = true
        state = .checking
        Task {
            do {
                let release = try await Self.latest()
                await MainActor.run {
                    lastCheck = Date()
                    UserDefaults.standard.set(lastCheck, forKey: "lastUpdateCheck")
                }
                guard let release, Self.isNewer(release.version, than: Self.currentVersion) else {
                    finish(.upToDate)
                    return
                }
                Log.write("update: \(release.version) is out, this is \(Self.currentVersion)")
                guard install else { finish(.idle); return }
                try Self.canReplace(Bundle.main.bundleURL)
                await set(.downloading(release.version))
                let app = try await Self.download(release.zip)
                await set(.installing(release.version))
                try Self.verify(app, version: release.version)
                await waitForQuiet()
                try Self.replace(Bundle.main.bundleURL, with: app)
                Log.write("update: installed \(release.version), restarting")
                await MainActor.run { Self.relaunch(Bundle.main.bundleURL) }
            } catch {
                Log.write("update failed: \(error.localizedDescription)")
                finish(.failed(error.localizedDescription))
            }
        }
    }

    private func set(_ new: State) async { await MainActor.run { state = new } }

    private func finish(_ new: State) {
        DispatchQueue.main.async {
            self.state = new
            self.busy = false
        }
    }

    /// Never in the middle of a switch.
    private func waitForQuiet() async {
        for _ in 0..<600 where Switcher.shared.isActive || GestureTap.shared.isBusy {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: The steps, also used by the self test

    struct Release { let version: String; let zip: URL }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static func latest(from feed: URL = feed) async throws -> Release? {
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Flick", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 { return nil }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw Failure("GitHub answered \(http.statusCode).")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { throw Failure("The release couldn't be read.") }
        if json["draft"] as? Bool == true || json["prerelease"] as? Bool == true { return nil }
        let assets = json["assets"] as? [[String: Any]] ?? []
        guard let zip = assets.first(where: { $0["name"] as? String == "Flick.zip" })?["browser_download_url"] as? String,
              let url = URL(string: zip) else { return nil }   // a release without the zip can't update anyone
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, zip: url)
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// Run from the disk image, or from Downloads before it was moved, Flick can't
    /// replace itself.
    static func canReplace(_ bundle: URL) throws {
        let path = bundle.path
        if path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") {
            throw Failure("Move Flick to Applications first.")
        }
        guard FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path) else {
            throw Failure("Flick's folder can't be written to.")
        }
    }

    /// Downloads and unpacks the zip. Returns the Flick.app inside.
    static func download(_ url: URL) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flick update \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let zip = folder.appendingPathComponent("Flick.zip")
        if url.isFileURL {
            try FileManager.default.copyItem(at: url, to: zip)
        } else {
            let (file, response) = try await URLSession.shared.download(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw Failure("The download answered \(http.statusCode).")
            }
            try FileManager.default.moveItem(at: file, to: zip)
        }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, folder.path]
        try unzip.run()
        unzip.waitUntilExit()
        let app = folder.appendingPathComponent("Flick.app")
        guard unzip.terminationStatus == 0, FileManager.default.fileExists(atPath: app.path) else {
            throw Failure("The download couldn't be unpacked.")
        }
        return app
    }

    /// Signed by the same key as this copy, intact, and really the version it claims.
    static func verify(_ app: URL, version: String, against bundle: URL = Bundle.main.bundleURL) throws {
        var mine: SecStaticCode?, theirs: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine, [], &requirement) == errSecSuccess, let requirement else {
            throw Failure("This copy of Flick isn't signed, so updates can't be checked.")
        }
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &theirs) == errSecSuccess, let theirs else {
            throw Failure("The download isn't an app.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let result = SecStaticCodeCheckValidity(theirs, flags, requirement)
        guard result == errSecSuccess else {
            throw Failure("The download isn't signed by Flick's key (\(result)).")
        }
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleShortVersionString"] as? String == version else {
            throw Failure("The download isn't version \(version).")
        }
    }

    /// Swaps the new app in where this one is, in one step.
    static func replace(_ bundle: URL, with app: URL) throws {
        _ = try FileManager.default.replaceItemAt(bundle, withItemAt: app, backupItemName: nil, options: [])
        try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
    }

    /// Starts the new copy, which waits for this one to go, and quits.
    static func relaunch(_ bundle: URL) {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["--updated"]
        config.activates = false
        NSWorkspace.shared.openApplication(at: bundle, configuration: config) { _, error in
            if let error { Log.write("update: restart failed, \(error.localizedDescription)") }
            DispatchQueue.main.async {
                Priv.nativeSwitcher(enabled: true)
                exit(0)
            }
        }
    }
}
