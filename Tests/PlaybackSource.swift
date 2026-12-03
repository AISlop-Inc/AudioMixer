import AVFoundation
import AudioToolbox
import Foundation

// Near-silent audio (-80 dBFS), controlled by the parent test through stdin; never touches saved settings.
// The parent's tap mutes it and plays it back at gain 0; the non-zero samples prove that the tap delivers audio.
let engine = AVAudioEngine()
let player = AVAudioPlayerNode()
let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
let tone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
tone.frameLength = 480
for channel in 0..<2 {
    for frame in 0..<480 {
        tone.floatChannelData![channel][frame] = 0.0001 * sin(2 * .pi * Float(frame) / 480)
    }
}
engine.attach(player)
engine.connect(player, to: engine.mainMixerNode, format: format)
try engine.start()
engine.stop()
print("READY")
fflush(stdout)
while let command = readLine() {
    if command == "start" {
        player.scheduleBuffer(tone, at: nil, options: .loops, completionHandler: nil)
        do { try engine.start() } catch {
            fputs("playback-source: could not start: \(error)\n", stderr)
            exit(1)
        }
        player.play()
    } else if command == "stop" {
        player.stop()
        engine.stop()
    } else if command.hasPrefix("device "), var device = AudioDeviceID(command.dropFirst(7)) {
        // Like an app with its own output setting: move playback without changing the system default output.
        let unit = engine.outputNode.audioUnit!
        var previous = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &previous, &size)
        let playing = engine.isRunning
        player.stop()
        engine.stop()
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, size)
        guard playing else {
            print("IDLE")  // The parent waits for one reply line per device command.
            fflush(stdout)
            continue
        }
        do {
            try engine.start()
            print("MOVED")
        } catch {
            // A display that is asleep cannot play; go back so the parent can try another output.
            fputs("playback-source: could not play on device \(device): \(error)\n", stderr)
            engine.stop()
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &previous, size)
            try? engine.start()
            print("FAILED")
        }
        fflush(stdout)
        player.scheduleBuffer(tone, at: nil, options: .loops, completionHandler: nil)
        player.play()
    }
}
engine.stop()
