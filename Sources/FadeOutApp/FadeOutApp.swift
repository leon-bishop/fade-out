import AppKit
import Foundation
import SwiftUI

@MainActor
final class UpdateController: ObservableObject {
    static let websiteURL = URL(string: "https://leon-bishop.github.io/fade-out/")!
    private static let latestReleaseURL = URL(string: "https://github.com/Leon-Bishop/fade-out/releases/latest")!
    private static let automaticUpdatesKey = "FadeOutAutomaticallyInstallsUpdates"

    @Published private(set) var automaticallyUpdates: Bool
    @Published private(set) var isChecking = false
    @Published private(set) var updateMessage: String?

    init(startingUpdater: Bool = true) {
        automaticallyUpdates = UserDefaults.standard.bool(forKey: Self.automaticUpdatesKey)
        guard startingUpdater, automaticallyUpdates else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            await self?.checkForUpdates(silent: true)
        }
    }

    func checkForUpdates() async { await checkForUpdates(silent: false) }

    func setAutomaticallyUpdates(_ enabled: Bool) {
        automaticallyUpdates = enabled
        UserDefaults.standard.set(enabled, forKey: Self.automaticUpdatesKey)
        if enabled { Task { [weak self] in await self?.checkForUpdates(silent: true) } }
    }

    func openWebsite() { NSWorkspace.shared.open(Self.websiteURL) }

    private func checkForUpdates(silent: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        if !silent { updateMessage = nil }
        defer { isChecking = false }

        do {
            let release = try await Self.fetchLatestRelease()
            let newestVersion = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            let installedVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            guard Self.isVersion(newestVersion, newerThan: installedVersion) else {
                if !silent { updateMessage = "Your app is up to date." }
                return
            }

            guard let asset = release.assets.first(where: {
                let name = $0.name.lowercased()
                return name.hasSuffix("-universal.dmg") || name == "fadeout.dmg"
            }) ?? release.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }) else {
                throw UpdateError.missingDMG
            }

            updateMessage = "Downloading Fade Out \(newestVersion)…"
            let (downloadedFile, response) = try await URLSession.shared.download(from: asset.browserDownloadURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw UpdateError.downloadFailed
            }

            updateMessage = "Preparing the update…"
            let preparedApp = try await Task.detached(priority: .userInitiated) {
                try Self.prepareDownloadedUpdate(downloadedFile, expectedVersion: newestVersion)
            }.value
            try Self.launchInstaller(for: preparedApp)
            updateMessage = "Installing and relaunching…"
            NSApp.terminate(nil)
        } catch {
            if !silent {
                updateMessage = (error as? UpdateError)?.message
                    ?? "Couldn’t download the update. Check your connection and try again."
            }
        }
    }

    private static func fetchLatestRelease() async throws -> GitHubRelease {
        var request = URLRequest(url: latestReleaseURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.setValue("FadeOut-Updater/\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown")",
                         forHTTPHeaderField: "User-Agent")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let finalURL = http.url,
              let tag = finalURL.pathComponents.last,
              finalURL.path.contains("/releases/tag/"),
              !tag.isEmpty else {
            throw UpdateError.releaseUnavailable
        }
        let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        guard !version.isEmpty,
              let downloadURL = URL(string: "https://github.com/Leon-Bishop/fade-out/releases/download/\(tag)/FadeOut-\(version)-universal.dmg") else {
            throw UpdateError.releaseUnavailable
        }
        return GitHubRelease(tagName: tag,
                             assets: [GitHubAsset(name: "FadeOut-\(version)-universal.dmg",
                                                  browserDownloadURL: downloadURL)])
    }

    nonisolated private static func prepareDownloadedUpdate(_ downloadedFile: URL,
                                                            expectedVersion: String) throws -> URL {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("FadeOutUpdate-\(UUID().uuidString)")
        let dmg = root.appendingPathComponent("FadeOut.dmg")
        let mount = root.appendingPathComponent("mount")
        let stagedApp = root.appendingPathComponent("FadeOut.app")
        try manager.createDirectory(at: mount, withIntermediateDirectories: true)
        try manager.moveItem(at: downloadedFile, to: dmg)

        guard try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-mountpoint", mount.path, dmg.path]).status == 0 else {
            throw UpdateError.invalidDMG
        }
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

        let sourceApp = mount.appendingPathComponent("FadeOut.app")
        guard let bundle = Bundle(url: sourceApp),
              bundle.bundleIdentifier == "com.howldev.fadeout",
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == expectedVersion else {
            throw UpdateError.invalidApp
        }
        guard try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", sourceApp.path]).status == 0 else {
            throw UpdateError.invalidApp
        }
        guard try run("/usr/bin/ditto", [sourceApp.path, stagedApp.path]).status == 0 else {
            throw UpdateError.installPreparationFailed
        }
        return stagedApp
    }

    private static func launchInstaller(for preparedApp: URL) throws {
        let targetApp = Bundle.main.bundleURL
        guard targetApp.pathExtension == "app" else { throw UpdateError.invalidInstallLocation }
        let helper = preparedApp.deletingLastPathComponent().appendingPathComponent("install-update.zsh")
        let script = """
        #!/bin/zsh
        set -e
        source_app="$1"
        target_app="$2"
        running_pid="$3"
        while /bin/kill -0 "$running_pid" 2>/dev/null; do /bin/sleep 0.2; done
        replacement="${target_app}.new"
        backup="${target_app}.previous"
        /bin/rm -rf "$replacement" "$backup"
        /usr/bin/ditto "$source_app" "$replacement"
        if [[ -e "$target_app" ]]; then /bin/mv "$target_app" "$backup"; fi
        /bin/mv "$replacement" "$target_app"
        /usr/bin/open "$target_app"
        /bin/rm -rf "$backup" "${source_app:h}"
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [helper.path, preparedApp.path, targetApp.path, String(ProcessInfo.processInfo.processIdentifier)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    nonisolated private static func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus, pipe.fileHandleForReading.readDataToEndOfFile())
    }

    private static func isVersion(_ candidate: String, newerThan installed: String) -> Bool {
        candidate.compare(installed, options: .numeric) == .orderedDescending
    }
}

private struct GitHubRelease: Decodable, Sendable {
    let tagName: String
    let assets: [GitHubAsset]
    enum CodingKeys: String, CodingKey { case tagName = "tag_name", assets }
}

private struct GitHubAsset: Decodable, Sendable {
    let name: String
    let browserDownloadURL: URL
    enum CodingKeys: String, CodingKey { case name, browserDownloadURL = "browser_download_url" }
}

private enum UpdateError: Error {
    case releaseUnavailable, missingDMG, downloadFailed, invalidDMG, invalidApp
    case installPreparationFailed, invalidInstallLocation

    var message: String {
        switch self {
        case .releaseUnavailable: "Couldn’t reach the Fade Out release service."
        case .missingDMG: "The latest release does not include a macOS DMG yet."
        case .downloadFailed: "The update download failed. Please try again."
        case .invalidDMG, .invalidApp: "The downloaded update could not be verified."
        case .installPreparationFailed: "Fade Out couldn’t prepare the update for installation."
        case .invalidInstallLocation: "Move Fade Out to Applications before updating."
        }
    }
}

@main
struct FadeOutApp: App {
    @StateObject private var model = MixerModel()
    @StateObject private var updates = UpdateController()

    var body: some Scene {
        MenuBarExtra {
            MixerView(model: model, updates: updates)
        } label: {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .opacity(model.hasReducedSound ? 0.52 : 1)
                .accessibilityLabel("Fade Out")
        }
        .menuBarExtraStyle(.window)
    }
}
