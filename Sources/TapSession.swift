import AVFoundation
import AudioToolbox
import CoreAudio
import Synchronization

// One shared HAL callback handles capture and playback; Core Audio handles tap clock drift.
final class TapSession {
    private var tap: AudioObjectID = 0
    private var tapUID = ""
    private var aggregate: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var playbackActive = false
    private var idleSince: TimeInterval?
    private var idleCheck: DispatchWorkItem?
    private var listeners: [PropertyListener] = []
    private let gain = Atomic<UInt32>(Float(0.5).bitPattern)
    let sawPermissionAudio = Atomic<Bool>(false)
    let receivedAudio = Atomic<Bool>(false)
    private var inputChannelsToSkip = 0
    private var previousGain: Float = 0.5
    private(set) var output: AudioObjectID = 0
    private(set) var sampleRate: Double = 0
    private(set) var processes: [AudioObjectID] = []
    var onRouteChange: (() -> Void)?

    // Output IO stays on briefly after the app goes quiet so short sounds keep their ending and a sound that
    // follows soon after does not wait for IO to restart. Running IO keeps the Mac awake, so it is not permanent.
    var idleDelay: TimeInterval = 1
    // The tap is alive and mutes the processes on `output`, even if playback setup failed.
    var isMuting: Bool { tap != 0 }
    var hasOutput: Bool { aggregate != 0 && io != nil }

    func setGain(_ value: Float) { gain.store(value.bitPattern, ordering: .relaxed) }

    // A tap-only device asks macOS for audio capture permission without changing playback.
    func requestPermission() throws {
        stop()
        do {
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            description.name = "AudioMixer Permission Request"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            try check(AudioHardwareCreateProcessTap(description, &tap), localized("Create permission tap"))
            let config: [String: Any] = [
                kAudioAggregateDeviceNameKey: "AudioMixer PoC Permission",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: description.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey: true,
                    ]
                ],
            ]
            try check(
                AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate),
                localized("Create permission device"))
            try validate(try value(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()))
            try check(
                AudioDeviceCreateIOProcID(
                    aggregate,
                    { _, _, input, _, _, _, context in
                        guard let context else { return noErr }
                        let session = Unmanaged<TapSession>.fromOpaque(context).takeUnretainedValue()
                        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                        for buffer in buffers {
                            guard let data = buffer.mData else { continue }
                            let samples = data.assumingMemoryBound(to: Float.self)
                            for index in 0..<(Int(buffer.mDataByteSize) / 4)
                            where samples[index].isFinite && samples[index] != 0 {
                                session.sawPermissionAudio.store(true, ordering: .relaxed)
                                return noErr
                            }
                        }
                        return noErr
                    }, Unmanaged.passUnretained(self).toOpaque(), &io), localized("Create permission callback"))
            try check(AudioDeviceStart(aggregate, io), localized("Request system audio capture"))
        } catch {
            stop()
            throw error
        }
    }

    // Taps only the audio the processes send to `output`, so the tap already has that device's format and
    // the device's sample rate is never changed. The new tap is created before the caller releases an old one.
    func start(processes: [AudioObjectID], output: AudioObjectID) throws {
        stop()
        guard !processes.isEmpty else { throw AudioFailure(message: localized("Select an app that is playing audio.")) }
        let uid: String
        do {
            uid = try string(output, kAudioDevicePropertyDeviceUID)
            // ponytail: stream 0 only; tap every output stream for devices that split channels across streams.
            let description = CATapDescription(processes: processes, deviceUID: uid, stream: 0)
            description.name = "AudioMixer PoC"
            description.isPrivate = true
            description.muteBehavior = .muted
            try check(AudioHardwareCreateProcessTap(description, &tap), localized("Create Process Tap"))
            tapUID = description.uuid.uuidString
        } catch {
            stop()
            throw error
        }
        self.processes = processes
        self.output = output
        // HAL notifications resume playback and report route changes without waiting for the next poll.
        // IsRunningOutput itself posts no notification (seen on macOS 27.2), but IsRunning and Devices do.
        listeners = processes.flatMap { process in
            [
                PropertyListener(process, kAudioProcessPropertyIsRunning) { [weak self] in
                    try? self?.updatePlaybackActivity()
                },
                PropertyListener(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput) {
                    [weak self] in
                    // Devices also changes on every start and stop; only a move to another output needs a rebuild.
                    guard let self,
                        let devices = try? objects(
                            process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput),
                        devices.contains(where: { $0 != self.output })
                    else { return }
                    self.onRouteChange?()
                },
            ]
            .compactMap { $0 }
        }
        // If playback setup fails, the muted tap stays so a retry cannot let audio escape its volume or mute.
        try startOutput(uid: uid)
    }

    func pausePlayback() {
        idleCheck?.cancel()
        idleCheck = nil
        idleSince = nil
        if aggregate != 0, let io {
            AudioDeviceStop(aggregate, io)
            AudioDeviceDestroyIOProcID(aggregate, io)
        }
        io = nil
        playbackActive = false
        if aggregate != 0 {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = 0
        }
    }

    private func startOutput(uid: String) throws {
        pausePlayback()
        do {
            let tapFormat = try value(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
            try validate(tapFormat)
            sampleRate = tapFormat.mSampleRate
            // Physical subdevice input streams precede the tap in the aggregate input list.
            inputChannelsToSkip = try objects(
                output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput
            )
            .reduce(0) { count, stream in
                count
                    + Int(
                        try value(stream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
                            .mChannelsPerFrame)
            }
            let config: [String: Any] = [
                kAudioAggregateDeviceNameKey: "AudioMixer PoC",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceMainSubDeviceKey: uid,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
                kAudioAggregateDeviceTapListKey: [
                    [kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]
                ],
            ]
            try check(
                AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate), localized("Create aggregate"))
            let outputStreams = try objects(
                aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            guard !outputStreams.isEmpty else {
                throw AudioFailure(message: localized("No output streams are available."))
            }
            for stream in outputStreams {
                let format = try value(
                    stream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
                try validate(format)
                // Both formats come from the same device, so a mismatch means it is still reconfiguring.
                guard abs(format.mSampleRate - tapFormat.mSampleRate) < 1 else {
                    throw AudioFailure(message: localized("The output device format is changing. Retrying."))
                }
            }
            previousGain = 0
            try check(
                AudioDeviceCreateIOProcID(
                    aggregate,
                    { _, _, input, _, output, _, context in
                        guard let context else { return noErr }
                        let session = Unmanaged<TapSession>.fromOpaque(context).takeUnretainedValue()
                        session.render(input: input, output: output)
                        return noErr
                    }, Unmanaged.passUnretained(self).toOpaque(), &io), localized("Create audio callback"))
            try disablePhysicalInputs()
            try updatePlaybackActivity()
        } catch {
            pausePlayback()
            throw error
        }
    }

    func updatePlaybackActivity() throws {
        guard aggregate != 0, let io else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let running = processes.contains {
            (try? value($0, kAudioProcessPropertyIsRunningOutput, UInt32(0))) == 1
        }
        if running {
            idleSince = nil
        } else if idleSince == nil {
            idleSince = now
        }
        let idleFor = idleSince.map { now - $0 } ?? 0
        let active = running || (playbackActive && idleFor < idleDelay)
        if playbackActive, !running, active {
            idleCheck?.cancel()
            let check = DispatchWorkItem { [weak self] in try? self?.updatePlaybackActivity() }
            idleCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + (idleDelay - idleFor) + 0.01, execute: check)
        }
        guard active != playbackActive else { return }
        if active {
            previousGain = 0
            let status = AudioDeviceStart(aggregate, io)
            if status != noErr {
                // Retrying the same IOProc may never recover, so drop the output side and keep the muted tap.
                // The owner then rebuilds the output with its retry backoff.
                pausePlayback()
                onRouteChange?()
            }
            try check(status, localized("Start audio"))
        } else {
            try check(AudioDeviceStop(aggregate, io), localized("Stop audio"))
        }
        // Keep the muted tap alive so playback cannot briefly escape the saved volume or mute.
        playbackActive = active
    }

    private func disablePhysicalInputs() throws {
        let physicalCount =
            try objects(aggregate, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            .count - 1
        guard physicalCount > 0 else { return }
        // Keep stream positions, but do not activate the physical microphone inputs.
        let count = physicalCount + 1
        let size =
            MemoryLayout<AudioHardwareIOProcStreamUsage>.size + (count - 1) * MemoryLayout<UInt32>.size
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { storage.deallocate() }
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let usage = storage.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        guard let io else { throw AudioFailure(message: localized("Audio callback is missing")) }
        usage.pointee.mIOProc = unsafeBitCast(io, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        storage.advanced(by: offset).assumingMemoryBound(to: UInt32.self)[physicalCount] = 1
        var property = address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        try check(
            AudioObjectSetPropertyData(aggregate, &property, 0, nil, UInt32(size), storage),
            localized("Disable physical input streams"))
    }

    private func validate(_ format: AudioStreamBasicDescription) throws {
        guard format.mFormatID == kAudioFormatLinearPCM,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
            format.mBitsPerChannel == 32
        else {
            throw AudioFailure(message: localized("Only Float32 PCM is supported. Choose another output device."))
        }
    }

    private func render(
        input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>
    ) {
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        let target = Float(bitPattern: gain.load(ordering: .relaxed))
        var heardAudio = false
        var channelOffset = 0
        for buffer in outputs {
            guard let data = buffer.mData else { continue }
            memset(data, 0, Int(buffer.mDataByteSize))
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0 else { continue }
            let frames = Int(buffer.mDataByteSize) / (4 * channels)
            let destination = data.assumingMemoryBound(to: Float.self)
            for channel in 0..<channels {
                // The tap has the output stream's channel layout, so channels map one to one.
                let sourceChannel = channelOffset + channel
                var remaining = inputChannelsToSkip + sourceChannel
                for source in inputs {
                    let sourceChannels = Int(source.mNumberChannels)
                    if remaining >= sourceChannels {
                        remaining -= sourceChannels
                        continue
                    }
                    if let sourceData = source.mData, sourceChannels > 0 {
                        let samples = sourceData.assumingMemoryBound(to: Float.self)
                        let available = min(frames, Int(source.mDataByteSize) / (4 * sourceChannels))
                        for frame in 0..<available {
                            let ramp =
                                previousGain + (target - previousGain) * Float(frame + 1) / Float(max(1, available))
                            let sample = samples[frame * sourceChannels + remaining]
                            heardAudio = heardAudio || sample != 0
                            // Clamping NaN would yield -1, a full-scale pop, so non-finite samples become silence.
                            let scaled = sample * ramp
                            destination[frame * channels + channel] = scaled.isFinite ? min(1, max(-1, scaled)) : 0
                        }

                    }
                    break
                }
            }
            channelOffset += channels
        }
        previousGain = target
        if heardAudio { receivedAudio.store(true, ordering: .relaxed) }
    }

    func stop() {
        listeners.removeAll()
        pausePlayback()
        if tap != 0 {
            AudioHardwareDestroyProcessTap(tap)
            tap = 0
        }
        processes.removeAll()
        output = 0
    }

    deinit { stop() }

    // Live regression check uses a separate, near-silent source so its output cannot include this IOProc.
    // The tap mutes the source and the session plays it back at gain 0, so the check stays inaudible.
    static func checkPlaybackActivity(source: String) throws {
        let child = Process()
        let commands = Pipe()
        let ready = Pipe()
        child.executableURL = URL(fileURLWithPath: source)
        child.standardInput = commands
        child.standardOutput = ready
        try child.run()
        defer {
            commands.fileHandleForWriting.closeFile()
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        precondition(String(data: ready.fileHandleForReading.availableData, encoding: .utf8)?.contains("READY") == true)
        let process = try objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
            .first { (try? value($0, kAudioProcessPropertyPID, pid_t(0))) == child.processIdentifier }!
        let output = try value(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
        func rate(_ device: AudioObjectID) throws -> Double {
            try value(device, kAudioDevicePropertyNominalSampleRate, Float64(0))
        }
        let rates = Dictionary(uniqueKeysWithValues: try audioOutputs().map { ($0.id, try rate($0.id)) })
        var reconfigurations = 0
        let rateWatch = PropertyListener(output, kAudioDevicePropertyNominalSampleRate) { reconfigurations += 1 }
        let session = TapSession()
        session.setGain(0)
        defer { session.stop() }
        try session.start(processes: [process], output: output)
        precondition(abs(session.sampleRate - rates[output]!) < 1, "The tap must use the output's own sample rate")
        precondition(!session.playbackActive, "Idle source must not start output IO")
        // No polling timer: HAL notifications start playback and the idle check stops it.
        var latencies: [Int] = []
        for active in [true, false, true, false] {
            session.receivedAudio.store(false, ordering: .relaxed)
            let sent = Date()
            commands.fileHandleForWriting.write(Data((active ? "start\n" : "stop\n").utf8))
            let deadline = sent.addingTimeInterval(3)
            while session.playbackActive != active && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            if session.playbackActive != active {
                let running = try? value(process, kAudioProcessPropertyIsRunningOutput, UInt32(0))
                throw AudioFailure(
                    message:
                        "Playback check: expected \(active), IO active \(session.playbackActive), source running \(String(describing: running)), child alive \(child.isRunning)"
                )
            }
            guard active else { continue }
            latencies.append(Int(Date().timeIntervalSince(sent) * 1000))
            while !session.receivedAudio.load(ordering: .relaxed) && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            guard session.receivedAudio.load(ordering: .relaxed) else {
                throw AudioFailure(message: "Playback check: the device tap delivered no audio")
            }
        }
        func wait(_ what: String, until condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(3)
            while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            guard condition() else {
                throw AudioFailure(message: "Playback check: no \(what) within 3 s, child alive \(child.isRunning)")
            }
        }
        func step(_ name: String, _ body: () throws -> Void) throws {
            do { try body() } catch {
                throw AudioFailure(message: "Playback check, \(name): \(error.localizedDescription)")
            }
        }
        // Route change: the source moves to another output while playing, as when an app picks its own device.
        // The session reports it, and a tap on the new output receives the audio the old one no longer gets.
        func transport(_ device: AudioObjectID) -> UInt32 {
            (try? value(device, kAudioDevicePropertyTransportType, UInt32(0))) ?? 0
        }
        let others = rates.keys.sorted().filter { $0 != output && transport($0) != kAudioDeviceTransportTypeAggregate }
        let physical = others.filter { transport($0) != kAudioDeviceTransportTypeVirtual }
        // Physical outputs with another sample rate come first and virtual ones last.
        let candidates =
            physical.filter { abs(rates[$0]! - rates[output]!) >= 1 }
            + physical.filter { abs(rates[$0]! - rates[output]!) < 1 } + others.filter { !physical.contains($0) }
        var moves = "skipped: no other output could play"
        var routeChanges = 0
        session.onRouteChange = { routeChanges += 1 }
        commands.fileHandleForWriting.write(Data("start\n".utf8))
        try wait("playback start") { session.playbackActive }
        for other in candidates {
            routeChanges = 0
            commands.fileHandleForWriting.write(Data("device \(other)\n".utf8))
            // An output that cannot play, such as a sleeping display, sends the source back; try the next one.
            guard String(data: ready.fileHandleForReading.availableData, encoding: .utf8)?.contains("MOVED") == true
            else { continue }
            try wait("route-change notification") { routeChanges > 0 }
            let moved = TapSession()
            moved.setGain(0)
            defer { moved.stop() }
            try step("tap on device \(other)") { try moved.start(processes: [process], output: other) }
            precondition(abs(moved.sampleRate - rates[other]!) < 1, "The tap must use each output's own sample rate")
            try wait("audio on the new output") { moved.receivedAudio.load(ordering: .relaxed) }
            session.receivedAudio.store(false, ordering: .relaxed)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            precondition(
                !session.receivedAudio.load(ordering: .relaxed), "The previous output must stop receiving audio")
            moves = "\(Int(rates[output]!)) Hz → \(Int(rates[other]!)) Hz"
            break
        }
        commands.fileHandleForWriting.write(Data("stop\n".utf8))
        // System sounds: a near-silent effect played by systemsoundserverd reaches a tap on the effects output.
        let effects = try value(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, AudioObjectID(0))
        let sound = FileManager.default.temporaryDirectory.appendingPathComponent("AudioMixer-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: sound) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let tone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24000)!
        tone.frameLength = 24000
        for channel in 0..<2 {
            for frame in 0..<24000 {
                tone.floatChannelData![channel][frame] = 0.0001 * sin(2 * .pi * Float(frame) / 480)
            }
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false  // Files are interleaved; this avoids a console warning.
        try AVAudioFile(forWriting: sound, settings: settings).write(from: tone)
        var soundID: SystemSoundID = 0
        try check(AudioServicesCreateSystemSoundID(sound as CFURL, &soundID), "Create system sound")
        defer { AudioServicesDisposeSystemSoundID(soundID) }
        AudioServicesPlaySystemSound(soundID)  // Also starts the daemon if macOS stopped it.
        var effectsProcesses: [AudioObjectID] = []
        try wait("systemsoundserverd process") {
            effectsProcesses = (try? audioApps())?.first { $0.appKey == systemSoundsAppKey }?.processes ?? []
            return !effectsProcesses.isEmpty
        }
        let effectsSession = TapSession()
        effectsSession.setGain(0)
        defer { effectsSession.stop() }
        try step("system sound tap on device \(effects)") {
            try effectsSession.start(processes: effectsProcesses, output: effects)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        effectsSession.receivedAudio.store(false, ordering: .relaxed)
        AudioServicesPlaySystemSound(soundID)
        try wait("system sound audio") { effectsSession.receivedAudio.load(ordering: .relaxed) }
        for (device, before) in rates {
            let after = try rate(device)
            precondition(abs(after - before) < 1, "Output sample rates must not change")
        }
        // A rate notification here would make the app rebuild its own sessions in a loop.
        precondition(rateWatch != nil && reconfigurations == 0, "Starting playback must not reconfigure the output")
        print(
            "PASS: device tap at the output's own rate, no sample-rate changes, tap audio, HAL-driven start (\(latencies) ms), idle stop, two cycles, route change (\(moves)), system sound tap"
        )
    }

    static func selfCheck() {
        precondition(
            outerApplicationURL(
                URL(
                    fileURLWithPath:
                        "/Applications/Helium.app/Contents/Frameworks/Helium Helper.app/Contents/MacOS/Helper"))?
                .path == "/Applications/Helium.app")
        precondition(
            outerApplicationURL(URL(fileURLWithPath: "/Applications/Vesktop.app/Contents/MacOS/vesktop"))?
                .path == "/Applications/Vesktop.app")
        precondition(outerApplicationURL(URL(fileURLWithPath: "/usr/bin/afplay")) == nil)
        let session = TapSession()
        session.gain.store(Float(0.5).bitPattern, ordering: .relaxed)
        var source: [Float] = [1, -1, 0.5, -0.5]
        var destination = [Float](repeating: 99, count: 4)
        func render(channels: UInt32 = 2) {
            source.withUnsafeMutableBytes { src in
                destination.withUnsafeMutableBytes { dst in
                    var input = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: channels, mDataByteSize: UInt32(src.count), mData: src.baseAddress))
                    var output = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: channels, mDataByteSize: UInt32(dst.count), mData: dst.baseAddress))
                    session.render(input: &input, output: &output)
                }
            }
        }
        render()
        precondition(destination == [0.5, -0.5, 0.25, -0.25], "Stereo mapping failed")
        precondition(session.receivedAudio.load(ordering: .relaxed), "Tap audio must be detected")
        session.setGain(0)
        render()
        precondition(destination == [0.25, -0.25, 0, 0], "Gain ramp failed")
        render()
        precondition(destination == [0, 0, 0, 0], "Mute must clear the output")
        session.setGain(2)
        render()
        precondition(destination == [1, -1, 1, -1], "Startup ramp / 200% boost failed")
        render()
        precondition(destination == [1, -1, 1, -1], "Boost clipping guard failed")
        session.setGain(1)
        source = [0.1, 0.2, 0.3, 0.4]
        render(channels: 4)
        precondition(destination == [0.1, 0.2, 0.3, 0.4], "Multichannel outputs must keep every tap channel")
        source = [.nan, .infinity, -.infinity, 0.5]
        render()
        precondition(destination == [0, 0, 0, 0.5], "Non-finite samples must be silent")
        print(
            "PASS: stereo and multichannel PCM, non-finite samples, gain ramp, mute, parent app resolution, startup ramp, boost"
        )
    }
}
