import AVFoundation
import Foundation

/// 静音音频保活。
///
/// 只靠 location 后台模式时，车停久了系统仍可能降低进程调度优先级；
/// 同时激活一个 .playback 音频会话可以让进程保持「活跃」，UDP 收发
/// 和定时器不容易被挂起。播放的是完全无声的 WAV，不打扰用户。
///
/// 注意：这条手段会占用 audio 后台模式，上架 App Store 需要说明用途；
/// 自签 / TestFlight 内测没有这个顾虑。
final class KeepAliveAudio {

    var onLog: ((String) -> Void)?

    private var player: AVAudioPlayer?

    var isRunning: Bool { player?.isPlaying == true }

    func start() {
        guard player == nil else { return }

        let session = AVAudioSession.sharedInstance()
        do {
            // mixWithOthers 保证不打断用户正在播放的音乐或导航语音
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
        } catch {
            onLog?("音频会话激活失败：\(error.localizedDescription)")
            return
        }

        do {
            let player = try AVAudioPlayer(data: Self.silentWave(seconds: 1.0))
            player.numberOfLoops = -1
            // 完全静音；个别系统版本会把 0 音量当成「没有音频」而不保活，留一点底噪更稳
            player.volume = 0.01
            player.play()
            self.player = player
            onLog?("静音音频保活已开启")
        } catch {
            onLog?("静音音频初始化失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// 生成 16bit / 8kHz 单声道静音 WAV
    private static func silentWave(seconds: Double, sampleRate: UInt32 = 8000) -> Data {
        let sampleCount = UInt32(Double(sampleRate) * seconds)
        let dataSize = sampleCount * 2

        var data = Data()
        func append(_ text: String) {
            data.append(contentsOf: Array(text.utf8))
        }
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }

        append("RIFF")
        append32(36 + dataSize)
        append("WAVE")
        append("fmt ")
        append32(16)
        append16(1)                 // PCM
        append16(1)                 // 单声道
        append32(sampleRate)
        append32(sampleRate * 2)    // 字节率
        append16(2)                 // 块对齐
        append16(16)                // 位深
        append("data")
        append32(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
