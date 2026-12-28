import UIKit
import AVKit
import AVFoundation
import CoreMedia

/// 无声音频保活。
///
/// 画中画窗口由系统渲染，切到原生相机后依然显示；但文字要继续滚动，
/// App 就不能在后台被挂起。Info.plist 里的 UIBackgroundModes: audio
/// 给了后台执行权，前提是真的有音频在活动，所以这里循环播一条
/// 音量为 0 的无声轨，并用 mixWithOthers 不打扰相机录音。
final class SilentKeepAlive {
    private var player: AVAudioPlayer?
    private var observing = false
    var onInterruptionEnded: (() -> Void)?

    private static func silentWAV(seconds: Double = 0.5,
                                  sampleRate: Int = 44_100) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        let dataBytes = frames * 2  // 单声道 16bit
        var data = Data()
        func appendString(_ s: String) { data.append(s.data(using: .ascii)!) }
        func appendU32(_ v: UInt32) {
            withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
        }
        appendString("RIFF"); appendU32(UInt32(36 + dataBytes)); appendString("WAVE")
        appendString("fmt "); appendU32(16); appendU16(1); appendU16(1)
        appendU32(UInt32(sampleRate)); appendU32(UInt32(sampleRate * 2))
        appendU16(2); appendU16(16)
        appendString("data"); appendU32(UInt32(dataBytes))
        data.append(Data(count: dataBytes))  // 全零 = 静音
        return data
    }

    func start() {
        observeInterruptions()
        activateSession()
        if let player {
            player.play()
            return
        }
        do {
            let newPlayer = try AVAudioPlayer(data: Self.silentWAV())
            newPlayer.numberOfLoops = -1
            newPlayer.volume = 0
            newPlayer.prepareToPlay()
            newPlayer.play()
            player = newPlayer
        } catch {
            NSLog("[KeepAlive] 无声音轨启动失败: \(error.localizedDescription)")
        }
    }

    func stop() {
        player?.stop()
        player = nil
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
        } catch {
            NSLog("[KeepAlive] 音频会话配置失败: \(error.localizedDescription)")
        }
    }

    private func observeInterruptions() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw),
                  type == .ended else { return }
            // 相机录完、来电结束等打断结束后，恢复保活并让浮窗补帧。
            self.activateSession()
            self.player?.play()
            self.onInterruptionEnded?()
        }
    }
}

/// 系统画中画浮窗：把提词文字渲染成视频帧推给 AVSampleBufferDisplayLayer，
/// 再用 AVPictureInPictureController 把它变成能浮在原生相机之上的小窗。
final class PiPManager: NSObject {
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private var attachedSize: CGSize = .zero
    private let keepAlive = SilentKeepAlive()

    /// 浮窗状态变化（true = 已开启）。
    var onStateChange: ((Bool) -> Void)?
    /// 用户在浮窗里点了系统播放/暂停按钮。
    var onSetPlaying: ((Bool) -> Void)?
    /// 用户在浮窗里点了快进/快退：+1 下一句，-1 上一句。
    var onSkip: ((Int) -> Void)?
    /// 音频打断恢复后需要强制补一帧。
    var onNeedsFrame: (() -> Void)?

    private var playbackPaused = false

    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        keepAlive.onInterruptionEnded = { [weak self] in
            guard let self, self.isActive else { return }
            self.displayLayer.flush()
            self.onNeedsFrame?()
        }
    }

    /// 画中画要求 displayLayer 挂在视图层级里（可以隐藏）。
    /// 幂等：SwiftUI 每次刷新都会调，不能重复重建控制器，
    /// 否则正在进行的浮窗会话会丢。
    func attach(to host: UIView, size: CGSize) {
        if displayLayer.superlayer === host.layer, controller != nil, attachedSize == size {
            return
        }
        displayLayer.removeFromSuperlayer()
        displayLayer.isHidden = true
        displayLayer.frame = CGRect(origin: .zero, size: size)
        host.layer.addSublayer(displayLayer)
        if controller == nil || attachedSize != size {
            attachedSize = size
            setupController()
        }
    }

    private func setupController() {
        guard isSupported else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let newController = AVPictureInPictureController(contentSource: source)
        newController.delegate = self
        // 显示快退/快进控件，在浮窗里借用成“上一句/下一句”。
        newController.requiresLinearPlayback = false
        controller = newController
    }

    func start() {
        guard let controller, !controller.isPictureInPictureActive else { return }
        playbackPaused = false
        keepAlive.start()
        onNeedsFrame?()  // 先垫一帧，否则浮窗可能先闪一下空白
        controller.startPictureInPicture()
    }

    func stop() {
        controller?.stopPictureInPicture()
        keepAlive.stop()
    }

    func setPlaybackPaused(_ paused: Bool) {
        playbackPaused = paused
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }
}

extension PiPManager: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        onStateChange?(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        keepAlive.stop()
        onStateChange?(false)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // 用户点浮窗上的“回到 App”按钮：同意恢复界面，系统会把 App 带到前台并关掉浮窗。
        completionHandler(true)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        NSLog("[PiP] 启动失败: \(error.localizedDescription)")
        keepAlive.stop()
        onStateChange?(false)
    }
}

extension PiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        playbackPaused = !playing
        DispatchQueue.main.async { [weak self] in
            self?.onSetPlaying?(playing)
        }
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // 报一个无限长的“直播流”，浮窗就不会显示进度条、也不会自动停。
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        playbackPaused
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime
    ) async {
        let seconds = CMTimeGetSeconds(skipInterval)
        await MainActor.run { [weak self] in
            self?.onSkip?(seconds >= 0 ? 1 : -1)
        }
    }
}
