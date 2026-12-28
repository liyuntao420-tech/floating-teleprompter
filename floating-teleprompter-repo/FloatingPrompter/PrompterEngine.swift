import SwiftUI
import UIKit

enum WindowShape: String, CaseIterable, Identifiable {
    case wide
    case square
    case tall

    var id: String { rawValue }

    var label: String {
        switch self {
        case .wide: return "窄条"
        case .square: return "方形"
        case .tall: return "竖版"
        }
    }

    /// 画中画帧尺寸。窗口比例由它决定，实际大小用户可在屏幕上捏合缩放。
    var frameSize: CGSize {
        switch self {
        case .wide: return CGSize(width: 720, height: 405)
        case .square: return CGSize(width: 640, height: 640)
        case .tall: return CGSize(width: 540, height: 720)
        }
    }
}

enum ScrollMode: String, CaseIterable, Identifiable {
    case auto
    case manual

    var id: String { rawValue }
    var label: String { self == .auto ? "自动" : "手动" }
}

/// 提词器状态机：稿子、滚动位置、速度，以及和画中画浮窗的联动。
/// 手动控制，不做语音跟随。
@MainActor
final class PrompterEngine: ObservableObject {

    // MARK: - 用户设置（自动保存到本机）

    @Published var script: String {
        didSet { defaults.set(script, forKey: "script"); invalidateLayout() }
    }
    @Published var fontSize: Double {
        didSet { defaults.set(fontSize, forKey: "fontSize"); invalidateLayout() }
    }
    /// 滚动速度，单位：帧坐标点/秒。
    @Published var speed: Double {
        didSet { defaults.set(speed, forKey: "speed") }
    }
    /// 底色深浅 0...1，1 为纯黑。画中画窗口不透明，只能调深浅。
    @Published var darkness: Double {
        didSet { defaults.set(darkness, forKey: "darkness") }
    }
    @Published var shape: WindowShape {
        didSet {
            defaults.set(shape.rawValue, forKey: "shape")
            invalidateLayout()
            if isPiPActive { stopPiP() }
        }
    }
    /// 开启浮窗后等几秒再开始滚动，留时间切到相机、按录制。
    @Published var countdownSeconds: Int {
        didSet { defaults.set(countdownSeconds, forKey: "countdownSeconds") }
    }
    /// 自动：按速度自己滚。手动：不自己滚，靠音量键 / 浮窗快进快退 /
    /// AirPods 或蓝牙遥控一步步滚。
    @Published var scrollMode: ScrollMode {
        didSet {
            defaults.set(scrollMode.rawValue, forKey: "scrollMode")
            if scrollMode == .manual { setPlaying(false, fromPiP: false) }
        }
    }
    /// 手动滚动每按一次走几行。
    @Published var stepLines: Double {
        didSet { defaults.set(stepLines, forKey: "stepLines") }
    }
    /// 是否用音量键手动滚动（音量＋下滚，音量－上滚）。
    @Published var volumeKeysEnabled: Bool {
        didSet {
            defaults.set(volumeKeysEnabled, forKey: "volumeKeysEnabled")
            if !volumeKeysEnabled { volumeKeys.stop() }
            else if isPiPActive { volumeKeys.start() }
        }
    }

    // MARK: - 运行状态

    /// 阅读线对准的全文位置。
    @Published var offset: CGFloat = 0
    @Published var isPlaying = false
    @Published var isPiPActive = false
    @Published var countdownRemaining: Int?

    let pip = PiPManager()
    let volumeKeys = VolumeKeyObserver()
    let remote = RemoteControlManager()
    private let defaults = UserDefaults.standard

    private var layoutCache: TextLayout?
    private var timer: DispatchSourceTimer?
    private var lastTick: Date?
    private var countdownEndsAt: Date?
    private var tickCount = 0

    init() {
        let defaults = UserDefaults.standard
        script = defaults.string(forKey: "script") ?? Self.sampleScript
        fontSize = defaults.object(forKey: "fontSize") as? Double ?? 46
        speed = defaults.object(forKey: "speed") as? Double ?? 26
        darkness = defaults.object(forKey: "darkness") as? Double ?? 1.0
        shape = WindowShape(rawValue: defaults.string(forKey: "shape") ?? "") ?? .wide
        countdownSeconds = defaults.object(forKey: "countdownSeconds") as? Int ?? 5
        scrollMode = ScrollMode(rawValue: defaults.string(forKey: "scrollMode") ?? "") ?? .manual
        stepLines = defaults.object(forKey: "stepLines") as? Double ?? 2
        volumeKeysEnabled = defaults.object(forKey: "volumeKeysEnabled") as? Bool ?? true

        pip.onStateChange = { [weak self] active in
            guard let self else { return }
            self.isPiPActive = active
            if !active {
                self.isPlaying = false
                self.countdownRemaining = nil
                self.countdownEndsAt = nil
                self.volumeKeys.stop()
                self.remote.stop()
                self.updateTimer()
            }
        }
        pip.onSetPlaying = { [weak self] playing in
            self?.setPlaying(playing, fromPiP: true)
        }
        pip.onSkip = { [weak self] direction in
            guard let self else { return }
            if self.scrollMode == .manual {
                // 手动模式下浮窗的快进/快退 = 下滚/上滚半屏。
                let halfScreenLines = self.shape.frameSize.height / self.lineHeight / 2
                self.scrollStep(direction: direction,
                                lines: max(self.stepLines, halfScreenLines))
            } else {
                self.jumpSentence(direction: direction)
            }
        }
        volumeKeys.onStep = { [weak self] direction in
            Task { @MainActor in self?.scrollStep(direction: direction) }
        }
        remote.onStep = { [weak self] direction in
            Task { @MainActor in self?.scrollStep(direction: direction) }
        }
        remote.onTogglePlay = { [weak self] in
            Task { @MainActor in self?.togglePlay() }
        }
        remote.onSetPlaying = { [weak self] playing in
            Task { @MainActor in self?.setPlaying(playing, fromPiP: true) }
        }
        pip.onNeedsFrame = { [weak self] in
            self?.renderPiPFrame()
        }
    }

    static let sampleScript = """
    大家好，今天讲一个开密室最容易踩的坑。
    机关越炫，为什么反而越容易赔钱？
    第一，故障率。机关每多一个环节，就多一个坏的可能。
    第二，复位时间。玩家走后，员工要花多久把房间恢复原样？
    第三，情绪峰值。最吓人的那一下，应该留给剧情，而不是设备。
    把这三张表算清楚，再决定机关做多炫。
    """

    // MARK: - 排版

    var layout: TextLayout {
        if let layoutCache { return layoutCache }
        let textWidth = shape.frameSize.width - 80  // 左右各留 40
        let newLayout = TextLayout(script: script,
                                   fontSize: CGFloat(fontSize),
                                   textWidth: textWidth)
        layoutCache = newLayout
        return newLayout
    }

    private func invalidateLayout() {
        layoutCache = nil
        offset = min(offset, maxOffset)
    }

    var maxOffset: CGFloat {
        max(0, layout.totalHeight)
    }

    // MARK: - 播放控制（手动）

    func togglePlay() {
        setPlaying(!isPlaying, fromPiP: false)
    }

    func setPlaying(_ playing: Bool, fromPiP: Bool) {
        if playing && offset >= maxOffset - 1 {
            offset = 0  // 读完了再按开始，从头来
        }
        isPlaying = playing
        if !playing {
            countdownEndsAt = nil
            countdownRemaining = nil
        }
        pip.setPlaybackPaused(!playing)
        if isPiPActive { remote.updateNowPlaying(isPlaying: playing) }
        updateTimer()
        renderPiPFrame()
    }

    func reset() {
        offset = 0
        renderPiPFrame()
    }

    var lineHeight: CGFloat {
        CGFloat(fontSize) * 1.38
    }

    /// 手动滚动一步：音量键、AirPods/蓝牙遥控、界面按钮都走这里。
    func scrollStep(direction: Int, lines: Double? = nil) {
        let distance = lineHeight * CGFloat(lines ?? stepLines)
        offset = min(max(0, offset + CGFloat(direction) * distance), maxOffset)
        renderPiPFrame()
    }

    /// 把画中画和音量键监听需要的宿主视图挂好。
    func attachHosts(to host: UIView) {
        pip.attach(to: host, size: shape.frameSize)
        volumeKeys.attach(to: host)
    }

    /// 手动拖动预览区时调用。
    func drag(by delta: CGFloat) {
        offset = min(max(0, offset + delta), maxOffset)
        renderPiPFrame()
    }

    /// 上一句 / 下一句。浮窗里的快退、快进按钮也走这里。
    func jumpSentence(direction: Int) {
        let starts = sentenceStarts()
        guard !starts.isEmpty else { return }
        let currentChar = layout.charIndex(forBaselineY: offset)

        let target: Int?
        if direction > 0 {
            target = starts.first { $0 > currentChar + 1 }
        } else {
            target = starts.last { $0 < currentChar - 1 } ?? starts.first
        }
        guard let target else {
            if direction > 0 { offset = maxOffset }
            renderPiPFrame()
            return
        }
        offset = layout.baselineY(forCharIndex: target)
        renderPiPFrame()
    }

    private func sentenceStarts() -> [Int] {
        let text = script as NSString
        var starts: [Int] = [0]
        let terminators: Set<unichar> = [
            0x3002, // 。
            0xFF01, // ！
            0xFF1F, // ？
            0xFF1B, // ；
            0x21,   // !
            0x3F,   // ?
            0x3B,   // ;
            0x0A    // 换行
        ]
        for i in 0..<text.length {
            if terminators.contains(text.character(at: i)), i + 1 < text.length {
                starts.append(i + 1)
            }
        }
        return starts
    }

    // MARK: - 画中画

    func startPiP() {
        guard pip.isSupported else { return }
        if offset >= maxOffset - 1 { offset = 0 }
        if scrollMode == .auto {
            isPlaying = true
            if countdownSeconds > 0 {
                countdownEndsAt = Date().addingTimeInterval(Double(countdownSeconds))
                countdownRemaining = countdownSeconds
            }
        } else {
            // 手动模式开窗后不自己滚，等音量键 / 快进快退 / 遥控。
            isPlaying = false
            countdownEndsAt = nil
            countdownRemaining = nil
        }
        pip.setPlaybackPaused(!isPlaying)
        if volumeKeysEnabled { volumeKeys.start() }
        remote.start(isPlaying: isPlaying)
        updateTimer()
        renderPiPFrame()
        pip.start()
    }

    func stopPiP() {
        pip.stop()
        volumeKeys.stop()
        remote.stop()
        isPlaying = false
        countdownEndsAt = nil
        countdownRemaining = nil
        updateTimer()
    }

    private func renderPiPFrame() {
        // 开启前推的帧是垫底帧，避免浮窗先闪一下空白。
        if let buffer = FrameRenderer.sampleBuffer(
            layout: layout, offset: offset, size: shape.frameSize,
            darkness: darkness, countdown: countdownRemaining
        ) {
            pip.enqueue(buffer)
        }
    }

    // MARK: - 时钟

    /// 用 DispatchSourceTimer 而不是 CADisplayLink：
    /// 切到原生相机后 App 在后台，CADisplayLink 会被系统暂停，文字就冻住了。
    private func updateTimer() {
        let shouldRun = isPlaying || isPiPActive
        if shouldRun, timer == nil {
            lastTick = Date()
            let newTimer = DispatchSource.makeTimerSource(queue: .main)
            newTimer.schedule(deadline: .now(), repeating: .milliseconds(50),
                              leeway: .milliseconds(10))
            newTimer.setEventHandler { [weak self] in
                Task { @MainActor in self?.tick() }
            }
            newTimer.resume()
            timer = newTimer
        } else if !shouldRun, let timer {
            timer.cancel()
            self.timer = nil
            lastTick = nil
        }
    }

    private func tick() {
        let now = Date()
        let dt = lastTick.map { now.timeIntervalSince($0) } ?? 0
        lastTick = now
        tickCount += 1

        if let countdownEndsAt {
            let remaining = countdownEndsAt.timeIntervalSince(now)
            if remaining <= 0 {
                self.countdownEndsAt = nil
                countdownRemaining = nil
            } else {
                countdownRemaining = Int(ceil(remaining))
            }
        } else if isPlaying {
            offset = min(offset + CGFloat(speed * dt), maxOffset)
            if offset >= maxOffset {
                isPlaying = false
                pip.setPlaybackPaused(true)
            }
        }

        // 20fps 推帧；暂停时每秒补一帧，防止浮窗队列见底变黑。
        if isPiPActive && (isPlaying || countdownRemaining != nil || tickCount % 20 == 0) {
            renderPiPFrame()
        }
        if !isPlaying && !isPiPActive {
            updateTimer()
        }
    }
}
