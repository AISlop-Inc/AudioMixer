import Foundation

// Volume policy and persistence have no dependency on audio capture or UI.
struct VolumeSettings {
    private let defaults: UserDefaults
    private var boostAcknowledged: Set<String> = []
    private(set) var volumes: [String: Double]
    private(set) var muted: Set<String>
    private(set) var maximumBoostPercent: Int
    var pendingBoost: (appKey: String, name: String, volume: Double)?

    var maximumGain: Double { Double(maximumBoostPercent) / 100 }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        maximumBoostPercent = min(
            1000, max(100, defaults.object(forKey: "maximumBoostPercent") as? Int ?? 200))
        // Drops PID keys saved by earlier versions.
        muted = Set((defaults.stringArray(forKey: "mutedApps") ?? []).filter { !Self.isTransient($0) })
        let saved = defaults.dictionary(forKey: "appVolumes") as? [String: Double] ?? [:]
        let limit = Double(maximumBoostPercent) / 100
        volumes = saved.filter { $0.value.isFinite && !Self.isTransient($0.key) }
            .mapValues { min(limit, max(0, $0)) }
        // A saved Boost was approved before it was saved, so a relaunch must not ask again mid-drag.
        boostAcknowledged = Set(volumes.filter { $0.value > 1 }.keys)
    }

    // applicationIdentity keys processes without a bundle ID as "pid-<PID>", and a later process can reuse
    // the PID, so these settings live only in memory.
    private static func isTransient(_ key: String) -> Bool { key.hasPrefix("pid-") }

    private func saveVolumes() {
        defaults.set(volumes.filter { !Self.isTransient($0.key) }, forKey: "appVolumes")
    }

    private func saveMuted() {
        defaults.set(Array(muted.filter { !Self.isTransient($0) }), forKey: "mutedApps")
    }

    func volume(for key: String) -> Double { volumes[key] ?? 1 }

    func displayedVolume(for key: String) -> Double {
        if let request = pendingBoost, request.appKey == key { return request.volume }
        return volume(for: key)
    }

    func gain(for key: String) -> Float { muted.contains(key) ? 0 : Float(volume(for: key)) }

    func needsProcessing(for key: String) -> Bool { gain(for: key) != 1 }

    // Returns false while Boost is awaiting approval or the input is invalid.
    mutating func setVolume(_ value: Double, for key: String, name: String) -> Bool {
        guard value.isFinite else { return false }
        let clamped = min(maximumGain, max(0, value))
        if clamped <= 1 {
            boostAcknowledged.remove(key)
            if pendingBoost?.appKey == key { pendingBoost = nil }
        }
        if clamped > 1, !boostAcknowledged.contains(key) {
            pendingBoost = (key, name, clamped)
            return false
        }
        volumes[key] = clamped
        saveVolumes()
        return true
    }

    mutating func confirmBoost() -> String? {
        guard let request = pendingBoost else { return nil }
        pendingBoost = nil
        boostAcknowledged.insert(request.appKey)
        _ = setVolume(request.volume, for: request.appKey, name: request.name)
        return request.appKey
    }

    mutating func setMuted(_ isMuted: Bool, for key: String) {
        if isMuted { muted.insert(key) } else { muted.remove(key) }
        saveMuted()
    }

    mutating func setBoostLimit(_ percent: Int) {
        maximumBoostPercent = min(1000, max(100, percent))
        let limit = maximumGain
        volumes = volumes.mapValues { min($0, limit) }
        defaults.set(maximumBoostPercent, forKey: "maximumBoostPercent")
        saveVolumes()
        if let request = pendingBoost {
            pendingBoost = limit <= 1 ? nil : (request.appKey, request.name, min(request.volume, limit))
        }
        if limit <= 1 { boostAcknowledged.removeAll() }
    }
}

// Rounds because truncation shows 0.29 as 28% (0.29 * 100 == 28.999999999999996).
func percent(_ volume: Double) -> Int { Int((volume * 100).rounded()) }

func batchVolumeChanges(
    appKeys: [String], selected: Set<String>, current: [String: Double], percent: Int, lowerOnly: Bool
) -> [String: Double] {
    let value = Double(min(100, max(0, percent))) / 100
    return appKeys.reduce(into: [:]) { result, key in
        if selected.contains(key), !lowerOnly || (current[key] ?? 1) > value { result[key] = value }
    }
}

func checkVolumeSettings() {
    let suite = "AudioMixer.self-test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var levels = VolumeSettings(defaults: defaults)
    precondition(!levels.needsProcessing(for: "app"), "Unchanged audio must bypass the mixer")
    precondition(!levels.setVolume(1.8, for: "app", name: "App"))
    precondition(!levels.needsProcessing(for: "app"), "Unapproved Boost must not start processing")
    precondition(levels.volume(for: "app") == 1 && levels.displayedVolume(for: "app") == 1.8)
    precondition(
        defaults.dictionary(forKey: "appVolumes") == nil, "Unapproved Boost must not be saved")
    precondition(levels.confirmBoost() == "app" && levels.volume(for: "app") == 1.8)
    precondition(levels.needsProcessing(for: "app"), "Approved Boost must be processed")
    precondition(levels.setVolume(1, for: "unity", name: "Unity"))
    levels.setMuted(true, for: "unity")
    precondition(levels.needsProcessing(for: "unity"), "Mute must not bypass the tap at 100%")
    levels.setMuted(false, for: "unity")
    precondition(!levels.needsProcessing(for: "unity"), "Unmuting at 100% must bypass the mixer")
    levels.setMuted(true, for: "app")
    precondition(levels.gain(for: "app") == 0)
    precondition(levels.setVolume(0.5, for: "app", name: "App"))
    precondition(levels.needsProcessing(for: "app"), "Reduced audio must be processed")
    precondition(levels.gain(for: "app") == 0, "Volume changes must preserve mute")
    precondition(
        !levels.setVolume(1.6, for: "app", name: "App"),
        "Lowering below 100% must revoke Boost approval")
    levels.setBoostLimit(125)
    precondition(levels.pendingBoost?.volume == 1.25)
    _ = levels.confirmBoost()
    levels.setBoostLimit(110)
    precondition(levels.volume(for: "app") == 1.1)
    levels.setBoostLimit(300)
    precondition(levels.volume(for: "app") == 1.1, "Raising the limit must not raise the volume")
    var restored = VolumeSettings(defaults: defaults)
    precondition(
        restored.volume(for: "app") == 1.1 && restored.muted.contains("app")
            && restored.maximumBoostPercent == 300)
    precondition(
        restored.setVolume(1.4, for: "app", name: "App") && restored.pendingBoost == nil,
        "A saved Boost must stay approved after a relaunch")
    precondition(
        !restored.setVolume(1.4, for: "unity", name: "Unity"),
        "A relaunch must not approve Boost for apps saved at or below 100%")
    precondition(!levels.setVolume(.nan, for: "app", name: "App"))
    precondition(!levels.setVolume(.infinity, for: "app", name: "App"))
    precondition(!levels.setVolume(2, for: "other", name: "Other"))
    levels.setBoostLimit(100)
    precondition(levels.pendingBoost == nil && levels.volume(for: "app") == 1)
    precondition(levels.setVolume(0.3, for: "pid-123", name: "Helper"))
    levels.setMuted(true, for: "pid-123")
    precondition(levels.volume(for: "pid-123") == 0.3 && levels.muted.contains("pid-123"))
    let reloaded = VolumeSettings(defaults: defaults)
    precondition(
        reloaded.volumes["pid-123"] == nil && !reloaded.muted.contains("pid-123")
            && reloaded.muted.contains("app"),
        "PID keys must not be saved because a later process can reuse the PID")
    defaults.set(["pid-7": 0.5, "kept": 0.5], forKey: "appVolumes")
    defaults.set(["pid-7", "kept"], forKey: "mutedApps")
    let cleaned = VolumeSettings(defaults: defaults)
    precondition(
        cleaned.volumes == ["kept": 0.5] && cleaned.muted == ["kept"], "Saved PID keys must be ignored")
    for value in 0...1000 {
        precondition(percent(Double(value) / 100) == value, "\(value)% must not be truncated for display")
    }

    let current = ["keep": 1.5, "loud": 3.0, "quiet": 0.1]
    precondition(
        batchVolumeChanges(
            appKeys: ["keep", "loud", "quiet", "new"], selected: ["loud", "quiet", "new"],
            current: current, percent: 20, lowerOnly: true) == ["loud": 0.2, "new": 0.2])
    precondition(
        batchVolumeChanges(
            appKeys: ["keep", "quiet"], selected: ["quiet"], current: current, percent: 80,
            lowerOnly: false) == ["quiet": 0.8])
    precondition(
        batchVolumeChanges(
            appKeys: ["keep"], selected: [], current: current, percent: 0, lowerOnly: false
        )
        .isEmpty)
    print(
        "PASS: Boost approval, limits, mute, persistence, Boost after relaunch, PID keys not saved, "
            + "percent rounding, invalid input, batch selection")
}
