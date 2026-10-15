import AVFoundation
import Foundation

// Silent audio, controlled by the parent test through stdin; never touches saved settings.
let engine = AVAudioEngine()
let player = AVAudioPlayerNode()
let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
silence.frameLength = 512
for channel in 0..<2 {
    silence.floatChannelData![channel].initialize(repeating: 0, count: 512)
}
engine.attach(player)
engine.connect(player, to: engine.mainMixerNode, format: format)
try engine.start()
engine.stop()
print("READY")
fflush(stdout)
while let command = readLine() {
    if command == "start" {
        player.scheduleBuffer(silence, at: nil, options: .loops, completionHandler: nil)
        try engine.start()
        player.play()
    } else if command == "stop" {
        player.stop()
        engine.stop()
    }
}
engine.stop()
