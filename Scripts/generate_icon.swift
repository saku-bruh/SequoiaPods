import AppKit
import CoreImage
import Foundation
import SwiftUI

private struct RayWedge: Shape {
    let apex: CGPoint
    let p1: CGPoint
    let p2: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: apex)
        path.addLine(to: p1)
        path.addLine(to: p2)
        path.closeSubpath()
        return path
    }
}

struct SequoiaSunbeamsBackground: View {
    var body: some View {
        let w: CGFloat = 896
        let h: CGFloat = 896
        let apex = CGPoint(x: w * 0.50, y: -40)

        ZStack {
            // Base Cobalt / Indigo Fill
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.30, blue: 0.80),
                    Color(red: 0.14, green: 0.06, blue: 0.48)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            // 1. Upper-Left Cyan/Teal Ray
            RayWedge(apex: apex, p1: CGPoint(x: -200, y: 120), p2: CGPoint(x: -200, y: 380))
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.42, green: 0.78, blue: 0.68),
                            Color(red: 0.11, green: 0.56, blue: 0.78)
                        ],
                        startPoint: .topTrailing,
                        endPoint: .bottomLeading
                    )
                )

            // 2. Left Deep Indigo / Violet Fan
            RayWedge(apex: apex, p1: CGPoint(x: -200, y: 360), p2: CGPoint(x: 410, y: h + 120))
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.12, green: 0.36, blue: 0.82),
                            Color(red: 0.21, green: 0.07, blue: 0.58),
                            Color(red: 0.10, green: 0.03, blue: 0.38)
                        ],
                        startPoint: .top,
                        endPoint: .bottomLeading
                    )
                )

            // 3. Center Electric Cerulean Ray
            RayWedge(apex: apex, p1: CGPoint(x: 370, y: h + 120), p2: CGPoint(x: 540, y: h + 120))
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.36, green: 0.74, blue: 0.72),
                            Color(red: 0.06, green: 0.44, blue: 0.86),
                            Color(red: 0.08, green: 0.30, blue: 0.80)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            // 4. Center-Right Mint / Aqua / Turquoise Sunbeam
            RayWedge(apex: apex, p1: CGPoint(x: 510, y: h + 120), p2: CGPoint(x: 940, y: h + 120))
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.64, green: 0.85, blue: 0.55),
                            Color(red: 0.34, green: 0.76, blue: 0.67),
                            Color(red: 0.15, green: 0.65, blue: 0.75)
                        ],
                        startPoint: .top,
                        endPoint: .bottomTrailing
                    )
                )

            // 5. Right Deep Indigo / Royal Blue Wedge
            RayWedge(apex: apex, p1: CGPoint(x: 880, y: h + 120), p2: CGPoint(x: w + 300, y: 260))
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.34, blue: 0.80),
                            Color(red: 0.20, green: 0.07, blue: 0.58)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            // 6. Top Apex Warm Lime/Cyan Sunburst Glow
            RadialGradient(
                colors: [
                    Color(red: 0.68, green: 0.88, blue: 0.56).opacity(0.92),
                    Color(red: 0.25, green: 0.72, blue: 0.74).opacity(0.45),
                    Color.clear
                ],
                center: UnitPoint(x: 0.52, y: 0.02),
                startRadius: 10,
                endRadius: 380
            )
        }
        .frame(width: w, height: h)
        .blur(radius: 26)
    }
}

struct SequoiaAppIconView: View {
    var body: some View {
        ZStack {
            ZStack {
                SequoiaSunbeamsBackground()

                // Large AirPods Pro 3 (`airpods.pro.gen3`) Vector Glyph (No Semi-Transparent Circle)
                AirPodsPro3CombinedSymbolView(primaryColor: .white)
                    .frame(width: 670, height: 502)
                    .shadow(color: .black.opacity(0.32), radius: 22, x: 0, y: 12)
            }
            .frame(width: 896, height: 896)
            .clipShape(RoundedRectangle(cornerRadius: 200, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 200, style: .continuous)
                    .stroke(Color.white.opacity(0.24), lineWidth: 4)
            )
            .shadow(color: .black.opacity(0.30), radius: 24, x: 0, y: 12)
        }
        .frame(width: 1024, height: 1024)
    }
}

@MainActor
func generateIconset(outputDir: String) throws {
    let fm = FileManager.default
    try? fm.removeItem(atPath: outputDir)
    try fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

    let renderer = ImageRenderer(content: SequoiaAppIconView())
    renderer.scale = 1.0
    guard let masterCG = renderer.cgImage else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to render master icon"])
    }

    let specs: [(String, Int)] = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024)
    ]

    for (filename, px) in specs {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: masterCG, size: NSSize(width: px, height: px))
            .draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()

        if let pngData = rep.representation(using: .png, properties: [:]) {
            let fileURL = URL(fileURLWithPath: outputDir).appendingPathComponent(filename)
            try pngData.write(to: fileURL)
        }
    }
}

@main
struct IconGenMain {
    static func main() throws {
        let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "dist/AppIcon.iconset"
        try MainActor.assumeIsolated {
            try generateIconset(outputDir: outDir)
        }
    }
}
