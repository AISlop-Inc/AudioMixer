import AppKit
import Combine
import CoreAudio

@MainActor
final class MixerModel: ObservableObject {
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var levels: VolumeSettings
    @Published private(set) var managesApps = true
    @Published private(set) var status = localized("Play audio in an app to start adjusting its volume.")
    @Published var batchSelection: Set<String> = []
    @Published var batchLowerOnly = false
    @Published var batchVolumePercent = 20
    @Published var compactDisplay: Bool {
        didSet { defaults.set(compactDisplay, forKey: "compactDisplay") }
    }

    let isPreview: Bool
    private let defaults: UserDefaults
    private var defaultOutput: AudioObjectID = 0
    private var effectsOutput: AudioObjectID = 0
    private var availableOutputs: Set<AudioObjectID> = []
    private var reconfiguredOutputs: Set<AudioObjectID> = []
    private var sessions: [String: TapSession] = [:]
    private var permissionProbe: TapSession?
    private var captureReady = false
    private var timer: Timer?
    private var ticks = 0
    private var hardwareListeners: [PropertyListener] = []
    private var outputListeners: [AudioObjectID: PropertyListener] = [:]
    private var refreshScheduled = false
    private var needsRetry = false
    private var failures: [String: (output: AudioObjectID, retryAt: TimeInterval, attempts: Int)] = [:]

    var hasSessions: Bool { !sessions.isEmpty }
    var batchApps: [AudioApp] { apps.filter { batchSelection.contains($0.appKey) } }

    init(defaults: UserDefaults = .standard, isPreview: Bool = false) {
        self.defaults = defaults
        self.isPreview = isPreview
        levels = VolumeSettings(defaults: defaults)
        compactDisplay = defaults.bool(forKey: "compactDisplay")
        guard !isPreview else { return }
        // Output and process changes are handled as soon as Core Audio reports them.
        hardwareListeners = [
            kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice,
            kAudioHardwarePropertyDevices, kAudioHardwarePropertyProcessObjectList,
        ]
        .compactMap { selector in
            PropertyListener(AudioObjectID(kAudioObjectSystemObject), selector) { [weak self] in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
        }
        requestPermission()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    private func poll() {
        guard managesApps else { return }
        if permissionProbe?.sawPermissionAudio.load(ordering: .relaxed) == true {
            captureReady = true
            permissionProbe?.stop()
            permissionProbe = nil
            refresh()
        }
        // Fallback for missed HAL notifications; sessions normally react to them immediately.
        for session in sessions.values {
            do { try session.updatePlaybackActivity() } catch { status = error.localizedDescription }
        }
        ticks += 1
        // Retry failed output setup every second; otherwise rescan every two seconds.
        if ticks % (needsRetry ? 4 : 8) == 0 { refresh() }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        // One refresh covers the burst of notifications a single device change produces.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshScheduled = false
                if self.managesApps { self.refresh() }
            }
        }
    }

    private func requestPermission() {
        guard !isPreview else { return }
        let probe = TapSession()
        do {
            try probe.requestPermission()
            permissionProbe = probe
            status = localized(
                "Audio capture permission requested. Allow it in the system dialog. If no dialog appears, check System Settings."
            )
        } catch { status = localized("Could not request permission. %@", error.localizedDescription) }
    }

    func openPermissionSettings() {
        NSWorkspace.shared.open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
    }

    private func refresh() {
        guard !isPreview else { return }
        do {
            let fresh = try audioApps()
            let system = AudioObjectID(kAudioObjectSystemObject)
            availableOutputs = Set(try audioOutputs().map(\.id))
            let main = try value(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
            let effects =
                (try? value(system, kAudioHardwarePropertyDefaultSystemOutputDevice, AudioObjectID(0))) ?? main
            defaultOutput = availableOutputs.contains(main) ? main : 0
            effectsOutput = availableOutputs.contains(effects) ? effects : defaultOutput
            observeOutputs()
            needsRetry = false
            for key in Array(sessions.keys)
            where !fresh.contains(where: { $0.appKey == key && !$0.processes.isEmpty }) {
                sessions.removeValue(forKey: key)?.stop()
            }
            // A relaunched app starts without the backoff of its previous processes.
            failures = failures.filter { key, _ in fresh.contains { $0.appKey == key && !$0.processes.isEmpty } }
            for app in fresh where managesApps || sessions[app.appKey] != nil {
                updateSession(app)
            }
            reconfiguredOutputs.removeAll()
            apps = fresh
            batchSelection.formIntersection(Set(fresh.map(\.appKey)))
            if let request = levels.pendingBoost, !fresh.contains(where: { $0.appKey == request.appKey }) {
                cancelBoost()
            }
            // Keep management on without an output; sessions are rebuilt as soon as one appears.
            let noOutput = localized("No output device is available. Adjustments resume when one is connected.")
            if defaultOutput == 0 { needsRetry = true }
            if defaultOutput == 0, sessions.isEmpty {
                status = noOutput
            } else if status == noOutput {
                status = localized(
                    sessions.isEmpty
                        ? "Play audio in an app to start adjusting its volume." : "App volume adjustments are active.")
            }
        } catch {
            needsRetry = true
            status = error.localizedDescription
        }
    }

    // A rate change, for example in Audio MIDI Setup or a Bluetooth profile switch, needs a new tap.
    private func observeOutputs() {
        let watched = availableOutputs.intersection(
            sessions.values.map(\.output) + [defaultOutput, effectsOutput])
        outputListeners = outputListeners.filter { watched.contains($0.key) }
        for device in watched where outputListeners[device] == nil {
            outputListeners[device] = PropertyListener(device, kAudioDevicePropertyNominalSampleRate) {
                [weak self] in
                MainActor.assumeIsolated {
                    self?.reconfiguredOutputs.insert(device)
                    self?.scheduleRefresh()
                }
            }
        }
    }

    // Follow the device the app actually plays to; an idle app waits on the system output it would use.
    private func output(for app: AudioApp) -> AudioObjectID {
        let fallback = app.appKey == systemSoundsAppKey ? effectsOutput : defaultOutput
        let used = Set(
            app.processes.flatMap {
                (try? objects($0, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)) ?? []
            }
        )
        .intersection(availableOutputs)
        // ponytail: one output per app; tap every device if an app plays to several at once.
        return used.isEmpty || used.contains(fallback) ? fallback : used.min()!
    }

    private func updateSession(_ app: AudioApp) {
        guard managesApps, !isPreview else { return }
        let target = output(for: app)
        guard levels.needsProcessing(for: app.appKey), !app.processes.isEmpty, target != 0 else {
            sessions.removeValue(forKey: app.appKey)?.stop()
            failures[app.appKey] = nil
            return
        }
        guard captureReady else { return }
        let old = sessions[app.appKey]
        // Comparing the rate also catches a rate change whose notification was missed.
        if let old, old.hasOutput, old.output == target, old.processes == app.processes,
            !reconfiguredOutputs.contains(target),
            let rate = try? value(target, kAudioDevicePropertyNominalSampleRate, Float64(0)),
            abs(rate - old.sampleRate) < 1
        {
            old.setGain(levels.gain(for: app.appKey))
            return
        }
        old?.setGain(levels.gain(for: app.appKey))
        // Creating aggregates also posts device-list notifications, so failed outputs are retried with backoff.
        let now = ProcessInfo.processInfo.systemUptime
        if let failure = failures[app.appKey], failure.output == target, now < failure.retryAt {
            needsRetry = true
            return
        }
        // On the same output, pause the old path so both never play at once; its muted tap stays until
        // the new one exists. On a new output, the old path keeps playing until the new one is ready.
        if old?.output == target { old?.pausePlayback() }
        let session = TapSession()
        session.setGain(levels.gain(for: app.appKey))
        // Sound effects often come in bursts; keeping IO longer stops the next one from losing its start.
        if app.appKey == systemSoundsAppKey { session.idleDelay = 10 }
        session.onRouteChange = { [weak self] in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        do {
            try session.start(processes: app.processes, output: target)
            old?.stop()
            sessions[app.appKey] = session
            failures[app.appKey] = nil
            observeOutputs()
            status = localized("App volume adjustments are active.")
        } catch {
            needsRetry = true
            let attempts = failures[app.appKey].flatMap { $0.output == target ? $0.attempts : nil } ?? 0
            // Count the delay from the failure, because a slow HAL call can outlast the delay itself.
            let delay = min(30, Double(1 << min(attempts, 5)))
            failures[app.appKey] = (target, ProcessInfo.processInfo.systemUptime + delay, attempts + 1)
            // Stay muted through short setup failures, such as a Bluetooth device that is still connecting.
            // After three failures, play the original audio rather than silencing the app indefinitely.
            // A tap on another output no longer reaches the app, so it is released right away.
            if session.isMuting, attempts < 3 {
                old?.stop()
                sessions[app.appKey] = session
            } else if old?.output != target || attempts >= 3 {
                old?.stop()
                sessions.removeValue(forKey: app.appKey)
            }
            status = localized("Could not start adjusting this output. Retrying. %@", error.localizedDescription)
            fputs("AudioMixer start failed: \(error.localizedDescription)\n", stderr)
        }
    }

    func setVolume(_ app: AudioApp, _ volume: Double) {
        if levels.setVolume(volume, for: app.appKey, name: app.name) { updateSession(app) }
    }

    func setMuted(_ app: AudioApp, _ isMuted: Bool) {
        levels.setMuted(isMuted, for: app.appKey)
        updateSession(app)
    }

    func cancelBoost() { levels.pendingBoost = nil }

    func confirmBoost() {
        guard let request = levels.pendingBoost,
            let app = apps.first(where: { $0.appKey == request.appKey })
        else {
            cancelBoost()
            return
        }
        _ = levels.confirmBoost()
        updateSession(app)
    }

    func setBoostLimit(_ percent: Int) {
        levels.setBoostLimit(percent)
        for app in apps where sessions[app.appKey] != nil { updateSession(app) }
    }

    func applyBatchVolume() {
        let changes = batchVolumeChanges(
            appKeys: apps.map(\.appKey), selected: batchSelection, current: levels.volumes,
            percent: batchVolumePercent, lowerOnly: batchLowerOnly)
        for app in batchApps {
            if let volume = changes[app.appKey] { setVolume(app, volume) }
        }
        if let request = levels.pendingBoost, batchSelection.contains(request.appKey) { cancelBoost() }
        let message =
            batchLowerOnly
            ? "Reduced selected app volume to at most %2$ld%% (%1$ld selected)."
            : "Set selected app volume to %2$ld%% (%1$ld selected)."
        status = localized(message, changes.count, batchVolumePercent)
    }

    func setBatchMuted(_ isMuted: Bool) {
        let selected = batchApps
        for app in selected { setMuted(app, isMuted) }
        status = localized(
            isMuted ? "Muted selection (%ld selected)." : "Unmuted selection (%ld selected).", selected.count)
    }

    func resumeManagement() {
        managesApps = true
        status = localized("Automatic volume adjustment is on.")
        if !captureReady, permissionProbe == nil { requestPermission() }
        refresh()
    }

    func stopAll() {
        managesApps = false
        cancelBoost()
        permissionProbe?.stop()
        permissionProbe = nil
        for session in sessions.values { session.stop() }
        sessions.removeAll()
        failures.removeAll()
        status = localized("Adjustments paused. Original audio is playing.")
    }

    deinit { timer?.invalidate() }

    #if DEBUG
        static func checkPreview() {
            let settingKeys: Set<String> = ["compactDisplay", "maximumBoostPercent", "appVolumes", "mutedApps"]
            let savedDefaults =
                UserDefaults.standard.dictionaryRepresentation().filter { settingKeys.contains($0.key) } as NSDictionary
            let model = preview()
            model.resumeManagement()
            model.applyBatchVolume()
            model.setBatchMuted(true)
            model.compactDisplay = true
            model.setBoostLimit(300)
            model.setVolume(model.apps[0], 1.5)
            precondition(model.levels.pendingBoost != nil)
            let savedVolumes = model.levels.volumes
            let savedMuted = model.levels.muted
            model.stopAll()
            precondition(!model.managesApps && model.levels.pendingBoost == nil)
            precondition(model.levels.volumes == savedVolumes && model.levels.muted == savedMuted)
            model.resumeManagement()
            precondition(model.managesApps)
            precondition(model.apps.count == 3 && model.compactDisplay)
            precondition(model.timer == nil && model.permissionProbe == nil && model.sessions.isEmpty)
            precondition(model.hardwareListeners.isEmpty && model.defaultOutput == 0)
            let currentDefaults =
                UserDefaults.standard.dictionaryRepresentation().filter { settingKeys.contains($0.key) } as NSDictionary
            precondition(savedDefaults.isEqual(currentDefaults))
            precondition(preview(compact: true).compactDisplay)
            precondition(preview(pendingBoost: true).levels.pendingBoost != nil)
            precondition(!preview(paused: true).managesApps)
            print("PASS: Preview controls leave audio and standard preferences untouched")
        }

        static func preview(compact: Bool = false, pendingBoost: Bool = false, paused: Bool = false) -> MixerModel {
            let defaults = UserDefaults(suiteName: "dev.mattyatea.AudioMixer.preview")!
            defaults.removePersistentDomain(forName: "dev.mattyatea.AudioMixer.preview")
            let model = MixerModel(defaults: defaults, isPreview: true)
            model.compactDisplay = compact
            model.apps = [
                AudioApp(
                    name: "Safari", processes: [],
                    icon: NSImage(systemSymbolName: "safari", accessibilityDescription: nil), appKey: "preview.safari"),
                AudioApp(
                    name: "Music", processes: [],
                    icon: NSImage(systemSymbolName: "music.note", accessibilityDescription: nil),
                    appKey: "preview.music"),
                AudioApp(
                    name: "Discord", processes: [],
                    icon: NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: nil),
                    appKey: "preview.discord"),
            ]
            model.setVolume(model.apps[0], 0.4)
            model.setVolume(model.apps[1], 1.25)
            model.confirmBoost()
            model.setMuted(model.apps[2], true)
            model.batchSelection = [model.apps[0].appKey, model.apps[1].appKey]
            if pendingBoost { model.setVolume(model.apps[0], 1.5) }
            if paused { model.stopAll() }
            return model
        }
    #endif
}
