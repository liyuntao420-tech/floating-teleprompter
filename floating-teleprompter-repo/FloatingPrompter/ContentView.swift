import SwiftUI
import UIKit

/// 把画中画的 displayLayer 挂进视图层级的宿主视图（本身不可见）。
struct PiPHostView: UIViewRepresentable {
    let engine: PrompterEngine

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        engine.attachHosts(to: uiView)
    }
}

struct ContentView: View {
    @StateObject private var engine = PrompterEngine()
    @State private var dragStartOffset: CGFloat?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                preview
                transportControls
                manualScrollControls
                pipButton
                settings
                scriptEditor
                footerNote
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .overlay(alignment: .topLeading) {
            PiPHostView(engine: engine)
                .frame(width: 2, height: 2)
                .opacity(0.01)
        }
    }

    // MARK: - 预览（可手动拖动）

    private var preview: some View {
        GeometryReader { geometry in
            let frameSize = engine.shape.frameSize
            let scale = geometry.size.width / frameSize.width
            let readingY = geometry.size.height * 0.35
            let gray = (1.0 - engine.darkness) * 0.28

            ZStack(alignment: .topLeading) {
                Color(red: gray, green: gray, blue: gray)

                Text(engine.script.isEmpty ? "（还没有稿子）" : engine.script)
                    .font(.system(size: engine.fontSize * scale, weight: .semibold))
                    .lineSpacing(engine.fontSize * 0.38 * scale)
                    .foregroundStyle(.white)
                    .frame(width: geometry.size.width - 80 * scale,
                           alignment: .leading)
                    .offset(x: 40 * scale,
                            y: readingY - engine.offset * scale
                                - engine.fontSize * 0.82 * scale)

                // 阅读线标记
                Rectangle()
                    .fill(Color(red: 1.0, green: 0.72, blue: 0.20))
                    .frame(width: 4, height: engine.fontSize * 1.05 * scale)
                    .offset(x: 10, y: readingY - engine.fontSize * 0.77 * scale)

                if let countdown = engine.countdownRemaining {
                    Text("\(countdown)")
                        .font(.system(size: 72, weight: .bold))
                        .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.20))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !engine.isPlaying {
                    VStack {
                        Spacer()
                        Text("拖动可手动翻稿 · 点按开始/暂停")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.45), in: Capsule())
                            .padding(.bottom, 10)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        if dragStartOffset == nil {
                            dragStartOffset = engine.offset
                        }
                        let start = dragStartOffset ?? engine.offset
                        let target = start - value.translation.height / scale
                        engine.offset = min(max(0, target), engine.maxOffset)
                    }
                    .onEnded { _ in dragStartOffset = nil }
            )
            .onTapGesture {
                engine.togglePlay()
            }
        }
        .aspectRatio(engine.shape.frameSize.width / engine.shape.frameSize.height,
                     contentMode: .fit)
        .frame(maxHeight: 340)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 手动控制

    private var transportControls: some View {
        HStack(spacing: 12) {
            controlButton(title: "上一句", systemImage: "backward.end.fill") {
                engine.jumpSentence(direction: -1)
            }
            controlButton(title: engine.isPlaying ? "暂停" : "开始",
                          systemImage: engine.isPlaying ? "pause.fill" : "play.fill",
                          prominent: true) {
                engine.togglePlay()
            }
            controlButton(title: "下一句", systemImage: "forward.end.fill") {
                engine.jumpSentence(direction: 1)
            }
            controlButton(title: "回开头", systemImage: "arrow.counterclockwise") {
                engine.reset()
            }
        }
    }

    private var manualScrollControls: some View {
        HStack(spacing: 12) {
            controlButton(title: "上滚", systemImage: "chevron.up") {
                engine.scrollStep(direction: -1)
            }
            controlButton(title: "下滚", systemImage: "chevron.down") {
                engine.scrollStep(direction: 1)
            }
        }
    }

    private func controlButton(title: String,
                               systemImage: String,
                               prominent: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        .buttonStyle(.bordered)
        .tint(prominent ? .orange : .primary)
    }

    // MARK: - 悬浮窗

    private var pipButton: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if engine.isPiPActive {
                    engine.stopPiP()
                } else {
                    engine.startPiP()
                }
            } label: {
                Label(engine.isPiPActive ? "关闭悬浮窗" : "开启悬浮窗",
                      systemImage: "pip.enter")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(engine.isPiPActive ? .red : .orange)
            .disabled(!engine.pip.isSupported)

            if engine.pip.isSupported {
                Text(engine.scrollMode == .manual
                     ? "手动模式：开启后切到苹果原生相机，把小窗拖到镜头正下方。拍摄中按音量＋下滚、音量－上滚；点小窗的快进/快退是下滚/上滚半屏；AirPods 按下一首/上一首也能滚。提词文字不会录进视频里。"
                     : "自动模式：开启后切到苹果原生相机，把小窗拖到镜头正下方、捏合调大小。文字按速度自己滚，音量键也能随时上下调整，点小窗可暂停/继续。提词文字不会录进视频里。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("这台设备不支持画中画（模拟器上也用不了，要在真机上跑）。")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - 设置

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置").font(.headline)

            HStack {
                Text("窗口形状")
                Spacer()
                Picker("窗口形状", selection: $engine.shape) {
                    ForEach(WindowShape.allCases) { shape in
                        Text(shape.label).tag(shape)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
            }

            HStack {
                Text("滚动方式")
                Spacer()
                Picker("滚动方式", selection: $engine.scrollMode) {
                    ForEach(ScrollMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
            }

            HStack {
                Text("开窗倒计时")
                Spacer()
                Picker("开窗倒计时", selection: $engine.countdownSeconds) {
                    Text("无").tag(0)
                    Text("3秒").tag(3)
                    Text("5秒").tag(5)
                    Text("10秒").tag(10)
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
            }

            sliderRow(title: "字号", value: $engine.fontSize, range: 30...72,
                      format: "%.0f")
            sliderRow(title: "滚动速度", value: $engine.speed, range: 8...80,
                      format: "%.0f")
            sliderRow(title: "底色深浅", value: $engine.darkness, range: 0...1,
                      format: "%.2f")
            sliderRow(title: "手动步进(行)", value: $engine.stepLines, range: 1...5,
                      format: "%.0f")

            Toggle("音量键手动滚动（音量＋下滚，音量－上滚）",
                   isOn: $engine.volumeKeysEnabled)

            Text("音量键滚动的原理：悬浮窗开启期间系统音量会被固定在中间档，每按一次滚一步再拉回中间档，关窗后恢复原音量。AirPods 或蓝牙遥控的下一首/上一首也能手动滚动。")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Text("说明：苹果的画中画窗口本身不透明，底图没法真透明透出相机画面，这里只能调深浅。窄条形状贴在镜头下方最不挡取景。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16))
    }

    private func sliderRow(title: String,
                           value: Binding<Double>,
                           range: ClosedRange<Double>,
                           format: String) -> some View {
        HStack(spacing: 12) {
            Text(title).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: format, value.wrappedValue))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }

    // MARK: - 稿子

    private var scriptEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("稿子").font(.headline)
                Spacer()
                Button("粘贴") {
                    if let text = UIPasteboard.general.string, !text.isEmpty {
                        engine.script = text
                        engine.reset()
                    }
                }
                .buttonStyle(.bordered)
                Button("清空") {
                    engine.script = ""
                    engine.reset()
                }
                .buttonStyle(.bordered)
            }

            TextEditor(text: $engine.script)
                .font(.body)
                .frame(minHeight: 190)
                .padding(8)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 16))
                .scrollContentBackground(.hidden)

            Text("共 \(engine.script.count) 字。稿子只存在这台手机上。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var footerNote: some View {
        Text("全免费、无广告、无订阅。用免费 Apple ID 签名装的 App 7 天后会过期，插上 Mac 在 Xcode 里再点一次运行就能续上。")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}
