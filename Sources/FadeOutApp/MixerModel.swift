import AppKit
import Combine
import Darwin
import FadeOutAudio
import OSLog
import ServiceManagement

struct AppRow: Identifiable {
    let id: String
    let bundleID: String
    let name: String
    let icon: NSImage
    let sortPriority: AppSortPriority
    var volume: Double
}

@MainActor
final class MixerModel: ObservableObject {
    private let logger = Logger(subsystem: "com.howldev.fadeout", category: "MixerModel")
    @Published private(set) var rows: [AppRow] = []
    @Published private(set) var devices: [OutputDevice] = []
    @Published var masterVolume: Double
    @Published var selectedOutputUID: String
    @Published var launchAtLogin = false
    @Published var errorMessage: String?

    private let engine: AudioControlling
    private let monitor: AppMonitor
    private let settings: SettingsStore
    private var rememberedUnmuted: [String: Double] = [:]
    private var retryAfter: [UInt32: (output: OutputDevice, time: TimeInterval, message: String)] = [:]
    private var observedProcesses: [AudioProcess] = []
    private var mixerOwnerByProcess: [UInt32: String] = [:]
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var followsSystemOutput: Bool
    private var didRequestCaptureThisLaunch = false
    private var captureAccessRequest: AudioHardwareSnapshot.CaptureAccessRequest?

    var hasReducedSound: Bool { masterVolume < 0.999 || rows.contains { $0.volume < 0.999 } }

    init(engine: AudioControlling = CoreAudioEngine(), monitor: AppMonitor = AppMonitor(),
         settings: SettingsStore = SettingsStore(), previewRows: [AppRow]? = nil) {
        self.engine = engine
        self.monitor = monitor
        self.settings = settings
        masterVolume = settings.masterVolume
        // Always follow the Mac's current system output. Fade Out no longer retains or
        // presents a separate routing choice.
        selectedOutputUID = ""
        followsSystemOutput = true
        settings.outputDeviceUID = nil
#if arch(x86_64)
        launchAtLogin = fallbackLoginItemIsInstalled
#else
        launchAtLogin = SMAppService.mainApp.status == .enabled || fallbackLoginItemIsInstalled
#endif
        if let previewRows {
            rows = previewRows
            return
        }
        monitor.onChange = { [weak self] processes, devices, defaultID in
            Task { @MainActor [weak self] in self?.update(processes, devices: devices, defaultID: defaultID) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        lifecycleObservers.append(workspace.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.rebuildRows() }
        })
        lifecycleObservers.append(workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.rebuildRows() }
        })
        lifecycleObservers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.engine.stopAll() }
        })
        lifecycleObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.monitor.stop(); self?.monitor.start() }
        })
        lifecycleObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.stop() }
        })
        // Populate the menu immediately; HAL discovery is independent and may complete later.
        rebuildRows()
        monitor.start()
    }

    private func update(_ processes: [AudioProcess], devices: [OutputDevice], defaultID: UInt32?) {
        let audible = processes.filter { process in
            process.bundleID != "com.howldev.fadeout" && process.pid != ProcessInfo.processInfo.processIdentifier
        }
        let removed = Set(observedProcesses.map(\.id)).subtracting(audible.map(\.id))
        for id in removed {
            retryAfter[id] = nil
            engine.remove(processID: id)
        }
        observedProcesses = audible
        logger.info("HAL reports \(audible.count, privacy: .public) registered audio clients")
        if !audible.isEmpty { captureAccessRequest = nil }
        self.devices = devices
        if followsSystemOutput || selectedOutputUID.isEmpty || !devices.contains(where: { $0.uid == selectedOutputUID }) {
            selectedOutputUID = OutputDevice.current(in: devices, defaultID: defaultID)?.uid ?? ""
        }
        rebuildRows()
        if hasReducedSound { requestCaptureAccessIfNeeded() }
        syncAudio()
    }

    private func rebuildRows() {
        let fallbackIcon = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil) ?? NSImage()
        let runningApps = NSWorkspace.shared.runningApplications.filter {
            // Audio players may deliberately run as accessory/menu-bar apps (Aural is one).
            // Keep real UI applications while still rejecting prohibited daemon processes.
            ($0.activationPolicy == .regular || $0.activationPolicy == .accessory) &&
                !$0.isTerminated &&
                $0.bundleIdentifier != "com.howldev.fadeout" &&
                $0.bundleIdentifier != nil &&
                !AppVisibilityPolicy.isHelperProcess(
                    bundleID: $0.bundleIdentifier ?? "",
                    name: $0.localizedName ?? ""
                )
        }

        var visible: [String: AppRow] = [:]
        var owners: [UInt32: String] = [:]
        for process in observedProcesses {
            guard let identity = canonicalIdentity(for: process, among: runningApps) else { continue }
            guard !isHelperIdentity(bundleID: identity.bundleID, name: identity.name) else { continue }
            owners[process.id] = identity.bundleID
            let category = identity.app.flatMap(appCategoryIdentifier(for:))
            guard AppVisibilityPolicy.shouldShow(bundleID: identity.bundleID,
                                                   name: identity.name,
                                                   categoryIdentifier: category,
                                                   isActivelyProducingSound: process.isRunningOutput) else { continue }
            visible[identity.bundleID] = AppRow(
                id: identity.bundleID,
                bundleID: identity.bundleID,
                name: identity.name,
                icon: identity.app?.icon ?? fallbackIcon,
                sortPriority: AppSortPriority.classify(
                    bundleID: identity.bundleID,
                    name: identity.name,
                    categoryIdentifier: category
                ),
                volume: settings.volume(for: identity.bundleID)
            )
        }

        // Some music players run only in the menu bar or do not register a Core Audio client
        // until playback starts. Keep recognized launched players available so their saved level
        // is ready and is applied as soon as their audio process appears.
        for app in runningApps {
            guard let bundleID = app.bundleIdentifier, visible[bundleID] == nil else { continue }
            let name = app.localizedName ?? bundleID
            guard !isHelperIdentity(bundleID: bundleID, name: name) else { continue }
            let category = appCategoryIdentifier(for: app)
            guard !AppVisibilityPolicy.isHelperProcess(bundleID: bundleID, name: name) else { continue }
            let normalizedCategory = category?.lowercased() ?? ""
            let isKnownPlayer = MusicAppDirectory.contains(bundleID: bundleID, name: name)
            let isMusicCategory = normalizedCategory.contains("music") || normalizedCategory.contains("audio")
            guard isKnownPlayer || isMusicCategory else { continue }
            let priority = AppSortPriority.classify(bundleID: bundleID,
                                                    name: name,
                                                    categoryIdentifier: category)
            guard priority == .music else { continue }
            visible[bundleID] = AppRow(
                id: bundleID,
                bundleID: bundleID,
                name: name,
                icon: app.icon ?? fallbackIcon,
                sortPriority: priority,
                volume: settings.volume(for: bundleID)
            )
        }

        mixerOwnerByProcess = owners
        rows = visible.values.sorted {
            if $0.sortPriority != $1.sortPriority { return $0.sortPriority < $1.sortPriority }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Core Audio and AppKit do not always agree on helper metadata. Keep this final guard in
    /// the row builder so a helper can never escape as its own channel on unusual app bundles.
    private func isHelperIdentity(bundleID: String, name: String) -> Bool {
        let identity = "\(bundleID) \(name)".lowercased()
        let markers = [
            " helper", ".helper", "networking", "renderer", "web content", "webcontent",
            "gpu process", ".gpu", "graphics and media"
        ]
        return markers.contains(where: identity.contains)
    }

    private func canonicalIdentity(for process: AudioProcess, among apps: [NSRunningApplication])
        -> (bundleID: String, name: String, app: NSRunningApplication?)? {
        let directApp = NSRunningApplication(processIdentifier: process.pid)
        let ownerBundleID = owningApplicationBundleID(for: process.pid)
        let identifiers = [ownerBundleID, process.bundleID, directApp?.bundleIdentifier]
            .compactMap { $0 }
            .filter { !$0.isEmpty }

        let directName = directApp?.localizedName ?? ""
        let normalizedDirectName = directName.lowercased()

        // Safari's renderer can advertise its own bundle as if it were an application. It is
        // always controlled by the Safari row and must never appear as a separate channel.
        if normalizedDirectName.contains("safari graphics and media") ||
            process.bundleID.lowercased().contains("safari.graphics") {
            guard let safari = apps.first(where: { $0.bundleIdentifier == "com.apple.Safari" }) else {
                return nil
            }
            return ("com.apple.Safari", safari.localizedName ?? "Safari", safari)
        }

        // Fold helpers named "<App> Helper" or "<App> Graphics…" into their visible parent
        // before considering the helper's own exact bundle identifier.
        if let app = apps
            .filter({ candidate in
                guard (candidate.activationPolicy == .regular || candidate.activationPolicy == .accessory),
                      let name = candidate.localizedName?.lowercased() else { return false }
                return normalizedDirectName.hasPrefix(name + " ")
            })
            .max(by: { ($0.localizedName?.count ?? 0) < ($1.localizedName?.count ?? 0) }),
           let bundleID = app.bundleIdentifier {
            return (bundleID, app.localizedName ?? bundleID, app)
        }

        // A browser can expose several audible renderer/GPU processes. Prefer the outer .app
        // bundle discovered from the executable path, then exact and reverse-DNS parent matches.
        for identifier in identifiers {
            if let app = apps.first(where: { $0.bundleIdentifier == identifier }),
               let bundleID = app.bundleIdentifier {
                return (bundleID, app.localizedName ?? bundleID, app)
            }
        }
        for identifier in identifiers {
            if let app = apps
                .filter({ candidate in
                    guard let bundleID = candidate.bundleIdentifier else { return false }
                    return identifier.hasPrefix(bundleID + ".")
                })
                .max(by: { ($0.bundleIdentifier?.count ?? 0) < ($1.bundleIdentifier?.count ?? 0) }),
               let bundleID = app.bundleIdentifier {
                return (bundleID, app.localizedName ?? bundleID, app)
            }
        }

        // Unresolved renderer/helper processes should never become duplicate mixer rows.
        if AppVisibilityPolicy.isHelperProcess(bundleID: process.bundleID, name: directName) { return nil }

        // A HAL client that cannot be resolved to a regular .app is a daemon/process, not a
        // mixer channel (for example assistantd or com.apple.accessibility.heard).
        return nil
    }

    private func appCategoryIdentifier(for app: NSRunningApplication) -> String? {
        guard let url = app.bundleURL, let bundle = Bundle(url: url) else { return nil }
        return bundle.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String
    }

    private func owningApplicationBundleID(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4_096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let components = String(cString: buffer).split(separator: "/", omittingEmptySubsequences: true)
        guard let appIndex = components.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        let bundlePath = "/" + components[...appIndex].joined(separator: "/")
        return Bundle(path: bundlePath)?.bundleIdentifier
    }

    func setMaster(_ value: Double) {
        masterVolume = value
        settings.masterVolume = value
        beginCaptureIfNeeded(for: value)
        syncAudio()
    }

    func setVolume(_ value: Double, for row: AppRow) {
        setVolumes([row.bundleID: value])
    }

    func setVolume(_ value: Double, for groupedRows: [AppRow]) {
        setVolumes(Dictionary(uniqueKeysWithValues: groupedRows.map { ($0.bundleID, value) }))
    }

    func toggleMute(_ row: AppRow) {
        let newValue = row.volume == 0 ? rememberedUnmuted[row.bundleID] ?? 1 : 0
        if row.volume > 0 { rememberedUnmuted[row.bundleID] = row.volume }
        setVolume(newValue, for: row)
    }

    func toggleMute(_ groupedRows: [AppRow]) {
        let liveRows = rows.filter { candidate in
            groupedRows.contains(where: { $0.bundleID == candidate.bundleID })
        }
        let shouldMute = liveRows.contains { $0.volume > 0 }
        var changes: [String: Double] = [:]
        for row in liveRows {
            if shouldMute {
                if row.volume > 0 { rememberedUnmuted[row.bundleID] = row.volume }
                changes[row.bundleID] = 0
            } else {
                changes[row.bundleID] = rememberedUnmuted[row.bundleID] ?? 1
            }
        }
        setVolumes(changes)
    }

    private func setVolumes(_ changes: [String: Double]) {
        guard !changes.isEmpty else { return }
        for (bundleID, value) in changes {
            settings.setVolume(value, for: bundleID)
            if value > 0 { rememberedUnmuted[bundleID] = value }
            for index in rows.indices where rows[index].bundleID == bundleID {
                rows[index].volume = value
            }
        }
        if changes.values.contains(where: { $0 < 0.999 }) { requestCaptureAccessIfNeeded() }
        syncAudio()
    }

    private func beginCaptureIfNeeded(for value: Double) {
        guard value < 0.999 else { return }
        requestCaptureAccessIfNeeded()
    }

    private func requestCaptureAccessIfNeeded() {
        guard !didRequestCaptureThisLaunch else { return }
        didRequestCaptureThisLaunch = true
        do {
            captureAccessRequest = try AudioHardwareSnapshot.requestCaptureAccess()
            // TCC updates asynchronously after the user responds. Refresh both promptly and
            // once more after the permission sheet has had time to close.
            Task { @MainActor [weak self] in
                // The consent sheet is asynchronous and the user may take several seconds.
                // Refresh for a bounded period so the newly authorized process list is picked
                // up without requiring a manual app restart.
                for _ in 0..<30 {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self else { return }
                    self.monitor.refresh()
                    if !self.observedProcesses.isEmpty { return }
                }
            }
        } catch {
            errorMessage = "System Audio Recording is unavailable. Allow Fade Out in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen Fade Out."
        }
    }

    func chooseOutput(_ uid: String) {
        selectedOutputUID = uid
        followsSystemOutput = false
        settings.outputDeviceUID = uid
        engine.stopAll()
        syncAudio()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        if enabled {
#if arch(x86_64)
            // SMAppService can return "Operation not permitted" for ad-hoc signed
            // universal apps on Intel. Use the standard per-user LaunchAgent path
            // directly on the Intel slice instead of showing a failing permission flow.
            do {
                try installFallbackLoginItem()
                launchAtLogin = true
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
                launchAtLogin = false
            }
#else
            do {
                try SMAppService.mainApp.register()
                launchAtLogin = SMAppService.mainApp.status != .notRegistered
                errorMessage = nil
            } catch {
                // Some Intel Macs reject SMAppService registration for locally or
                // ad-hoc signed builds. A per-user LaunchAgent provides the same
                // behaviour without requiring architecture-specific permission.
                do {
                    try installFallbackLoginItem()
                    launchAtLogin = true
                    errorMessage = nil
                    logger.notice("Using LaunchAgent fallback for launch at login: \(error.localizedDescription, privacy: .public)")
                } catch {
                    errorMessage = error.localizedDescription
                    launchAtLogin = false
                }
            }
#endif
        } else {
#if arch(x86_64)
            do {
                try removeFallbackLoginItem()
                launchAtLogin = false
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
                launchAtLogin = fallbackLoginItemIsInstalled
            }
#else
            do {
                if SMAppService.mainApp.status != .notRegistered {
                    try SMAppService.mainApp.unregister()
                }
                try removeFallbackLoginItem()
                launchAtLogin = false
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
                launchAtLogin = SMAppService.mainApp.status != .notRegistered || fallbackLoginItemIsInstalled
            }
#endif
        }
    }

    private var fallbackLoginItemURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("com.howldev.fadeout.launch-at-login.plist")
    }

    private var fallbackLoginItemIsInstalled: Bool {
        FileManager.default.fileExists(atPath: fallbackLoginItemURL.path)
    }

    private func installFallbackLoginItem() throws {
        let url = fallbackLoginItemURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let appURL = Bundle.main.bundleURL.standardizedFileURL
        guard appURL.pathExtension == "app" else {
            throw NSError(domain: "FadeOutLoginItem", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Move Fade Out to Applications before enabling Launch at login."])
        }
        let propertyList: [String: Any] = [
            "Label": "com.howldev.fadeout.launch-at-login",
            // Intel login sessions can expose Core Audio before its process-tap service is
            // actually ready. Delay launch briefly so Fade Out starts cleanly after reboot.
            "ProgramArguments": [
                "/bin/zsh", "-c",
                "/bin/sleep 3; exec /usr/bin/open -gja \"$1\"",
                "fadeout-login", appURL.path
            ],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: propertyList,
                                                      format: .xml,
                                                      options: 0)
        try data.write(to: url, options: .atomic)
        guard (try? PropertyListSerialization.propertyList(from: Data(contentsOf: url),
                                                           options: [], format: nil)) != nil else {
            throw NSError(domain: "FadeOutLoginItem", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Fade Out couldn’t save its login item."])
        }
    }

    private func removeFallbackLoginItem() throws {
        guard fallbackLoginItemIsInstalled else { return }
        try FileManager.default.removeItem(at: fallbackLoginItemURL)
    }

    private func syncAudio() {
        guard let output = devices.first(where: { $0.uid == selectedOutputUID }) else {
            engine.stopAll()
            return
        }
        var firstError: String?
        var mappedCount = 0
        for process in observedProcesses {
            guard let bundleID = mixerOwnerByProcess[process.id],
                  let row = rows.first(where: { $0.bundleID == bundleID }) else {
                engine.remove(processID: process.id)
                continue
            }
            let route = followsSystemOutput
                ? OutputDevice.route(for: process.outputIDs, in: devices, fallback: output)
                : output
            guard let route else {
                engine.remove(processID: process.id)
                if row.volume * masterVolume < 0.9999 && firstError == nil {
                    firstError = "\(row.name) is using an unavailable or multiple outputs. Mixing paused."
                }
                continue
            }
            let now = ProcessInfo.processInfo.systemUptime
            if let retry = retryAfter[process.id], retry.output == route, now < retry.time,
               row.volume * masterVolume < 0.9999 {
                if firstError == nil { firstError = retry.message }
                continue
            }
            retryAfter[process.id] = nil
            mappedCount += 1
            do {
                try engine.setGain(Float(row.volume * masterVolume), for: process, output: route)
            } catch {
                engine.remove(processID: process.id)
                let message = "\(row.name): \(error.localizedDescription)"
                retryAfter[process.id] = (route, now + 3, message)
                if firstError == nil { firstError = message }
            }
        }
        logger.info("Mapped \(mappedCount, privacy: .public) of \(self.observedProcesses.count, privacy: .public) active processes to app rows")
        errorMessage = firstError
    }

    func stop() {
        monitor.stop()
        engine.stopAll()
        for observer in lifecycleObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        lifecycleObservers.removeAll()
    }

    static func preview() -> MixerModel {
        let icon = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil) ?? NSImage()
        let rows = [
            AppRow(id: "com.example.music", bundleID: "com.example.music",
                   name: "Music", icon: icon, sortPriority: .music, volume: 0.64),
            AppRow(id: "com.example.browser", bundleID: "com.example.browser",
                   name: "Browser", icon: icon, sortPriority: .browser, volume: 1)
        ]
        return MixerModel(engine: PreviewAudioEngine(), previewRows: rows)
    }
}

private final class PreviewAudioEngine: AudioControlling {
    func setGain(_ gain: Float, for process: AudioProcess, output: OutputDevice) throws {}
    func remove(processID: UInt32) {}
    func stopAll() {}
}
