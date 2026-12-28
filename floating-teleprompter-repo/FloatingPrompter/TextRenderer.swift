import UIKit
import CoreText
import AVFoundation
import CoreMedia

/// 一行排版结果。baselineY 是从全文顶部算起的基线位置。
struct LayoutLine {
    let range: NSRange
    let baselineY: CGFloat
    let line: CTLine
}

/// 把稿子按给定字号和行宽排成行，供预览、跳句和画中画渲染共用同一套坐标。
final class TextLayout {
    let lines: [LayoutLine]
    let totalHeight: CGFloat
    let fontSize: CGFloat
    let textWidth: CGFloat

    init(script: String, fontSize: CGFloat, textWidth: CGFloat) {
        self.fontSize = fontSize
        self.textWidth = textWidth

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = fontSize * 0.38
        paragraph.alignment = .left

        let text = script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "（还没有稿子，先在下面粘贴你的口播稿）"
            : script
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
                .paragraphStyle: paragraph,
                .foregroundColor: UIColor.white
            ]
        )

        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        // 给一个足够高的排版区域，一次排完全文。
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: textWidth, height: 200_000),
                          transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter,
                                             CFRange(location: 0, length: 0),
                                             path, nil)
        let ctLines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        var origins = [CGPoint](repeating: .zero, count: ctLines.count)
        if !ctLines.isEmpty {
            CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        }

        var result: [LayoutLine] = []
        // origins 的 y 以排版区域底部为原点，第一行最大。
        // 换算成“从第一行基线往下”的距离。
        let firstBaseline = origins.first?.y ?? 0
        for (index, ctLine) in ctLines.enumerated() {
            let cfRange = CTLineGetStringRange(ctLine)
            let range = NSRange(location: cfRange.location, length: cfRange.length)
            let baselineY = firstBaseline - origins[index].y
            result.append(LayoutLine(range: range, baselineY: baselineY, line: ctLine))
        }
        self.lines = result
        self.totalHeight = (result.last?.baselineY ?? 0) + fontSize * 0.45
    }

    /// 某个字符所在行的基线位置（跳句时把那一句对到阅读线）。
    func baselineY(forCharIndex index: Int) -> CGFloat {
        for line in lines where index < line.range.location + max(line.range.length, 1) {
            return line.baselineY
        }
        return lines.last?.baselineY ?? 0
    }

    /// 阅读线当前压在哪个字符上。
    func charIndex(forBaselineY y: CGFloat) -> Int {
        var current = 0
        for line in lines {
            if line.baselineY <= y + 1 {
                current = line.range.location
            } else {
                break
            }
        }
        return current
    }
}

/// 把当前滚动位置画成一帧视频，喂给系统画中画。
enum FrameRenderer {

    /// - offset: 阅读线对准的全文基线位置
    /// - darkness: 0...1，1 为纯黑底。画中画窗口本身不透明，
    ///   所以这里只能调底色深浅，做不到透出相机画面。
    static func sampleBuffer(layout: TextLayout,
                             offset: CGFloat,
                             size: CGSize,
                             darkness: Double,
                             countdown: Int?) -> CMSampleBuffer? {
        let width = Int(size.width)
        let height = Int(size.height)
        guard width > 0, height > 0 else { return nil }

        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        guard CVPixelBufferCreate(nil, width, height,
                                  kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary,
                                  &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }

        // 背景
        let gray = CGFloat(1.0 - darkness) * 0.28
        ctx.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))

        let padding: CGFloat = 40
        let readingY = size.height * 0.35   // 阅读线距窗口顶部的距离
        let fontSize = layout.fontSize

        // 阅读线左侧的小标记，帮眼睛定位
        ctx.setFillColor(red: 1.0, green: 0.72, blue: 0.20, alpha: 1)
        let markHeight = fontSize * 1.05
        ctx.fill(CGRect(x: 14,
                        y: size.height - readingY - fontSize * 0.28,
                        width: 6,
                        height: markHeight))

        // 正文。CGContext 原点在左下，所以 y 要上下翻转。
        for line in layout.lines {
            let baselineFromTop = readingY + (line.baselineY - offset)
            if baselineFromTop < -fontSize * 1.6 || baselineFromTop > size.height + fontSize {
                continue
            }
            // 已读过的行变淡
            ctx.setAlpha(line.baselineY < offset - fontSize * 0.4 ? 0.42 : 1.0)
            ctx.textPosition = CGPoint(x: padding, y: size.height - baselineFromTop)
            CTLineDraw(line.line, ctx)
        }
        ctx.setAlpha(1.0)

        // 倒计时大数字
        if let countdown, countdown > 0 {
            let attributed = NSAttributedString(
                string: "\(countdown)",
                attributes: [
                    .font: UIFont.systemFont(ofSize: size.height * 0.42, weight: .bold),
                    .foregroundColor: UIColor(red: 1.0, green: 0.72, blue: 0.20, alpha: 1)
                ]
            )
            let ctLine = CTLineCreateWithAttributedString(attributed)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let lineWidth = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, nil))
            ctx.textPosition = CGPoint(x: (size.width - lineWidth) / 2,
                                       y: (size.height - ascent + descent) / 2)
            CTLineDraw(ctLine, ctx)
        }

        return wrap(buffer)
    }

    private static func wrap(_ pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &format
        ) == noErr, let format else { return nil }

        // 画中画认的是“活流”：时间戳要用当前时钟，duration 也必须给，
        // 否则队列见底后系统会把浮窗画成黑窗。
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 20),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }
}
