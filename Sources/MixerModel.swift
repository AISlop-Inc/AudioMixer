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
    private var output: AudioObjectID = 0
    private var sessions: [String: TapSession] = [:]
    private var originalRates: [AudioObjectID: (before: Double, applied: Double)] = [:]
    private var permissionProbe: TapSession?
    private var captureReady = false
    private var timer: Timer?
    private var ticks = 0

    var hasSessions: Bool { !sessions.isEmpty }
    var batchApps: [AudioApp] { apps.filter { batchSelection.contains($0.appKey) } }

    init(defaults: UserDefaults = .standard, isPreview: Bool = false) {
        self.defaults = defaults
        self.isPreview = isPreview
        levels = VolumeSettings(defaults: defaults)
        compactDisplay = defaults.bool(forKey: "compactDisplay")
        guard !isPreview else { return }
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
        // ponytail: resumes may wait 250ms; use notifications when they reliably fire on supported macOS.
        for session in sessions.values {
            do { try session.updatePlaybackActivity() } catch { status = error.localizedDescription }
        }
        ticks += 1
        if ticks % 8 == 0 { refresh() }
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
            let defaultID = try value(
                AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                AudioObjectID(0))
            guard try audioOutputs().contains(where: { $0.id == defaultID }) else {
                stopAll()
                apps = fresh
                status = localized("Output device disconnected. Check the system output device.")
                return
            }
            if output != defaultID {
                output = defaultID
                restartOutput()
            }
            for key in Array(sessions.keys)
            where !fresh.contains(where: { $0.appKey == key && !$0.processes.isEmpty }) {
                sessions.removeValue(forKey: key)?.stop()
            }
            if sessions.isEmpty { restoreRates() }
            for app in fresh where managesApps || sessions[app.appKey] != nil {
                updateSession(app)
            }
            apps = fresh
            batchSelection.formIntersection(Set(fresh.map(\.appKey)))
            if let request = levels.pendingBoost, !fresh.contains(where: { $0.appKey == request.appKey }) {
                cancelBoost()
            }
        } catch { status = error.localizedDescription }
    }

    private func updateSession(_ app: AudioApp) {
        guard managesApps, !isPreview else { return }
        guard levels.needsProcessing(for: app.appKey), !app.processes.isEmpty else {
            sessions.removeValue(forKey: app.appKey)?.stop()
            if sessions.isEmpty { restoreRates() }
            return
        }
        guard captureReady else { return }
        if let session = sessions[app.appKey], session.processes == app.processes {
            session.setGain(levels.gain(for: app.appKey))
            return
        }
        let old = sessions[app.appKey]
        old?.pausePlayback()
        let session = TapSession()
        session.setGain(levels.gain(for: app.appKey))
        do {
            try session.start(processes: app.processes, output: output)
            rememberRate(session)
            old?.stop()
            sessions[app.appKey] = session
            status = localized("App volume adjustments are active.")
        } catch {
            rememberRate(session)
            if sessions.isEmpty { restoreRates() }
            status = error.localizedDescription
            fputs("AudioMixer start failed: \(error.localizedDescription)\n", stderr)
        }
    }

    private func rememberRate(_ session: TapSession) {
        if let before = session.originalOutputRate, originalRates[output] == nil {
            originalRates[output] = (before, session.outputSampleRate)
        }
    }

    private func restoreRates() {
        for (device, rates) in originalRates {
            do {
                // Preserve a rate the user changed independently while the mixer was running.
                let current = try value(device, kAudioDevicePropertyNominalSampleRate, Float64(0))
                if abs(current - rates.applied) < 1 { try setSampleRate(device, rates.before) }
            } catch { fputs("AudioMixer rate restore failed: \(error.localizedDescription)\n", stderr) }
        }
        originalRates.removeAll()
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

    private func restartOutput() {
        for session in sessions.values { session.pausePlayback() }
        restoreRates()
        for session in sessions.values {
            do {
                try session.restartOutput(output)
                rememberRate(session)
            } catch {
                rememberRate(session)
                status = localized("Output switching failed; audio is muted. %@", error.localizedDescription)
                fputs("AudioMixer output restart failed: \(error.localizedDescription)\n", stderr)
            }
        }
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
        restoreRates()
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
            precondition(model.originalRates.isEmpty && model.output == 0)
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
