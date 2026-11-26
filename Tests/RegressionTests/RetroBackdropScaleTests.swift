import AppKit
import SwiftUI
import TicToolsTheme

// Issue #118: the Retro backdrop's wash, cool-wash and vignette radii were
// fixed (420 / 380 / 560pt), so the 340x212 popover sat inside the accent wash
// and the vignette never started (darkest 18,10,26 against the #06050B floor;
// "super purple" next to the other apps). They now scale with the surface
// below 660x330; at or above it the backdrop is the shipped one, pixel for
// pixel. Offscreen renders of synthetic views only (macOS: SwiftUI).

@MainActor private var backdropFailures: [String] = []
@MainActor private var backdropChecks = 0

@MainActor private func backdropCheck(_ condition: Bool, _ name: String) {
    backdropChecks += 1
    if !condition { backdropFailures.append(name) }
}

private let backdropBrands: [TicToolsBrand] = [.visualizer, .voiceHub, .snippetBar, .servicesHub]
private let backdropSmallSizes = [CGSize(width: 340, height: 212), CGSize(width: 320, height: 360),
                                  CGSize(width: 320, height: 512)]
private let backdropLargeSizes = [CGSize(width: 660, height: 330), CGSize(width: 660, height: 335),
                                  CGSize(width: 660, height: 420), CGSize(width: 900, height: 600),
                                  CGSize(width: 1280, height: 800)]

@MainActor
func runRetroBackdropScaleTests() {
    runRetroBackdropScaleChecks()
    guard backdropFailures.isEmpty else {
        for failure in backdropFailures { fputs("FAIL: Retro backdrop scale: \(failure)\n", stderr) }
        exit(1)
    }
    print("Retro backdrop scale checks passed (\(backdropChecks) checks)")
}

@MainActor
private func runRetroBackdropScaleChecks() {
    let floor = RetroTitlePixels.floor
    func label(_ brand: TicToolsBrand, _ size: CGSize) -> String {
        "\(brand.id) \(Int(size.width))x\(Int(size.height))"
    }

    // The factor: the smaller side against 660x330, never above 1.
    backdropCheck(CRTBackdropView.radiusReferenceSize == CGSize(width: 660, height: 330), "reference size is 660x330")
    let popover = CRTBackdropView.radiusScale(for: CGSize(width: 340, height: 212))
    backdropCheck(abs(popover - 340 / 660) < 1e-12, "340x212 scales by width")
    backdropCheck(abs(420 * popover - 216.36) < 0.01 && abs(380 * popover - 195.76) < 0.01
                  && abs(560 * popover - 288.48) < 0.01, "the radii the diagnosis measured")
    backdropCheck(abs(CRTBackdropView.radiusScale(for: CGSize(width: 900, height: 165)) - 0.5) < 1e-12,
                  "900x165 scales by height")
    for size in backdropLargeSizes {
        backdropCheck(CRTBackdropView.radiusScale(for: size) == 1, "\(size) keeps the full radii")
    }
    for size in [CGSize.zero, CGSize(width: 0, height: 200), CGSize(width: CGFloat.infinity, height: 400),
                 CGSize(width: CGFloat.nan, height: 400)] {
        backdropCheck(CRTBackdropView.radiusScale(for: size) == 1, "\(size) is not a measured surface")
    }

    for brand in backdropBrands {
        // Small Retro surfaces reach the floor like large ones do.
        let large = backdropDarkest(backdropRender(CRTBackdropView(brand: brand), CGSize(width: 660, height: 335)))
        for size in backdropSmallSizes {
            let dark = backdropDarkest(backdropRender(CRTBackdropView(brand: brand), size))
            backdropCheck(dark.r <= Double(floor.r) + 4 && dark.g <= Double(floor.g) + 4 && dark.b <= Double(floor.b) + 4,
                          "\(label(brand, size)) darkest \(dark) reaches the floor")
            backdropCheck(abs(dark.luma - large.luma) <= 4,
                          "\(label(brand, size)) darkest \(dark) as deep as 660x335 \(large)")
        }
        // Large Retro surfaces are exactly the shipped backdrop.
        for size in backdropLargeSizes {
            backdropCheck(backdropRender(CRTBackdropView(brand: brand), size).bytes
                          == backdropRender(FixedRadiiBackdrop(brand: brand), size).bytes,
                          "\(label(brand, size)) is pixel-identical to the fixed radii")
        }
        // The whole Retro root on the small popover is dark too.
        let root = Color.clear.frame(width: 340, height: 212)
            .themeRoot(brand: brand, theme: .retro, allowsSweep: false)
        let rootDark = backdropDarkest(backdropRender(root, CGSize(width: 340, height: 212)))
        backdropCheck(rootDark.b <= Double(floor.b) + 4, "\(brand.id) Retro root on 340x212 darkest \(rootDark)")
    }
    let small = CGSize(width: 340, height: 212)
    backdropCheck(backdropRender(CRTBackdropView(brand: .visualizer), small).bytes
                  != backdropRender(FixedRadiiBackdrop(brand: .visualizer), small).bytes,
                  "below 660x330 the radii shrink")

    // Standard draws nothing at any size.
    func sample(_ size: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sessions").font(.headline)
            Text("Body copy in the system font.")
            Rectangle().fill(Color.accentColor).frame(width: 60, height: 8)
        }
        .padding(12)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
    for size in backdropSmallSizes + backdropLargeSizes {
        let bare = backdropRender(sample(size), size, darkScheme: false).bytes
        for brand in backdropBrands {
            backdropCheck(bare == backdropRender(sample(size).themeRoot(brand: brand, theme: .standard), size,
                                                 darkScheme: false).bytes,
                          "Standard \(label(brand, size)) is pixel-identical")
        }
    }
}

private struct BackdropBitmap { let width: Int; let height: Int; let bytes: [UInt8] }

private struct BackdropDarkest: CustomStringConvertible {
    let r: Double, g: Double, b: Double
    var luma: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
    var description: String { String(format: "%.1f,%.1f,%.1f", r, g, b) }
}

/// An offscreen sRGB render at 2x.
@MainActor
private func backdropRender<V: View>(_ view: V, _ size: CGSize, darkScheme: Bool = true) -> BackdropBitmap {
    let framed = view.frame(width: size.width, height: size.height)
        .environment(\.colorScheme, darkScheme ? .dark : .light)
    let renderer = ImageRenderer(content: framed)
    renderer.scale = 2
    renderer.colorMode = .nonLinear
    guard let image = renderer.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
        fputs("FAIL: Retro backdrop scale: no render at \(size)\n", stderr)
        exit(1)
    }
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return BackdropBitmap(width: width, height: height, bytes: bytes)
}

/// The darkest 8x8-pixel average on a 4-pixel grid, keeping off the outer 4pt
/// rim (the diagnosis probe's measure; a single grid line never decides it).
private func backdropDarkest(_ image: BackdropBitmap) -> BackdropDarkest {
    var best = BackdropDarkest(r: .infinity, g: .infinity, b: .infinity)
    for y in stride(from: 8, to: image.height - 16, by: 4) {
        for x in stride(from: 8, to: image.width - 16, by: 4) {
            var sums = [0, 0, 0]
            for dy in 0..<8 {
                for dx in 0..<8 {
                    let i = ((y + dy) * image.width + x + dx) * 4
                    for c in 0..<3 { sums[c] += Int(image.bytes[i + c]) }
                }
            }
            let area = BackdropDarkest(r: Double(sums[0]) / 64, g: Double(sums[1]) / 64, b: Double(sums[2]) / 64)
            if area.luma < best.luma { best = area }
        }
    }
    return best
}

/// The backdrop before #118, value for value: the same layers with the fixed
/// radii. The reference large surfaces must still match exactly.
private struct FixedRadiiBackdrop: View {
    let brand: TicToolsBrand

    var body: some View {
        let style = brand.backdrop
        ZStack {
            CRTPalette.floor
            RadialGradient(colors: [brand.accentColor.opacity(style.washOpacity), .clear],
                           center: style.washCenter, startRadius: 0, endRadius: style.washRadius)
            if style.coolWashOpacity > 0 {
                RadialGradient(colors: [CRTPalette.teal.opacity(style.coolWashOpacity), .clear],
                               center: UnitPoint(x: 1.0, y: 1.08), startRadius: 0, endRadius: 380)
            }
            Canvas(opaque: false, rendersAsynchronously: true) { context, size in
                let step: CGFloat = 24
                var grid = Path()
                var x: CGFloat = 0
                while x <= size.width {
                    grid.addRect(CGRect(x: x, y: 0, width: 1, height: size.height))
                    x += step
                }
                var y: CGFloat = 0
                while y <= size.height {
                    grid.addRect(CGRect(x: 0, y: y, width: size.width, height: 1))
                    y += step
                }
                context.fill(grid, with: .color(style.grid.color.opacity(style.gridOpacity)))
            }
            RadialGradient(colors: [.clear, .clear, Color.black.opacity(style.vignetteOpacity)],
                           center: .center, startRadius: 0, endRadius: style.vignetteRadius)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
