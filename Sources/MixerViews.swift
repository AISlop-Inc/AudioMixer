import ServiceManagement
import SwiftUI

struct MixerPanel: View {
    @ObservedObject var model: MixerModel
    @ViewBuilder private func appIcon(_ app: AudioApp) -> some View {
        let isBoosted = model.levels.volume(for: app.appKey) > 1
        Group {
            if let icon = app.icon {
                Image(nsImage: icon)
                    .resizable()
            } else {
                Image(systemName: "app.fill")
                    .resizable()
            }
        }
        .frame(width: 20, height: 20)
        .help(isBoosted ? localized("%@ — Boost enabled", app.name) : app.name)
        .accessibilityLabel(app.name)
    }

    private func muteButton(_ app: AudioApp) -> some View {
        let isMuted = model.levels.muted.contains(app.appKey)
        return Button {
            model.setMuted(app, !isMuted)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                if !model.compactDisplay { Text(isMuted ? localized("Muted") : localized("Sound on")) }
            }
            .font(.caption)
            .frame(minWidth: model.compactDisplay ? 24 : 78, minHeight: 24)
        }
        .buttonStyle(.borderless)
        .help(localized(isMuted ? "%@ is muted. Click to turn sound on." : "%@ has sound on. Click to mute.", app.name))
        .accessibilityLabel(localized(isMuted ? "Unmute %@" : "Mute %@", app.name))
        .accessibilityValue(isMuted ? localized("Muted") : localized("Sound on"))
    }

    private func volumeSlider(_ app: AudioApp) -> some View {
        NativeVolumeSlider(
            volume: Binding(
                get: { model.levels.volume(for: app.appKey) },
                set: { model.setVolume(app, $0) }),
            maximum: model.levels.maximumGain,
            label: localized("Volume for %@. Boost is to the right of the 100%% mark.", app.name)
        )
        .frame(height: 22)
        .help(localized("%@ — %ld%% — Boost above 100%%", app.name, percent(model.levels.volume(for: app.appKey))))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized("App Volume"))
                .font(.headline)
            Text(
                localized(
                    model.managesApps
                        ? "App volumes and mute settings are applied."
                        : "Adjustments paused. Original audio is playing.")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2, reservesSpace: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if model.apps.isEmpty {
                Text(localized("No running apps."))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: model.compactDisplay ? 6 : 14) {
                        ForEach(model.apps) { app in
                            let volume = model.levels.volume(for: app.appKey)
                            if model.compactDisplay {
                                HStack(spacing: 8) {
                                    appIcon(app)
                                    volumeSlider(app)
                                    muteButton(app)
                                }
                            } else {
                                VStack(spacing: 4) {
                                    HStack(spacing: 6) {
                                        appIcon(app)
                                        Text(app.name)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 2)
                                        Text(
                                            "\(percent(volume))%\(volume > 1 ? " Boost" : "")"
                                        )
                                        .foregroundStyle(
                                            volume > 1 ? Color.accentColor : Color.secondary
                                        )
                                        .monospacedDigit()
                                        muteButton(app)
                                    }
                                    HStack(spacing: 6) {
                                        Image(systemName: "speaker.fill")
                                            .foregroundStyle(.secondary)
                                        VStack(spacing: 0) {
                                            volumeSlider(app)
                                            GeometryReader { proxy in
                                                Text("100%")
                                                    .font(.system(size: 9))
                                                    .foregroundStyle(.secondary)
                                                    .position(
                                                        x: proxy.size.width / CGFloat(model.levels.maximumGain), y: 6)
                                            }
                                            .frame(height: 12)
                                        }
                                        Image(systemName: "speaker.wave.3.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: min(320, CGFloat(model.apps.count) * (model.compactDisplay ? 32 : 76)))
                .disabled(!model.managesApps)
            }
            Divider()
            AdjustmentToggle(model: model)
        }
        .font(.system(size: 12))
        .padding(14)
        .frame(width: 310)
        .alert(
            localized("Allow volume above 100%?"),
            isPresented: Binding(
                get: { model.isPreview && model.levels.pendingBoost != nil },
                set: { if !$0 { model.cancelBoost() } }),
            presenting: model.levels.pendingBoost
        ) { request in
            Button(localized("Increase to %ld%%", percent(request.volume))) { model.confirmBoost() }
            Button(localized("Cancel"), role: .cancel) { model.cancelBoost() }
        } message: { request in
            Text(
                localized(
                    "%@ will play at %ld%%. Above 100%%, audio may distort or be uncomfortably loud.", request.name,
                    percent(request.volume)))
        }

    }
}

private struct AdjustmentToggle: View {
    @ObservedObject var model: MixerModel

    var body: some View {
        Toggle(
            localized("Volume adjustments"),
            isOn: Binding(
                get: { model.managesApps },
                set: { enabled in
                    if enabled { model.resumeManagement() } else { model.stopAll() }
                })
        )
        .toggleStyle(.switch)
        .controlSize(.small)
    }
}

private struct BatchSettings: View {
    @ObservedObject var model: MixerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(localized("Adjust several apps"))
                .font(.headline)
            Text(localized("Choose apps, then apply a volume or change their mute state."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(localized("1. Choose apps")).fontWeight(.medium)
                    Spacer()
                    Text(localized("%ld selected", model.batchApps.count)).foregroundStyle(.secondary)
                }
                HStack {
                    Button(localized("Select All")) { model.batchSelection = Set(model.apps.map(\.appKey)) }
                    Button(localized("Deselect All")) { model.batchSelection.removeAll() }
                }
                .controlSize(.small)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.apps) { app in
                            Toggle(
                                isOn: Binding(
                                    get: { model.batchSelection.contains(app.appKey) },
                                    set: { checked in
                                        if checked {
                                            model.batchSelection.insert(app.appKey)
                                        } else {
                                            model.batchSelection.remove(app.appKey)
                                        }
                                    })
                            ) {
                                HStack(spacing: 6) {
                                    if let icon = app.icon {
                                        Image(nsImage: icon)
                                            .resizable()
                                            .frame(width: 18, height: 18)
                                    }
                                    Text(app.name)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(percent(model.levels.volume(for: app.appKey)))%")
                                        .monospacedDigit()
                                    Image(
                                        systemName: model.levels.muted.contains(app.appKey)
                                            ? "speaker.slash.fill" : "speaker.wave.2.fill"
                                    )
                                    .frame(width: 16)
                                    .accessibilityLabel(
                                        model.levels.muted.contains(app.appKey)
                                            ? localized("Muted") : localized("Sound on")
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: min(140, CGFloat(model.apps.count) * 26 + 8))
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(localized("2. Set volume")).fontWeight(.medium)
                    Spacer()
                    Text("\(model.batchVolumePercent)%")
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                }
                Slider(
                    value: Binding(
                        get: { Double(model.batchVolumePercent) },
                        set: { model.batchVolumePercent = min(100, max(0, Int($0))) }), in: 0...100
                )
                .accessibilityLabel(localized("Volume to apply to selected apps"))
                .help("\(model.batchVolumePercent)%")
                Toggle(localized("Keep quieter apps unchanged"), isOn: $model.batchLowerOnly)
                Text(
                    localized(
                        model.batchLowerOnly
                            ? "Apps below %ld%% stay at their current volume."
                            : "Every selected app will be set to %ld%%.",
                        model.batchVolumePercent)
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Button {
                    model.applyBatchVolume()
                } label: {
                    Text(
                        localized(
                            model.batchLowerOnly ? "Limit %1$ld apps to %2$ld%%" : "Set %1$ld apps to %2$ld%%",
                            model.batchApps.count, model.batchVolumePercent)
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.batchApps.isEmpty)
                Text(localized("Changing volume does not unmute apps."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Text(localized("Mute selected apps")).foregroundStyle(.secondary)
                Spacer()
                Button(localized("Mute")) { model.setBatchMuted(true) }
                Button(localized("Unmute")) { model.setBatchMuted(false) }
            }
            .disabled(model.batchApps.isEmpty)
        }
        .disabled(!model.managesApps)
    }

}

private struct GeneralSettings: View {
    @ObservedObject var model: MixerModel
    @StateObject private var launchAtLogin = LaunchAtLogin()
    @State private var loginItemError: String?

    var body: some View {
        Form {
            Section(localized("Startup")) {
                Toggle(
                    localized("Launch at login"),
                    isOn: Binding(
                        get: { launchAtLogin.isRegistered },
                        set: { enabled in
                            loginItemError = nil
                            do { try launchAtLogin.setEnabled(enabled) } catch {
                                loginItemError = localized(
                                    "Could not change launch at login. %@", error.localizedDescription)
                            }
                        })
                )
                .disabled(model.isPreview)
                if launchAtLogin.status == .requiresApproval {
                    Text(localized("Approval is required in System Settings before AudioMixer can launch at login."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(localized("Open Login Items Settings…")) { SMAppService.openSystemSettingsLoginItems() }
                        .disabled(model.isPreview)
                }
                if let loginItemError {
                    Text(loginItemError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section(localized("Appearance")) {
                Picker(localized("Display mode"), selection: $model.compactDisplay) {
                    Text(localized("Rich")).tag(false)
                    Text(localized("Compact")).tag(true)
                }
                .pickerStyle(.segmented)
            }
        }
        .formStyle(.grouped)
        .onAppear { launchAtLogin.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchAtLogin.refresh()
        }
    }

}

private struct AudioSettings: View {
    @ObservedObject var model: MixerModel

    var body: some View {
        Form {
            Section {
                AdjustmentToggle(model: model)
            } header: {
                Text(localized("Playback"))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(localized("Turn off to play original audio. Your volume and mute settings are kept."))
                    Text(localized("Audio plays through your Mac’s selected output device."))
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                LabeledContent(localized("Boost limit")) {
                    HStack(spacing: 6) {
                        TextField(
                            "",
                            value: Binding(
                                get: { model.levels.maximumBoostPercent },
                                set: { model.setBoostLimit($0) }),
                            format: .number
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                        .accessibilityLabel(localized("Boost limit percentage"))
                        Text("%")
                        Stepper(
                            localized("Boost limit"),
                            value: Binding(
                                get: { model.levels.maximumBoostPercent },
                                set: { model.setBoostLimit($0) }),
                            in: 100...1000, step: 25
                        )
                        .labelsHidden()
                    }
                    .fixedSize()
                }
            } header: {
                Text(localized("Boost"))
            } footer: {
                Text(localized("Set a limit from 100% to 1000%. Lowering it also reduces volumes above the new limit."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section(localized("Permissions")) {
                Button(localized("Audio capture permission…")) { model.openPermissionSettings() }
                    .disabled(model.isPreview)
            }
            Section(localized("Status")) {
                Text(model.status)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

}

@MainActor
final class MixerSettingsController: NSTabViewController {
    init(model: MixerModel) {
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        transitionOptions = []
        let general = NSTabViewItem(viewController: NSHostingController(rootView: GeneralSettings(model: model)))
        general.label = localized("General")
        general.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: general.label)
        addTabViewItem(general)
        let audio = NSTabViewItem(viewController: NSHostingController(rootView: AudioSettings(model: model)))
        audio.label = localized("Audio")
        audio.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: audio.label)
        addTabViewItem(audio)
        let batch = NSTabViewItem(
            viewController: NSHostingController(
                rootView:
                    ScrollView {
                        BatchSettings(model: model)
                            .padding(20)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }))
        batch.label = localized("Batch adjustments")
        batch.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: batch.label)
        addTabViewItem(batch)
        preferredContentSize = NSSize(width: 500, height: 460)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.toolbarStyle = .preference
        view.window?.toolbar?.displayMode = .iconAndLabel
    }
}

struct MixerSettings: NSViewControllerRepresentable {
    let model: MixerModel

    func makeNSViewController(context: Context) -> MixerSettingsController {
        MixerSettingsController(model: model)
    }

    func updateNSViewController(_ controller: MixerSettingsController, context: Context) {}
}

#if DEBUG
    private struct BoostConfirmationPreview: NSViewRepresentable {
        final class Coordinator {
            var alert: NSAlert?
            var size = NSSize.zero
        }

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeNSView(context: Context) -> NSView {
            let alert = makeBoostConfirmationAlert(name: "Music", volume: 1.5)
            alert.layout()
            let content = alert.window.contentView!
            context.coordinator.alert = alert
            context.coordinator.size = content.frame.size
            // Canvas shows the native alert's appearance; modal interaction needs Preview as App.
            for button in alert.buttons {
                button.target = nil
                button.action = nil
            }
            alert.window.contentView = nil
            return content
        }

        func updateNSView(_ nsView: NSView, context: Context) {}

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
            context.coordinator.size
        }
    }

    @MainActor func checkMixerLayout() {
        let active = NSHostingView(rootView: MixerPanel(model: .preview()))
        let paused = NSHostingView(rootView: MixerPanel(model: .preview(paused: true)))
        let awaitingBoost = NSHostingView(rootView: MixerPanel(model: .preview(pendingBoost: true)))
        let activeSize = active.fittingSize
        let pausedSize = paused.fittingSize
        precondition(activeSize.width > 0 && activeSize.height > 0)
        precondition(activeSize == pausedSize, "Pausing must not resize the mixer panel")
        precondition(activeSize == awaitingBoost.fittingSize, "Boost confirmation must not resize the mixer panel")
        let alertPreview = NSHostingView(rootView: BoostConfirmationPreview())
        let alertSize = alertPreview.fittingSize
        precondition(alertSize.width > 0 && alertSize.height > 0, "Native alert must render without presenting a sheet")
        print("PASS: Stable mixer panel size and native alert appearance preview")
    }

    #Preview("Rich", traits: .sizeThatFitsLayout) {
        MixerPanel(model: .preview())
    }

    #Preview("Compact", traits: .sizeThatFitsLayout) {
        MixerPanel(model: .preview(compact: true))
    }

    #Preview("Boost Confirmation", traits: .sizeThatFitsLayout) {
        BoostConfirmationPreview()
    }

    #Preview("Settings", traits: .sizeThatFitsLayout) {
        MixerSettings(model: .preview())
    }

    #Preview("Paused", traits: .sizeThatFitsLayout) {
        MixerPanel(model: .preview(paused: true))
    }
#endif
