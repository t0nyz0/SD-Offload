import SwiftUI
import OffloadEngine

/// Distribution of a sampled sRGB rendition of the displayed image.
struct RGBHistogram: Sendable {
    let r: [Int]
    let g: [Int]
    let b: [Int]
    let luma: [Int]
    let count: Int
    let shadowChannels: Int
    let highlightChannels: Int
    let peak: Int
    let lumaPeak: Int

    func percentage(_ pixels: Int) -> Double { Double(pixels) / Double(count) * 100 }
}

/// Reuse the viewer's decoded CGImage. This never opens the original a second time.
enum HistogramComputer {
    static func compute(image: CGImage) -> RGBHistogram? {
        let scale = min(1, 320.0 / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * scale))
        let h = max(1, Int(Double(image.height) * scale))
        let bitmap = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: colorSpace, bitmapInfo: bitmap), let base = context.data else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = base.bindMemory(to: UInt8.self, capacity: w * h * 4)

        var r = [Int](repeating: 0, count: 256)
        var g = r, b = r, luma = r
        var samples = 0
        var shadowChannels = 0
        var highlightChannels = 0
        for offset in stride(from: 0, to: w * h * 4, by: 4) {
            let alpha = Int(pixels[offset + 3])
            guard alpha > 0 else { continue }
            let red = unpremultiplied(pixels[offset], alpha)
            let green = unpremultiplied(pixels[offset + 1], alpha)
            let blue = unpremultiplied(pixels[offset + 2], alpha)
            r[red] += 1
            g[green] += 1
            b[blue] += 1
            luma[(2126 * red + 7152 * green + 722 * blue + 5000) / 10000] += 1
            samples += 1
            if min(red, green, blue) == 0 { shadowChannels += 1 }
            if max(red, green, blue) == 255 { highlightChannels += 1 }
        }
        guard samples > 0 else { return nil }
        let peak = max(1, r[1...254].max() ?? 0, g[1...254].max() ?? 0, b[1...254].max() ?? 0)
        let lumaPeak = max(1, luma[1...254].max() ?? 0)
        return RGBHistogram(r: r, g: g, b: b, luma: luma, count: samples, shadowChannels: shadowChannels,
                            highlightChannels: highlightChannels, peak: peak, lumaPeak: lumaPeak)
    }

    private static func unpremultiplied(_ color: UInt8, _ alpha: Int) -> Int {
        min(255, (Int(color) * 255 + alpha / 2) / alpha)
    }
}

struct HistogramView: View {
    let image: CGImage?
    var prepared: RGBHistogram?
    @State private var histogram: RGBHistogram?
    @State private var renderedID: ObjectIdentifier?

    var body: some View {
        HistogramChart(histogram: prepared ?? (renderedID == imageID ? histogram : nil),
                       loading: prepared == nil && (renderedID != imageID || image == nil))
            .task(id: imageID) {
                guard prepared == nil, let image else { return }
                let result = await BackgroundWork.run { HistogramComputer.compute(image: image) }
                guard !Task.isCancelled else { return }
                histogram = result
                renderedID = ObjectIdentifier(image)
            }
    }

    private var imageID: ObjectIdentifier? { image.map(ObjectIdentifier.init) }
}

struct HistogramChart: View {
    let histogram: RGBHistogram?
    var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Histogram").font(.system(size: 11, weight: .semibold))
                Spacer()
                Text("sRGB preview").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Canvas { context, size in
                Self.drawGrid(context, size)
                guard let h = histogram else { return }
                var add = context
                add.blendMode = .plusLighter
                Self.fill(add, size, h.r, .red, h.peak)
                Self.fill(add, size, h.g, .green, h.peak)
                Self.fill(add, size, h.b, .blue, h.peak)
                Self.strokeLuma(context, size, h.luma, h.lumaPeak)
            }
            .frame(height: 96)
            .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.12), lineWidth: 1))
            .overlay {
                if histogram == nil {
                    Text(loading ? "Waiting for preview…" : "Histogram unavailable")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                endpoint("Shadows", symbol: "arrow.left.to.line",
                         percent: histogram.map { $0.percentage($0.shadowChannels) }, tint: .cyan)
                Spacer(minLength: 0)
                endpoint("Highlights", symbol: "arrow.right.to.line",
                         percent: histogram.map { $0.percentage($0.highlightChannels) }, tint: .orange)
            }
            .frame(height: 13)
            .help("Percentage of sampled preview pixels with at least one channel at 0 or 255.")
        }
    }

    private func endpoint(_ label: String, symbol: String, percent: Double?, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).foregroundStyle((percent ?? 0) >= 0.5 ? tint : Color.secondary)
            Text(label).lineLimit(1)
            Text(percent.map { $0.formatted(.number.precision(.fractionLength(1))) + "%" } ?? "—")
                .monospacedDigit()
                .frame(width: 41, alignment: .trailing)
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
    }

    // MARK: - Canvas layers

    /// Faint dividers at the quarter tones — blacks | shadows | mids | highlights | whites.
    private static func drawGrid(_ ctx: GraphicsContext, _ size: CGSize) {
        for f in [0.25, 0.5, 0.75] {
            var line = Path()
            line.move(to: CGPoint(x: f * size.width, y: 0))
            line.addLine(to: CGPoint(x: f * size.width, y: size.height))
            ctx.stroke(line, with: .color(.white.opacity(0.05)), lineWidth: 1)
        }
    }

    private static func fill(_ ctx: GraphicsContext, _ size: CGSize, _ bins: [Int], _ color: Color, _ peak: Int) {
        let n = bins.count
        guard n > 1, peak > 0 else { return }
        let stepX = size.width / CGFloat(n - 1)
        var path = Path()
        path.move(to: CGPoint(x: 0, y: size.height))
        for (i, v) in bins.enumerated() {
            let frac = min(CGFloat(v) / CGFloat(peak), 1)
            path.addLine(to: CGPoint(x: CGFloat(i) * stepX, y: size.height - frac * size.height))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        ctx.fill(path, with: .color(color.opacity(0.5)))
    }

    /// A thin luminance outline over the RGB fills — the overall tonal curve.
    private static func strokeLuma(_ ctx: GraphicsContext, _ size: CGSize, _ bins: [Int], _ peak: Int) {
        let n = bins.count
        guard n > 1, peak > 0 else { return }
        let stepX = size.width / CGFloat(n - 1)
        var path = Path()
        for (i, v) in bins.enumerated() {
            let frac = min(CGFloat(v) / CGFloat(peak), 1)
            let pt = CGPoint(x: CGFloat(i) * stepX, y: size.height - frac * size.height)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        ctx.stroke(path, with: .color(.white.opacity(0.7)), lineWidth: 1)
    }

 }
