import UIKit
import AVFoundation
import MediaPlayer

/// 用音量键手动滚动：音量＋下滚，音量－上滚。
///
/// 画中画窗口里的拖动手势被系统拿去移动窗口了，没法在浮窗里滑稿，
/// 所以手动滚动走硬件按键：监听系统音量变化，每按一次就滚一步，
/// 然后把音量拉回中间档，这样连按多少次都有效，也不会越按越大声。
/// 悬浮窗开启期间系统音量会被固定在中间档，关窗时恢复原音量。
final class VolumeKeyObserver {
    var onStep: ((Int) -> Void)?

    private var observation: NSKeyValueObservation?
    private var volumeView: MPVolumeView?
    private weak var volumeSlider: UISlider?
    private let baseline: Float = 0.5
    private var originalVolume: Float?
    private var isResetting = false
    private(set) var isActive = false

    /// MPVolumeView 必须挂在视图层级里，它的滑杆才能改系统音量；
    /// 挂上之后系统也不再弹音量 HUD，拍摄时不挡画面。
    func attach(to host: UIView) {
        if volumeView?.superview === host { return }
        volumeView?.removeFromSuperview()
        let view = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        host.addSubview(view)
        volumeView = view
        DispatchQueue.main.async { [weak self] in self?.findSlider() }
    }

    func start() {
        guard !isActive else { return }
        isActive = true
        findSlider()
        originalVolume = AVAudioSession.sharedInstance().outputVolume
        resetToBaseline()
        observation = AVAudioSession.sharedInstance().observe(
            \.outputVolume, options: [.new]
        ) { [weak self] session, _ in
            guard let self, self.isActive else { return }
            let volume = session.outputVolume
            if self.isResetting {
                if abs(volume - self.baseline) < 0.01 {
                    self.isResetting = false
                }
                return
            }
            if volume > self.baseline + 0.001 {
                self.onStep?(1)
            } else if volume < self.baseline - 0.001 {
                self.onStep?(-1)
            } else {
                return
            }
            self.resetToBaseline()
        }
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        observation?.invalidate()
        observation = nil
        // 恢复开启悬浮窗之前的音量。
        if let originalVolume, let volumeSlider {
            volumeSlider.value = originalVolume
            volumeSlider.sendActions(for: .valueChanged)
        }
        originalVolume = nil
    }

    private func findSlider() {
        if volumeSlider == nil {
            volumeSlider = volumeView?.subviews.compactMap { $0 as? UISlider }.first
        }
    }

    private func resetToBaseline() {
        findSlider()
        guard let volumeSlider else { return }
        isResetting = true
        volumeSlider.value = baseline
        volumeSlider.sendActions(for: .valueChanged)
        // 兜底：万一没收到回到中间档的通知，别把后续按键全吞掉。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.isResetting = false
        }
    }
}

/// AirPods / 蓝牙遥控器 / 蓝牙快门的手动控制：
/// 下一首 = 下滚，上一首 = 上滚，播放/暂停 = 开始/停止自动滚动。
/// 只在悬浮窗开启期间接管，关窗后耳机恢复正常听歌控制。
final class RemoteControlManager {
    var onStep: ((Int) -> Void)?
    var onTogglePlay: (() -> Void)?
    var onSetPlaying: ((Bool) -> Void)?

    private var targets: [(MPRemoteCommand, Any)] = []

    func start(isPlaying: Bool) {
        stop()
        let center = MPRemoteCommandCenter.shared()
        register(center.nextTrackCommand) { [weak self] in self?.onStep?(1) }
        register(center.previousTrackCommand) { [weak self] in self?.onStep?(-1) }
        register(center.togglePlayPauseCommand) { [weak self] in self?.onTogglePlay?() }
        register(center.playCommand) { [weak self] in self?.onSetPlaying?(true) }
        register(center.pauseCommand) { [weak self] in self?.onSetPlaying?(false) }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        register(center.skipForwardCommand) { [weak self] in self?.onStep?(1) }
        register(center.skipBackwardCommand) { [weak self] in self?.onStep?(-1) }
        updateNowPlaying(isPlaying: isPlaying)
    }

    func updateNowPlaying(isPlaying: Bool) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "悬浮提词器",
            MPMediaItemPropertyPlaybackDuration: 3600,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
    }

    func stop() {
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func register(_ command: MPRemoteCommand, handler: @escaping () -> Void) {
        command.isEnabled = true
        let target = command.addTarget { _ in
            handler()
            return .success
        }
        targets.append((command, target))
    }
}
