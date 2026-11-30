// Finder draws the four icons and their names on this 640 × 426 point backdrop.
// Keep the icon centres in sync with dmg-layout.py.
import AppKit

let W = 640, H = 426
let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "dmg-background.tiff")

func white(_ alpha: CGFloat) -> CGColor { NSColor(calibratedWhite: 1, alpha: alpha).cgColor }
/// Rectangle given from the TOP edge, like Finder positions.
func rect(x: CGFloat, top: CGFloat, w: CGFloat, h: CGFloat) -> CGRect {
    CGRect(x: x, y: CGFloat(H) - top - h, width: w, height: h)
}
func rounded(_ ctx: CGContext, _ r: CGRect, _ radius: CGFloat, fill: CGColor) {
    let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.setFillColor(fill)
    ctx.addPath(path)
    ctx.fillPath()
}

/// Text with its top edge `top` points from the top of the window.
func text(_ s: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat, top: CGFloat,
          x: CGFloat = 20, width: CGFloat? = nil, align: NSTextAlignment = .center, kern: CGFloat = 0,
          emphasis: String? = nil) {
    let p = NSMutableParagraphStyle()
    p.alignment = align
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: NSColor(calibratedWhite: 1, alpha: alpha),
        .paragraphStyle: p,
        .kern: kern,
    ]
    let label = NSMutableAttributedString(string: s, attributes: attrs)
    if let emphasis, let range = s.range(of: emphasis) {
        label.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .semibold),
                           range: NSRange(range, in: s))
    }
    let lineWidth = width ?? CGFloat(W) - 2 * x
    precondition(label.size().width <= lineWidth, "Installer text exceeds its column: \(s)")
    label.draw(in: rect(x: x, top: top, w: lineWidth, h: size + 6))
}

// English follows its Russian line on the same alignment. Both use the same
// type size, with a quieter neutral colour for the translation.
let translationAlpha: CGFloat = 0.62

func pairedText(_ russian: String, _ english: String, size: CGFloat, weight: NSFont.Weight = .regular,
                top: CGFloat, leading: CGFloat, x: CGFloat, width: CGFloat,
                align: NSTextAlignment = .left, emphasis: String? = nil, englishEmphasis: String? = nil) {
    text(russian, size: size, weight: weight, alpha: 0.94, top: top,
         x: x, width: width, align: align, emphasis: emphasis)
    text(english, size: size, weight: weight, alpha: translationAlpha, top: top + leading,
         x: x, width: width, align: align, emphasis: englishEmphasis)
}

func stepNumber(_ number: Int, top: CGFloat, in ctx: CGContext) {
    let circle = rect(x: 34, top: top, w: 34, h: 34)
    ctx.setFillColor(white(0.96))
    ctx.fillEllipse(in: circle)
    let digit = NSAttributedString(string: String(number), attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 23, weight: .bold),
        .foregroundColor: NSColor(calibratedWhite: 0.1, alpha: 1),
    ])
    let size = digit.size()
    digit.draw(at: CGPoint(x: circle.midX - size.width / 2, y: circle.midY - size.height / 2))
}

func draw(_ ctx: CGContext) {
    // One graphite surface groups both drag targets and the instruction.
    ctx.setFillColor(NSColor(srgbRed: 0.099, green: 0.099, blue: 0.108, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    text("SCORPENA", size: 26, weight: .semibold, alpha: 0.98, top: 12, kern: 1.1)
    text("video downloader", size: 12, weight: .regular, alpha: translationAlpha, top: 43)

    rounded(ctx, rect(x: 28, top: 74, w: 584, h: 182), 16,
            fill: NSColor(srgbRed: 0.15, green: 0.15, blue: 0.16, alpha: 1).cgColor)
    let stepTitleX: CGFloat = 78
    stepNumber(1, top: 85, in: ctx)
    pairedText("Перетащи Scorpena в «Программы», затем дважды нажми «Запустить Scorpena»",
               "Drag Scorpena to Applications, then double-click Launch Scorpena.", size: 13,
               top: 86, leading: 18, x: stepTitleX, width: 530,
               emphasis: "«Запустить Scorpena»", englishEmphasis: "Launch Scorpena")

    // Finder chooses black or white for names. Keep small neutral backings
    // immediately behind those names so both system appearances are legible.
    func filenameBacking(x: CGFloat, y: CGFloat, width: CGFloat) {
        rounded(ctx, rect(x: x - width / 2, top: y - 9, w: width, h: 18), 5,
                fill: NSColor(srgbRed: 0.46, green: 0.46, blue: 0.46, alpha: 1).cgColor)
    }
    let iconRowY: CGFloat = 165
    let filenameOffset: CGFloat = 52
    let filenameY = iconRowY + filenameOffset
    filenameBacking(x: 111, y: filenameY, width: 70)
    filenameBacking(x: 303, y: filenameY, width: 84)
    filenameBacking(x: 506, y: filenameY, width: 128)

    text("Applications", size: 12, weight: .regular, alpha: translationAlpha,
         top: filenameY + 11, x: 250, width: 106)
    text("Launch Scorpena", size: 12, weight: .regular, alpha: translationAlpha,
         top: filenameY + 11, x: 432, width: 148)

    // The arrow connects only the two drag-and-drop targets.
    let arrowY = CGFloat(H) - iconRowY
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineWidth(1.5)
    ctx.setStrokeColor(white(0.55))
    ctx.move(to: CGPoint(x: 181, y: arrowY))
    ctx.addLine(to: CGPoint(x: 229, y: arrowY))
    ctx.move(to: CGPoint(x: 222, y: arrowY + 7))
    ctx.addLine(to: CGPoint(x: 229, y: arrowY))
    ctx.addLine(to: CGPoint(x: 222, y: arrowY - 7))
    ctx.strokePath()

    let settingsFilenameY = 322 + filenameOffset
    filenameBacking(x: 106, y: settingsFilenameY, width: 128)
    text("Open Settings", size: 12, weight: .regular, alpha: translationAlpha,
         top: settingsFilenameY + 11, x: 38, width: 136)

    func firstLaunchBlock(title: String, warning: String, settings: String, action: String,
                          top: CGFloat, titleX: CGFloat, alpha: CGFloat) {
        let x: CGFloat = 199
        let width: CGFloat = 422
        text(title, size: 15, weight: .semibold, alpha: alpha, top: top,
             x: titleX, width: x + width - titleX, align: .left)
        text(warning, size: 12.5, weight: .regular, alpha: alpha, top: top + 25,
             x: x, width: width, align: .left)
        text(settings, size: 12.5, weight: .regular, alpha: alpha, top: top + 43,
             x: x, width: width, align: .left, emphasis: action)
    }
    stepNumber(2, top: 265, in: ctx)
    firstLaunchBlock(title: "Разрешение на первый запуск",
                     warning: "Закрой только предупреждение macOS. Оставь это окно открытым.",
                     settings: "Дважды нажми шестерёнку слева, затем «Всё равно открыть».",
                     action: "«Всё равно открыть»", top: 272, titleX: stepTitleX, alpha: 0.94)
    firstLaunchBlock(title: "First launch",
                     warning: "Close only the macOS warning. Keep this window open.",
                     settings: "Double-click the gear on the left, then click Open Anyway.",
                     action: "Open Anyway", top: 346, titleX: 199, alpha: translationAlpha)
}

func render(scale: Int) -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: W * scale, pixelsHigh: H * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: rep) else { fatalError("Cannot create bitmap") }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    draw(context.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    rep.size = NSSize(width: W, height: H)
    return rep
}

let standard = render(scale: 1)
let data: Data?
if output.pathExtension.lowercased() == "png" {
    data = standard.representation(using: .png, properties: [:])
} else {
    data = NSBitmapImageRep.representationOfImageReps(
        in: [standard, render(scale: 2)], using: .tiff,
        properties: [.compressionMethod: NSBitmapImageRep.TIFFCompression.lzw.rawValue]
    )
}
guard let data else { fatalError("Cannot encode backdrop") }
try data.write(to: output)
