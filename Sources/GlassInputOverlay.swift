import AppKit
import ApplicationServices
import CoreText
import QuartzCore

private final class GlassPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct StyledChar {
    let char: Character
    let bornAt: CFTimeInterval
    var smoothX: CGFloat?
    var smoothY: CGFloat?
}

private struct FadingChar {
    let char: Character
    let x: CGFloat
    let y: CGFloat
    let fadedAt: CFTimeInterval
}

private struct WrappedLine {
    let line: CTLine
    let utf16Start: Int
    let utf16End: Int
    let width: CGFloat
}

private final class LiquidGlassCanvasView: NSView {
    private let font = NSFont.systemFont(ofSize: 15, weight: .medium)
    private let leftIndicatorSpace: CGFloat = 40
    private let rightPadding: CGFloat = 16
    private let topPadding: CGFloat = 10
    private let bottomPadding: CGFloat = 10
    private let singleLineHeight: CGFloat = 40
    private let lineHeight: CGFloat = 22
    private let emptyMinWidth: CGFloat = 86
    private let maxBarWidth: CGFloat = 520
    private let trailLength: Int = 4
    private let cornerRadius: CGFloat = 20

    private var displayedChars: [StyledChar] = []
    private var targetChars: [Character] = []
    private var fadingChars: [FadingChar] = []
    private var revealAccumulator: CFTimeInterval = 0
    private var lastChangeTime: CFTimeInterval = 0
    private var currentScrollY: CGFloat = 0
    private var audioLevel: CGFloat = 0
    private var smoothAudioLevel: CGFloat = 0
    private var waitingForField = false
    private var maxBarHeight: CGFloat = 340
    private var detectedLightBackdrop: Bool?

    private var cachedLines: [WrappedLine] = []
    private var cachedText = ""
    private var fontAscent: CGFloat = 14
    private var fontDescent: CGFloat = 4

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fontAscent = CTFontGetAscent(font as CTFont)
        fontDescent = CTFontGetDescent(font as CTFont)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        fontAscent = CTFontGetAscent(font as CTFont)
        fontDescent = CTFontGetDescent(font as CTFont)
    }

    func setWaitingForField(_ waiting: Bool) {
        waitingForField = waiting
    }

    func setDetectedLightBackdrop(_ isLight: Bool?) {
        detectedLightBackdrop = isLight
    }

    func setMaxBarHeight(_ maxHeight: CGFloat) {
        maxBarHeight = max(singleLineHeight * 2, maxHeight)
    }

    func setAudioLevel(_ level: Float) {
        audioLevel = CGFloat(max(0, min(1, level)))
    }

    /// Updates the target recognized text; new characters are revealed smoothly letter-by-letter
    /// in `tick(now:dt:)`, while revised suffixes dissolve gently as fading ghosts.
    func updateTargetText(_ text: String, now: CFTimeInterval) {
        let next = Array(text)
        if next == targetChars { return }
        targetChars = next

        var common = 0
        let limit = min(displayedChars.count, targetChars.count)
        while common < limit && displayedChars[common].char == targetChars[common] {
            common += 1
        }

        // Turn replaced suffix into quick fading ghosts so partial ASR revisions never blink abruptly.
        if common < displayedChars.count {
            for idx in common..<displayedChars.count {
                let old = displayedChars[idx]
                if let x = old.smoothX, let y = old.smoothY {
                    fadingChars.append(FadingChar(char: old.char, x: x, y: y, fadedAt: now))
                }
            }
            if fadingChars.count > 48 {
                fadingChars.removeFirst(fadingChars.count - 48)
            }
            displayedChars.removeSubrange(common..<displayedChars.count)
            lastChangeTime = now
            rebuildWrappedLines()
        }
    }

    func reset() {
        displayedChars.removeAll()
        targetChars.removeAll()
        fadingChars.removeAll()
        cachedLines.removeAll()
        cachedText = ""
        currentScrollY = 0
        revealAccumulator = 0
        lastChangeTime = 0
    }

    private func rebuildWrappedLines() {
        let fullString = String(displayedChars.map(\.char))
        cachedText = fullString
        cachedLines.removeAll()
        guard !fullString.isEmpty else { return }

        let maxTextWidth = max(40, maxBarWidth - leftIndicatorSpace - rightPadding)
        let attr = NSAttributedString(string: fullString, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let totalUTF16 = fullString.utf16.count

        var start = 0
        while start < totalUTF16 {
            let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(maxTextWidth))
            guard count > 0 else { break }
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            let rawWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let trailingWS = CGFloat(CTLineGetTrailingWhitespaceWidth(line))
            let effectiveWidth = max(0, rawWidth - trailingWS)
            cachedLines.append(WrappedLine(line: line, utf16Start: start, utf16End: start + count, width: effectiveWidth))
            start += count
        }
    }

    /// Advances smooth animations and returns the desired (width, height) for the glass bar.
    func tick(now: CFTimeInterval, dt: CFTimeInterval) -> CGSize {
        let audioFactor = CGFloat(min(1.0, dt * 14.0))
        smoothAudioLevel += (audioLevel - smoothAudioLevel) * audioFactor
        audioLevel *= CGFloat(max(0.0, 1.0 - dt * 5.0))

        // Remove expired ghost characters.
        if !fadingChars.isEmpty {
            fadingChars.removeAll { now - $0.fadedAt > 0.13 }
        }

        // Smooth letter-by-letter reveal without falling behind live speech.
        if displayedChars.count < targetChars.count {
            let backlog = targetChars.count - displayedChars.count
            let charInterval: CFTimeInterval = backlog > 24 ? 0.008 : (backlog > 10 ? 0.013 : 0.020)
            revealAccumulator += dt
            var addedAny = false
            var addedThisFrame = 0
            let maxPerFrame = backlog > 28 ? 3 : (backlog > 14 ? 2 : 1)

            while revealAccumulator >= charInterval && displayedChars.count < targetChars.count && addedThisFrame < maxPerFrame {
                revealAccumulator -= charInterval
                let nextChar = targetChars[displayedChars.count]
                let microStagger = Double(addedThisFrame) * 0.006
                displayedChars.append(
                    StyledChar(char: nextChar, bornAt: now + microStagger, smoothX: nil, smoothY: nil)
                )
                lastChangeTime = now
                addedAny = true
                addedThisFrame += 1
            }
            if displayedChars.count >= targetChars.count {
                revealAccumulator = 0
            }
            if addedAny {
                rebuildWrappedLines()
            }
        } else {
            revealAccumulator = 0
        }

        let desiredSize: CGSize
        if displayedChars.isEmpty || cachedLines.isEmpty {
            desiredSize = CGSize(width: emptyMinWidth, height: singleLineHeight)
            currentScrollY = 0
        } else {
            let widestLine = cachedLines.map(\.width).max() ?? 0
            let width = min(maxBarWidth, max(emptyMinWidth, leftIndicatorSpace + ceil(widestLine) + rightPadding))
            let contentHeight: CGFloat
            if cachedLines.count == 1 {
                contentHeight = singleLineHeight
            } else {
                contentHeight = topPadding + CGFloat(cachedLines.count) * lineHeight + bottomPadding
            }
            let clampedHeight = min(maxBarHeight, max(singleLineHeight, contentHeight))
            desiredSize = CGSize(width: width, height: clampedHeight)

            let targetScrollY = max(0, contentHeight - clampedHeight)
            let scrollFactor = CGFloat(min(1.0, dt * 16.0))
            currentScrollY += (targetScrollY - currentScrollY) * scrollFactor
            if abs(targetScrollY - currentScrollY) < 0.25 {
                currentScrollY = targetScrollY
            }
        }

        // Smoothly interpolate character positions so word-wrapping and revisions flow like liquid.
        updateSmoothCharacterPositions(dt: dt)

        needsDisplay = true
        return desiredSize
    }

    private func baselineY(forLine lineIndex: Int) -> CGFloat {
        if cachedLines.count <= 1 {
            return floor((bounds.height - (fontAscent + fontDescent)) / 2 + fontDescent) + 0.5
        }
        let topBaseline = bounds.height - topPadding - fontAscent - 1.0 + currentScrollY
        return topBaseline - CGFloat(lineIndex) * lineHeight
    }

    private func updateSmoothCharacterPositions(dt: CFTimeInterval) {
        guard !displayedChars.isEmpty, !cachedLines.isEmpty else { return }
        let posFactor = CGFloat(min(1.0, dt * 24.0))

        var utf16Offset = 0
        var lineIdx = 0

        for idx in 0..<displayedChars.count {
            let charUTF16Count = String(displayedChars[idx].char).utf16.count
            while lineIdx + 1 < cachedLines.count && utf16Offset >= cachedLines[lineIdx].utf16End {
                lineIdx += 1
            }
            let wrapped = cachedLines[lineIdx]
            let glyphX = CGFloat(CTLineGetOffsetForStringIndex(wrapped.line, utf16Offset, nil))
            let targetX = leftIndicatorSpace + glyphX
            let targetY = baselineY(forLine: lineIdx)

            if let sx = displayedChars[idx].smoothX, let sy = displayedChars[idx].smoothY {
                let nx = sx + (targetX - sx) * posFactor
                let ny = sy + (targetY - sy) * posFactor
                displayedChars[idx].smoothX = abs(targetX - nx) < 0.2 ? targetX : nx
                displayedChars[idx].smoothY = abs(targetY - ny) < 0.2 ? targetY : ny
            } else {
                displayedChars[idx].smoothX = targetX
                displayedChars[idx].smoothY = targetY
            }

            utf16Offset += charUTF16Count
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let now = CACurrentMediaTime()

        drawLiquidRim(in: ctx)
        drawListeningIndicator(in: ctx, now: now)

        if displayedChars.isEmpty && fadingChars.isEmpty {
            drawWaitingDots(in: ctx, now: now)
        } else {
            drawFadingGhosts(in: ctx, now: now)
            drawAnimatedText(in: ctx, now: now)
        }
    }

    private func drawLiquidRim(in ctx: CGContext) {
        let insetRect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let radius = min(cornerRadius, insetRect.height / 2)
        let path = CGPath(roundedRect: insetRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        let glowBoost = min(1.0, smoothAudioLevel * 1.4)
        let isLight = isLightTheme()
        let rimColor: NSColor
        if isLight {
            rimColor = NSColor(
                calibratedRed: 0.36 + 0.14 * glowBoost,
                green: 0.26 + 0.08 * glowBoost,
                blue: 0.58 + 0.14 * glowBoost,
                alpha: 0.18 + 0.12 * glowBoost
            )
        } else {
            rimColor = NSColor(
                calibratedRed: 0.92 + 0.06 * glowBoost,
                green: 0.88 + 0.04 * glowBoost,
                blue: 1.0,
                alpha: 0.14 + 0.12 * glowBoost
            )
        }
        ctx.addPath(path)
        ctx.setStrokeColor(rimColor.cgColor)
        ctx.setLineWidth(0.75)
        ctx.strokePath()

        // Ultra-delicate crystal-clear glass top refraction highlight.
        ctx.addPath(path)
        ctx.clip()
        let sheenColors = [
            NSColor.white.withAlphaComponent(0.08).cgColor,
            NSColor.white.withAlphaComponent(0.0).cgColor
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: sheenColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: bounds.midX, y: bounds.maxY),
                end: CGPoint(x: bounds.midX, y: max(bounds.midY, bounds.maxY - 22)),
                options: []
            )
        }
        ctx.restoreGState()
    }

    private func drawListeningIndicator(in ctx: CGContext, now: CFTimeInterval) {
        // Keep the indicator aligned with the first line of text even when the bar grows taller.
        let centerY = bounds.height - singleLineHeight / 2
        let baseX: CGFloat = 16
        let barCount = 3
        let barWidth: CGFloat = 3.0
        let barSpacing: CGFloat = 3.2

        ctx.saveGState()
        let glowColor: NSColor = waitingForField
            ? NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.24, alpha: 0.75)
            : NSColor(calibratedRed: 0.76, green: 0.34, blue: 1.0, alpha: 0.85)
        ctx.setShadow(offset: .zero, blur: 6, color: glowColor.cgColor)

        for i in 0..<barCount {
            let phaseShift = Double(i) * 1.15
            let idleWave = 0.5 + 0.5 * sin(now * 4.2 + phaseShift)
            let energy = max(CGFloat(idleWave) * 0.38, min(1.0, smoothAudioLevel * (1.2 + CGFloat(i % 2) * 0.45)))
            let minH: CGFloat = 5.5
            let maxH: CGFloat = 17.0
            let h = minH + (maxH - minH) * energy
            let x = baseX + CGFloat(i) * (barWidth + barSpacing)
            let rect = CGRect(x: x, y: centerY - h / 2, width: barWidth, height: h)
            let pill = CGPath(roundedRect: rect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil)

            let color: NSColor
            if waitingForField {
                color = NSColor(calibratedRed: 0.98, green: 0.70, blue: 0.32, alpha: 0.95)
            } else {
                let t = CGFloat(i) / CGFloat(max(1, barCount - 1))
                color = interpolateNeonPurple(t: 0.45 + 0.55 * t, base: .white)
            }
            ctx.addPath(pill)
            ctx.setFillColor(color.cgColor)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    private func drawWaitingDots(in ctx: CGContext, now: CFTimeInterval) {
        let centerY = bounds.height - singleLineHeight / 2
        let startX: CGFloat = leftIndicatorSpace + 4
        let dotSize: CGFloat = 4.5
        let spacing: CGFloat = 9.0

        ctx.saveGState()
        for i in 0..<3 {
            let wave = 0.5 + 0.5 * sin(now * 3.8 - Double(i) * 0.75)
            let alpha = 0.28 + 0.55 * CGFloat(wave)
            let scale = 0.85 + 0.25 * CGFloat(wave)
            let size = dotSize * scale
            let x = startX + CGFloat(i) * spacing - size / 2
            let y = centerY - size / 2
            let dotRect = CGRect(x: x, y: y, width: size, height: size)

            let color = interpolateNeonPurple(t: 0.35 + 0.45 * CGFloat(wave), base: baseTextColor())
                .withAlphaComponent(alpha)
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: dotRect)
        }
        ctx.restoreGState()
    }

    private func drawFadingGhosts(in ctx: CGContext, now: CFTimeInterval) {
        guard !fadingChars.isEmpty else { return }
        let baseColor = baseTextColor()
        let clipRect = CGRect(
            x: leftIndicatorSpace - 4,
            y: 4,
            width: max(0, bounds.width - leftIndicatorSpace - rightPadding + 10),
            height: max(0, bounds.height - 8)
        )
        ctx.saveGState()
        ctx.clip(to: clipRect)

        for ghost in fadingChars {
            let age = max(0, now - ghost.fadedAt)
            let progress = CGFloat(min(1.0, age / 0.12))
            let alpha = (1.0 - progress) * 0.55
            guard alpha > 0.01 else { continue }

            let color = interpolateNeonPurple(t: 0.55 * (1.0 - progress), base: baseColor).withAlphaComponent(alpha)
            let attr = NSAttributedString(string: String(ghost.char), attributes: [
                .font: font,
                .foregroundColor: color
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: ghost.x, y: ghost.y + progress * 2.0)
            CTLineDraw(line, ctx)
        }
        ctx.restoreGState()
    }

    private func drawAnimatedText(in ctx: CGContext, now: CFTimeInterval) {
        guard !displayedChars.isEmpty else { return }
        let clipRect = CGRect(
            x: leftIndicatorSpace - 4,
            y: 4,
            width: max(0, bounds.width - leftIndicatorSpace - rightPadding + 10),
            height: max(0, bounds.height - 8)
        )

        ctx.saveGState()
        ctx.clip(to: clipRect)

        let baseColor = baseTextColor()
        let lastActivityAge = now - lastChangeTime
        let trailDecay = smoothDecay(age: lastActivityAge, hold: 0.25, fade: 0.65)
        let totalCount = displayedChars.count

        for (index, item) in displayedChars.enumerated() {
            guard let drawX = item.smoothX, let drawY = item.smoothY else { continue }

            // Skip lines completely outside the vertical clip region.
            if drawY < -lineHeight || drawY > bounds.height + lineHeight {
                continue
            }

            // Smooth fade-in and subtle vertical rise for each newly revealed letter.
            let elapsed = now - item.bornAt
            if elapsed < -0.005 { continue }
            let age = max(0, elapsed)
            let appearLinear = CGFloat(min(1.0, age / 0.16))
            let appearEase = 1.0 - pow(1.0 - appearLinear, 3.0)
            let yOffset = -(1.0 - appearEase) * 2.5

            // Soft top-edge fade only when vertically scrolled on very long texts.
            var edgeAlpha: CGFloat = 1.0
            if currentScrollY > 1.0 {
                let topEdge = bounds.height - 6.0
                let distFromTop = topEdge - (drawY + fontAscent)
                if distFromTop < 18.0 {
                    edgeAlpha = max(0.0, min(1.0, distFromTop / 18.0))
                }
            }

            // Neon purple gradient strictly on the last few letters (not whole words).
            let distFromEnd = (totalCount - 1) - index
            let neonIntensity: CGFloat
            if distFromEnd < trailLength {
                let posFactor = 1.0 - CGFloat(distFromEnd) / CGFloat(trailLength)
                neonIntensity = min(1.0, posFactor * trailDecay)
            } else {
                neonIntensity = 0.0
            }

            let finalAlpha = appearEase * edgeAlpha
            guard finalAlpha > 0.01 else { continue }

            let color = interpolateNeonPurple(t: neonIntensity, base: baseColor).withAlphaComponent(finalAlpha)

            ctx.saveGState()
            if neonIntensity > 0.04 {
                let glowAlpha = neonIntensity * 0.88 * finalAlpha
                let glowColor = NSColor(calibratedRed: 0.75, green: 0.24, blue: 1.0, alpha: glowAlpha)
                ctx.setShadow(offset: .zero, blur: 3.5 + 8.5 * neonIntensity, color: glowColor.cgColor)
            } else {
                // Crisp subtle legibility shadow adapted to light or dark backdrop over clear glass.
                let subtleShadow = isLightTheme()
                    ? NSColor.white.withAlphaComponent(0.36 * finalAlpha)
                    : NSColor.black.withAlphaComponent(0.26 * finalAlpha)
                ctx.setShadow(offset: CGSize(width: 0, height: -0.5), blur: 2.2, color: subtleShadow.cgColor)
            }

            let charAttr = NSAttributedString(string: String(item.char), attributes: [
                .font: font,
                .foregroundColor: color
            ])
            let charLine = CTLineCreateWithAttributedString(charAttr)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: drawX, y: drawY + yOffset)
            CTLineDraw(charLine, ctx)
            ctx.restoreGState()
        }

        ctx.restoreGState()
    }

    private func smoothDecay(age: CFTimeInterval, hold: CFTimeInterval, fade: CFTimeInterval) -> CGFloat {
        if age <= hold { return 1.0 }
        let t = min(1.0, (age - hold) / max(0.001, fade))
        let eased = 1.0 - pow(1.0 - t, 3.0)
        return CGFloat(1.0 - eased)
    }

    private func isLightTheme() -> Bool {
        if let detectedLightBackdrop {
            return detectedLightBackdrop
        }
        return effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .darkAqua
    }

    private func baseTextColor() -> NSColor {
        if isLightTheme() {
            return NSColor(calibratedRed: 0.09, green: 0.08, blue: 0.14, alpha: 0.95)
        } else {
            return NSColor(calibratedRed: 0.97, green: 0.97, blue: 1.0, alpha: 0.97)
        }
    }

    /// Multi-stop neon purple gradient:
    /// base text -> deep royal purple -> electric violet -> neon magenta-purple -> bright neon lavender.
    private func interpolateNeonPurple(t rawT: CGFloat, base: NSColor) -> NSColor {
        let t = max(0, min(1, rawT))
        let b = base.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

        let stops: [(CGFloat, (CGFloat, CGFloat, CGFloat))] = [
            (0.00, (b.redComponent, b.greenComponent, b.blueComponent)),
            (0.24, (0.49, 0.23, 0.93)), // #7C3AED deep violet
            (0.56, (0.68, 0.33, 0.99)), // #A855F7 electric purple
            (0.82, (0.86, 0.28, 0.96)), // #DB47F5 neon purple-magenta
            (1.00, (0.95, 0.68, 1.00))  // #F2ADFF luminous neon lavender
        ]

        for i in 0..<(stops.count - 1) {
            let (t0, c0) = stops[i]
            let (t1, c1) = stops[i + 1]
            if t <= t1 {
                let local = (t - t0) / max(0.0001, t1 - t0)
                let r = c0.0 + (c1.0 - c0.0) * local
                let g = c0.1 + (c1.1 - c0.1) * local
                let bl = c0.2 + (c1.2 - c0.2) * local
                return NSColor(srgbRed: r, green: g, blue: bl, alpha: 1.0)
            }
        }
        return NSColor(srgbRed: 0.95, green: 0.68, blue: 1.00, alpha: 1.0)
    }
}

final class GlassInputOverlay {
    private let panel: GlassPanel
    private let canvas: LiquidGlassCanvasView
    private let minWidth: CGFloat = 86
    private let minHeight: CGFloat = 40
    private let cornerRadius: CGFloat = 20
    private let verticalGap: CGFloat = 12

    private var timer: Timer?
    private var lastFrameTime: CFTimeInterval = 0
    private var currentSize = CGSize(width: 86, height: 40)
    private var targetSize = CGSize(width: 86, height: 40)
    private var anchorPoint: CGPoint = .zero
    private var anchorBottomEdgeY: CGFloat = 0
    private var currentOrigin: CGPoint = .zero
    private var isVisible = false
    private var hideWorkItem: DispatchWorkItem?

    init() {
        let initialFrame = NSRect(x: 0, y: 0, width: 86, height: 40)
        panel = GlassPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.alphaValue = 0

        canvas = LiquidGlassCanvasView(frame: NSRect(origin: .zero, size: initialFrame.size))
        canvas.autoresizingMask = [.width, .height]

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: initialFrame.size))
            glass.autoresizingMask = [.width, .height]
            glass.style = .clear
            glass.cornerRadius = cornerRadius
            glass.tintColor = nil
            glass.contentView = canvas
            panel.contentView = glass
        } else {
            let container = NSView(frame: NSRect(origin: .zero, size: initialFrame.size))
            container.autoresizingMask = [.width, .height]
            container.wantsLayer = true
            container.layer?.cornerRadius = cornerRadius
            container.layer?.masksToBounds = true
            container.layer?.backgroundColor = NSColor.clear.cgColor

            let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: initialFrame.size))
            effect.autoresizingMask = [.width, .height]
            effect.material = .popover
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.alphaValue = 0.32
            container.addSubview(effect)
            container.addSubview(canvas)
            panel.contentView = container
        }
    }

    func show(near element: AXUIElement?, waitingForField: Bool) {
        hideWorkItem?.cancel()
        hideWorkItem = nil

        canvas.reset()
        canvas.setWaitingForField(waitingForField)
        currentSize = CGSize(width: minWidth, height: minHeight)
        targetSize = currentSize

        let anchor = resolveAnchor(for: element)
        anchorPoint = anchor.origin
        anchorBottomEdgeY = anchor.belowCaretTopY

        if let screen = screenFor(anchorX: anchorPoint.x, preferredBottomY: anchorPoint.y) {
            canvas.setMaxBarHeight(max(minHeight * 2, screen.visibleFrame.height * 0.45))
        }

        let targetFrame = clampedFrame(
            anchorX: anchorPoint.x,
            preferredBottomY: anchorPoint.y,
            belowCaretTopY: anchorBottomEdgeY,
            size: currentSize
        )
        canvas.setDetectedLightBackdrop(detectTargetBackdropIsLight(appKitFrame: targetFrame))
        currentOrigin = targetFrame.origin

        let startFrame = NSRect(x: targetFrame.origin.x, y: targetFrame.origin.y - 6, width: targetFrame.width, height: targetFrame.height)
        panel.setFrame(startFrame, display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        isVisible = true

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(targetFrame, display: true)
        }

        startAnimationLoop()
    }

    func reposition(near element: AXUIElement?, waitingForField: Bool, resetText: Bool) {
        guard isVisible else { return }
        canvas.setWaitingForField(waitingForField)
        if resetText {
            canvas.reset()
            targetSize = CGSize(width: minWidth, height: minHeight)
        }
        let anchor = resolveAnchor(for: element)
        anchorPoint = anchor.origin
        anchorBottomEdgeY = anchor.belowCaretTopY
    }

    func updateText(_ text: String) {
        guard isVisible else { return }
        canvas.updateTargetText(text, now: CACurrentMediaTime())
    }

    func updateAudioLevel(_ level: Float) {
        guard isVisible else { return }
        canvas.setAudioLevel(level)
    }

    func hide(after delay: TimeInterval = 0.20) {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isVisible else { return }
            self.isVisible = false
            self.stopAnimationLoop()
            let endFrame = NSRect(
                x: self.panel.frame.origin.x,
                y: self.panel.frame.origin.y - 5,
                width: self.panel.frame.width,
                height: self.panel.frame.height
            )
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                self.panel.animator().alphaValue = 0
                self.panel.animator().setFrame(endFrame, display: true)
            }, completionHandler: { [weak self] in
                guard let self, !self.isVisible else { return }
                self.panel.orderOut(nil)
                self.canvas.reset()
            })
        }
        hideWorkItem = work
        if delay <= 0 {
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func startAnimationLoop() {
        stopAnimationLoop()
        lastFrameTime = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.stepFrame()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopAnimationLoop() {
        timer?.invalidate()
        timer = nil
    }

    private func stepFrame() {
        guard isVisible else { return }
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.001, now - lastFrameTime))
        lastFrameTime = now

        targetSize = canvas.tick(now: now, dt: dt)

        // Smoothly stretch both width and height.
        let sizeFactor = CGFloat(min(1.0, dt * 15.0))
        currentSize.width += (targetSize.width - currentSize.width) * sizeFactor
        currentSize.height += (targetSize.height - currentSize.height) * sizeFactor
        if abs(targetSize.width - currentSize.width) < 0.25 { currentSize.width = targetSize.width }
        if abs(targetSize.height - currentSize.height) < 0.25 { currentSize.height = targetSize.height }

        let desired = clampedFrame(
            anchorX: anchorPoint.x,
            preferredBottomY: anchorPoint.y,
            belowCaretTopY: anchorBottomEdgeY,
            size: currentSize
        )

        let posFactor = CGFloat(min(1.0, dt * 16.0))
        currentOrigin.x += (desired.origin.x - currentOrigin.x) * posFactor
        currentOrigin.y += (desired.origin.y - currentOrigin.y) * posFactor
        if abs(desired.origin.x - currentOrigin.x) < 0.25 { currentOrigin.x = desired.origin.x }
        if abs(desired.origin.y - currentOrigin.y) < 0.25 { currentOrigin.y = desired.origin.y }

        let nextFrame = NSRect(origin: currentOrigin, size: currentSize)
        if abs(panel.frame.width - nextFrame.width) > 0.15
            || abs(panel.frame.height - nextFrame.height) > 0.15
            || abs(panel.frame.origin.x - nextFrame.origin.x) > 0.15
            || abs(panel.frame.origin.y - nextFrame.origin.y) > 0.15 {
            panel.setFrame(nextFrame, display: true)
        }
    }

    // MARK: - Cursor & Input Location Resolution

    private func resolveAnchor(for element: AXUIElement?) -> (origin: CGPoint, belowCaretTopY: CGFloat) {
        if let element, let caretQuartz = caretBoundsInQuartz(for: element) {
            return quartzRectToAnchor(caretQuartz)
        }
        if let element, let fieldQuartz = elementBoundsInQuartz(for: element) {
            let mouse = NSEvent.mouseLocation
            let primaryH = primaryScreenHeight()
            let mouseQuartzX = mouse.x
            let x: CGFloat
            if mouseQuartzX >= fieldQuartz.minX && mouseQuartzX <= fieldQuartz.maxX {
                x = mouseQuartzX - 20
            } else {
                x = fieldQuartz.minX
            }
            let topAppKitY = primaryH - fieldQuartz.minY
            let bottomAppKitY = primaryH - fieldQuartz.maxY
            return (CGPoint(x: x, y: topAppKitY + verticalGap), bottomAppKitY - verticalGap)
        }
        let mouse = NSEvent.mouseLocation
        return (CGPoint(x: mouse.x - 20, y: mouse.y + 18), mouse.y - 18)
    }

    private func quartzRectToAnchor(_ rect: CGRect) -> (origin: CGPoint, belowCaretTopY: CGFloat) {
        let primaryH = primaryScreenHeight()
        let topAppKitY = primaryH - rect.minY
        let bottomAppKitY = primaryH - rect.maxY
        let preferredX = rect.minX - 14
        return (CGPoint(x: preferredX, y: topAppKitY + verticalGap), bottomAppKitY - verticalGap)
    }

    private func detectTargetBackdropIsLight(appKitFrame: NSRect) -> Bool? {
        // Check the frontmost app's own AppleInterfaceStyle / appearance preference if overridden.
        if let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           let appDefaults = UserDefaults(suiteName: bundleID) {
            if let style = appDefaults.string(forKey: "AppleInterfaceStyle") {
                return style.lowercased() != "dark"
            }
            if appDefaults.bool(forKey: "NSRequiresAquaSystemAppearance") {
                return true
            }
        }
        // Fallback: NSGlassEffectView's effectiveAppearance adapts to the backdrop automatically on macOS 26+.
        return nil
    }

    private func primaryScreenHeight() -> CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    private func caretBoundsInQuartz(for element: AXUIElement) -> CGRect? {
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
              let rangeValue,
              CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }

        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range) else { return nil }

        if let rect = boundsForRange(element: element, range: CFRange(location: range.location, length: 0)), isSaneRect(rect) {
            return rect
        }
        if range.location > 0,
           let prev = boundsForRange(element: element, range: CFRange(location: range.location - 1, length: 1)),
           isSaneRect(prev) {
            return CGRect(x: prev.maxX, y: prev.minY, width: 2, height: prev.height)
        }
        if let rect = boundsForRange(element: element, range: CFRange(location: range.location, length: 1)), isSaneRect(rect) {
            return rect
        }
        return nil
    }

    private func boundsForRange(element: AXUIElement, range: CFRange) -> CGRect? {
        var mutableRange = range
        guard let axRange = AXValueCreate(.cfRange, &mutableRange) else { return nil }
        var boundsValue: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            axRange,
            &boundsValue
        ) == .success,
              let boundsValue,
              CFGetTypeID(boundsValue) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(boundsValue as! AXValue, .cgRect, &rect) else { return nil }
        return rect
    }

    private func elementBoundsInQuartz(for element: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posVal, let sizeVal,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else { return nil }
        let rect = CGRect(origin: pos, size: size)
        return isSaneRect(rect) ? rect : nil
    }

    private func isSaneRect(_ rect: CGRect) -> Bool {
        guard rect.origin.x.isFinite && rect.origin.y.isFinite && rect.size.width.isFinite && rect.size.height.isFinite else {
            return false
        }
        guard rect.size.height > 2 && rect.size.height < 4000 else { return false }
        if rect.origin.x == 0 && rect.origin.y == 0 && rect.size.width == 0 { return false }
        return true
    }

    private func screenFor(anchorX: CGFloat, preferredBottomY: CGFloat) -> NSScreen? {
        let probe = CGPoint(x: anchorX + 20, y: preferredBottomY)
        return NSScreen.screens.first(where: { $0.frame.contains(probe) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func clampedFrame(anchorX: CGFloat, preferredBottomY: CGFloat, belowCaretTopY: CGFloat, size: CGSize) -> NSRect {
        guard let visible = screenFor(anchorX: anchorX, preferredBottomY: preferredBottomY)?.visibleFrame else {
            return NSRect(x: anchorX, y: preferredBottomY, width: size.width, height: size.height)
        }

        let margin: CGFloat = 12
        let clampedX = max(visible.minX + margin, min(anchorX, visible.maxX - size.width - margin))
        var y = preferredBottomY
        if y + size.height > visible.maxY - margin {
            let belowY = belowCaretTopY - size.height
            if belowY >= visible.minY + margin {
                y = belowY
            } else {
                y = visible.maxY - size.height - margin
            }
        }
        y = max(visible.minY + margin, min(y, visible.maxY - size.height - margin))
        return NSRect(x: clampedX, y: y, width: size.width, height: size.height)
    }
}
