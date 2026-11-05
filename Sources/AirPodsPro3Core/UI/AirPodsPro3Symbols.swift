import SwiftUI

// MARK: - SF Symbols 7 Canonical Vector Definitions for AirPods Pro 3

public enum AirPodsPro3VectorPaths {
    // 1. `airpods.pro.gen3` (Combined Left + Right Headphones, viewBox: 82.281 x 61.783)
    public static let combinedViewBox = CGSize(width: 82.281, height: 61.783)

    public static let combinedPrimaryPath = """
    M 28.47 55.03 c 0 2.5 -1.63 3.78 -4.06 3.78 h -2.78 c -2.44 0 -4.1 -1.09 -4.1 -3.78 V 37.51 a 32 32 0 0 0 10.94 -3.23 Z \
    m 36.1 -17.52 v 17.52 c 0 2.69 -1.66 3.78 -4.1 3.78 h -2.78 c -2.44 0 -4.06 -1.28 -4.06 -3.78 V 34.28 a 32 32 0 0 0 10.93 3.23 \
    M 38.9 15.66 c 0 6.52 -4.93 12.97 -13.8 16.25 a 15 15 0 0 0 1.67 -7.28 c 0 -7 -6.5 -14.85 -15.06 -14.85 q -0.15 0 -0.3 0.02 C 16.05 4.86 21.59 2.97 26.09 3 c 7.2 0.06 12.82 5.38 12.82 12.66 \
    M 70.68 9.8 l -0.3 -0.02 c -8.57 0 -15.07 7.85 -15.07 14.85 c 0 2.9 0.6 5.34 1.67 7.28 c -8.86 -3.28 -13.8 -9.73 -13.8 -16.25 C 43.19 8.38 48.82 3.06 56 3 c 4.5 -0.03 10.04 1.86 14.68 6.8 \
    M 30.22 9.03 L 29 9.88 a 2.25 2.25 0 0 0 -0.47 3.25 c 0.66 1.03 2.1 1.21 3.19 0.46 l 1.19 -0.84 a 2.17 2.17 0 0 0 0.53 -3.12 c -0.78 -1.07 -2.13 -1.38 -3.22 -0.6 \
    m 18.44 0.6 a 2.17 2.17 0 0 0 0.53 3.12 l 1.19 0.84 c 1.09 0.75 2.53 0.57 3.18 -0.46 a 2.25 2.25 0 0 0 -0.47 -3.25 l -1.22 -0.85 c -1.09 -0.78 -2.43 -0.47 -3.21 0.6
    """

    public static let combinedSecondaryPath = """
    M 14.84 34.69 c 5.13 0 8.94 -3.25 8.94 -10.06 c 0 -5.47 -5.28 -11.82 -12.06 -11.82 c -5.38 0 -8.69 4.85 -8.69 9.5 c 0 6.28 5.5 12.38 11.81 12.38 \
    m -2.15 -6.4 c -2.19 0 -4.56 -3.2 -4.56 -5.26 c 0 -1.4 0.62 -1.84 1.4 -1.84 c 1.97 0 4.28 3.19 4.31 5.37 c 0.04 1.28 -0.34 1.72 -1.15 1.72 \
    m 54.56 6.4 c 6.31 0 11.81 -6.1 11.81 -12.38 c 0 -4.65 -3.31 -9.5 -8.69 -9.5 c -6.78 0 -12.06 6.35 -12.06 11.82 c 0 6.8 3.81 10.06 8.94 10.06 \
    m 2.16 -6.4 c -0.82 0 -1.2 -0.45 -1.16 -1.73 c 0.03 -2.18 2.34 -5.37 4.31 -5.37 c 0.78 0 1.4 0.44 1.4 1.84 c 0 2.06 -2.37 5.25 -4.55 5.25
    """

    // 2. `airpods.pro.gen3.left` (Left Earbud, viewBox: 42.094 x 61.783)
    public static let singleBudViewBox = CGSize(width: 42.094, height: 61.783)

    public static let leftPrimaryPath = """
    M 24.4 37.51 v 17.52 c 0 2.69 -1.65 3.78 -4.12 3.78 H 17.5 c -2.4 0 -4.06 -1.28 -4.06 -3.78 V 34.28 A 32 32 0 0 0 24.4 37.5 \
    m 6.12 -27.7 L 30.2 9.77 c -8.53 0 -15.07 7.85 -15.07 14.85 c 0 2.9 0.6 5.34 1.67 7.28 c -8.85 -3.28 -13.76 -9.73 -13.76 -16.25 C 3.03 8.38 8.66 3.06 15.81 3 c 4.53 -0.03 10.08 1.86 14.71 6.8 \
    M 8.47 9.62 A 2.17 2.17 0 0 0 9 12.75 l 1.19 0.84 c 1.1 0.75 2.53 0.57 3.22 -0.46 a 2.3 2.3 0 0 0 -0.5 -3.25 l -1.2 -0.85 c -1.12 -0.78 -2.46 -0.47 -3.24 0.6
    """

    public static let leftSecondaryPath = """
    M 27.06 34.69 c 6.32 0 11.85 -6.1 11.85 -12.38 c 0 -4.65 -3.32 -9.5 -8.72 -9.5 c -6.75 0 -12.07 6.35 -12.07 11.82 c 0 6.8 3.82 10.06 8.94 10.06 \
    m 2.19 -6.4 c -0.84 0 -1.22 -0.45 -1.19 -1.73 c 0.03 -2.18 2.35 -5.37 4.32 -5.37 c 0.78 0 1.4 0.44 1.4 1.84 c 0 2.06 -2.37 5.25 -4.53 5.25
    """

    // 3. `airpods.pro.gen3.right` (Right Earbud, viewBox: 42.094 x 61.783)
    public static let rightPrimaryPath = """
    M 28.47 55.03 c 0 2.5 -1.63 3.78 -4.06 3.78 h -2.78 c -2.44 0 -4.1 -1.09 -4.1 -3.78 V 37.51 a 32 32 0 0 0 10.94 -3.23 Z \
    M 38.9 15.66 c 0 6.52 -4.93 12.97 -13.8 16.25 a 15 15 0 0 0 1.67 -7.28 c 0 -7 -6.5 -14.85 -15.06 -14.85 q -0.15 0 -0.3 0.02 C 16.05 4.86 21.59 2.97 26.09 3 c 7.2 0.06 12.82 5.38 12.82 12.66 \
    m -8.7 -6.63 L 29 9.88 a 2.25 2.25 0 0 0 -0.47 3.25 c 0.66 1.03 2.1 1.21 3.19 0.46 l 1.19 -0.84 a 2.17 2.17 0 0 0 0.53 -3.12 c -0.78 -1.07 -2.13 -1.38 -3.22 -0.6
    """

    public static let rightSecondaryPath = """
    M 14.84 34.69 c 5.13 0 8.94 -3.25 8.94 -10.06 c 0 -5.47 -5.28 -11.82 -12.06 -11.82 c -5.38 0 -8.69 4.85 -8.69 9.5 c 0 6.28 5.5 12.38 11.81 12.38 \
    m -2.15 -6.4 c -2.19 0 -4.56 -3.2 -4.56 -5.26 c 0 -1.4 0.62 -1.84 1.4 -1.84 c 1.97 0 4.28 3.19 4.31 5.37 c 0.04 1.28 -0.34 1.72 -1.15 1.72
    """

    // 4. `airpods.pro.gen3.chargingcase.wireless.fill` (A3122 U2 Case without front LED dot cutout, viewBox: 70.938 x 54.531)
    public static let caseViewBox = CGSize(width: 70.938, height: 54.531)

    public static let caseFillPath = """
    M 18.94 54.5 H 51.8 c 12.78 0 18.94 -6.12 18.94 -18.84 V 20.8 H 51.41 a 3.6 3.6 0 0 1 -3.5 2.32 H 22.88 c -1.63 0 -3 -0.91 -3.5 -2.32 H 0 v 14.85 C 0 48.38 6.19 54.5 18.94 54.5 \
    M 0 17.97 h 19.31 c 0.5 -1.44 1.88 -2.31 3.5 -2.31 h 25.07 c 1.62 0 2.96 0.87 3.46 2.3 h 19.32 v -1 C 70.66 5.57 63.9 0 51.72 0 H 18.94 C 6.78 0 0 5.56 0 16.97 Z
    """
}

// MARK: - W3C SVG Path Parser to SwiftUI `Shape`

public struct SVGPathShape: Shape {
    public let svgPath: String
    public let viewBox: CGSize

    public init(svgPath: String, viewBox: CGSize) {
        self.svgPath = svgPath
        self.viewBox = viewBox
    }

    public func path(in rect: CGRect) -> Path {
        guard viewBox.width > 0, viewBox.height > 0 else { return Path() }
        let rawPath = Self.parseSVGPath(svgPath)
        let scale = min(rect.width / viewBox.width, rect.height / viewBox.height)
        let scaledW = viewBox.width * scale
        let scaledH = viewBox.height * scale
        let offsetX = rect.minX + (rect.width - scaledW) * 0.5
        let offsetY = rect.minY + (rect.height - scaledH) * 0.5

        var transform = CGAffineTransform(translationX: offsetX, y: offsetY)
            .scaledBy(x: scale, y: scale)
        if let cgPath = rawPath.cgPath.copy(using: &transform) {
            return Path(cgPath)
        }
        return rawPath
    }

    public static func parseSVGPath(_ d: String) -> Path {
        var path = Path()
        let tokens = tokenize(d)
        var idx = 0
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var activeCommand: Character = " "

        func nextFloat() -> CGFloat? {
            guard idx < tokens.count, let val = Double(tokens[idx]) else { return nil }
            idx += 1
            return CGFloat(val)
        }

        while idx < tokens.count {
            let token = tokens[idx]
            if token.count == 1, let first = token.first, first.isLetter {
                activeCommand = first
                idx += 1
            }

            switch activeCommand {
            case "M", "m":
                let isRel = (activeCommand == "m")
                guard let x = nextFloat(), let y = nextFloat() else { break }
                current = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                subpathStart = current
                path.move(to: current)
                activeCommand = isRel ? "l" : "L"

            case "L", "l":
                let isRel = (activeCommand == "l")
                guard let x = nextFloat(), let y = nextFloat() else { break }
                current = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: current)

            case "H", "h":
                let isRel = (activeCommand == "h")
                guard let x = nextFloat() else { break }
                current = CGPoint(x: isRel ? current.x + x : x, y: current.y)
                path.addLine(to: current)

            case "V", "v":
                let isRel = (activeCommand == "v")
                guard let y = nextFloat() else { break }
                current = CGPoint(x: current.x, y: isRel ? current.y + y : y)
                path.addLine(to: current)

            case "C", "c":
                let isRel = (activeCommand == "c")
                guard let x1 = nextFloat(), let y1 = nextFloat(),
                      let x2 = nextFloat(), let y2 = nextFloat(),
                      let x = nextFloat(), let y = nextFloat() else { break }
                let cp1 = isRel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let cp2 = isRel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: end, control1: cp1, control2: cp2)
                current = end

            case "Q", "q":
                let isRel = (activeCommand == "q")
                guard let x1 = nextFloat(), let y1 = nextFloat(),
                      let x = nextFloat(), let y = nextFloat() else { break }
                let cp = isRel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addQuadCurve(to: end, control: cp)
                current = end

            case "A", "a":
                let isRel = (activeCommand == "a")
                guard let rx = nextFloat(), let ry = nextFloat(),
                      let xAxisRot = nextFloat(),
                      let largeArcVal = nextFloat(),
                      let sweepVal = nextFloat(),
                      let x = nextFloat(), let y = nextFloat() else { break }
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                addSVGArc(
                    to: &path,
                    from: current,
                    to: end,
                    rx: rx,
                    ry: ry,
                    xAxisRotationDegrees: xAxisRot,
                    largeArcFlag: largeArcVal != 0,
                    sweepFlag: sweepVal != 0
                )
                current = end

            case "Z", "z":
                path.closeSubpath()
                current = subpathStart
                activeCommand = " "

            default:
                idx += 1
            }
        }

        return path
    }

    private static func tokenize(_ d: String) -> [String] {
        var tokens: [String] = []
        var numberBuffer = ""

        func flushNumber() {
            if !numberBuffer.isEmpty {
                tokens.append(numberBuffer)
                numberBuffer = ""
            }
        }

        for ch in d {
            if ch.isLetter && ch != "e" && ch != "E" {
                flushNumber()
                tokens.append(String(ch))
            } else if ch == "," || ch.isWhitespace {
                flushNumber()
            } else if ch == "-" {
                if !numberBuffer.isEmpty && !numberBuffer.hasSuffix("e") && !numberBuffer.hasSuffix("E") {
                    flushNumber()
                }
                numberBuffer.append(ch)
            } else {
                numberBuffer.append(ch)
            }
        }
        flushNumber()
        return tokens
    }

    /// Converts an SVG elliptical arc `(rx, ry, phi, fa, fs)` to cubic Bézier segments per W3C SVG 1.1 F.6.5.
    private static func addSVGArc(
        to path: inout Path,
        from p1: CGPoint,
        to p2: CGPoint,
        rx rawRx: CGFloat,
        ry rawRy: CGFloat,
        xAxisRotationDegrees: CGFloat,
        largeArcFlag: Bool,
        sweepFlag: Bool
    ) {
        if p1 == p2 { return }
        var rx = abs(rawRx)
        var ry = abs(rawRy)
        if rx == 0 || ry == 0 {
            path.addLine(to: p2)
            return
        }

        let phi = xAxisRotationDegrees * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        let dx2 = (p1.x - p2.x) / 2.0
        let dy2 = (p1.y - p2.y) / 2.0
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        let rxSq = rx * rx
        let rySq = ry * ry
        let x1pSq = x1p * x1p
        let y1pSq = y1p * y1p

        let radiiCheck = x1pSq / rxSq + y1pSq / rySq
        if radiiCheck > 1.0 {
            let scale = sqrt(radiiCheck)
            rx *= scale
            ry *= scale
        }

        let rx2 = rx * rx
        let ry2 = ry * ry
        let num = max(0.0, rx2 * ry2 - rx2 * y1pSq - ry2 * x1pSq)
        let den = rx2 * y1pSq + ry2 * x1pSq
        let sign: CGFloat = (largeArcFlag == sweepFlag) ? -1.0 : 1.0
        let coef = den > 0 ? sign * sqrt(num / den) : 0.0

        let cxp = coef * ((rx * y1p) / ry)
        let cyp = coef * (-(ry * x1p) / rx)

        let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) / 2.0
        let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) / 2.0

        func angleBetween(_ u: CGPoint, _ v: CGPoint) -> CGFloat {
            let dot = u.x * v.x + u.y * v.y
            let len = sqrt((u.x * u.x + u.y * u.y) * (v.x * v.x + v.y * v.y))
            guard len > 0 else { return 0 }
            let clamped = max(-1.0, min(1.0, dot / len))
            let angle = acos(clamped)
            return (u.x * v.y - u.y * v.x) < 0 ? -angle : angle
        }

        let u = CGPoint(x: (x1p - cxp) / rx, y: (y1p - cyp) / ry)
        let v = CGPoint(x: (-x1p - cxp) / rx, y: (-y1p - cyp) / ry)

        let theta1 = angleBetween(CGPoint(x: 1, y: 0), u)
        var dTheta = angleBetween(u, v)

        if !sweepFlag && dTheta > 0 {
            dTheta -= 2.0 * .pi
        } else if sweepFlag && dTheta < 0 {
            dTheta += 2.0 * .pi
        }

        let segments = max(1, Int(ceil(abs(dTheta) / (.pi / 2.0))))
        let delta = dTheta / CGFloat(segments)
        let alpha = (4.0 / 3.0) * tan(delta / 4.0)

        var currentTheta = theta1
        for _ in 0..<segments {
            let nextTheta = currentTheta + delta
            let cosT1 = cos(currentTheta)
            let sinT1 = sin(currentTheta)
            let cosT2 = cos(nextTheta)
            let sinT2 = sin(nextTheta)

            let ep1 = CGPoint(x: rx * (cosT1 - alpha * sinT1), y: ry * (sinT1 + alpha * cosT1))
            let ep2 = CGPoint(x: rx * (cosT2 + alpha * sinT2), y: ry * (sinT2 - alpha * cosT2))
            let ep  = CGPoint(x: rx * cosT2, y: ry * sinT2)

            let cp1 = CGPoint(
                x: cosPhi * ep1.x - sinPhi * ep1.y + cx,
                y: sinPhi * ep1.x + cosPhi * ep1.y + cy
            )
            let cp2 = CGPoint(
                x: cosPhi * ep2.x - sinPhi * ep2.y + cx,
                y: sinPhi * ep2.x + cosPhi * ep2.y + cy
            )
            let endPt = CGPoint(
                x: cosPhi * ep.x - sinPhi * ep.y + cx,
                y: sinPhi * ep.x + cosPhi * ep.y + cy
            )

            path.addCurve(to: endPt, control1: cp1, control2: cp2)
            currentTheta = nextTheta
        }
    }
}

// MARK: - SwiftUI Hierarchical Views for AirPods Pro 3 Glyphs

public struct AirPodsPro3CombinedSymbolView: View {
    public var primaryColor: Color = .primary
    public init(primaryColor: Color = .primary) {
        self.primaryColor = primaryColor
    }

    public var body: some View {
        ZStack {
            SVGPathShape(
                svgPath: AirPodsPro3VectorPaths.combinedPrimaryPath,
                viewBox: AirPodsPro3VectorPaths.combinedViewBox
            )
            .fill(primaryColor.opacity(0.88), style: FillStyle(eoFill: false))

            SVGPathShape(
                svgPath: AirPodsPro3VectorPaths.combinedSecondaryPath,
                viewBox: AirPodsPro3VectorPaths.combinedViewBox
            )
            .fill(primaryColor.opacity(0.45), style: FillStyle(eoFill: true))
        }
        .aspectRatio(AirPodsPro3VectorPaths.combinedViewBox, contentMode: .fit)
    }
}

public struct AirPodsPro3LeftSymbolView: View {
    public var primaryColor: Color = .primary
    public init(primaryColor: Color = .primary) {
        self.primaryColor = primaryColor
    }

    public var body: some View {
        ZStack {
            SVGPathShape(
                svgPath: AirPodsPro3VectorPaths.leftPrimaryPath,
                viewBox: AirPodsPro3VectorPaths.singleBudViewBox
            )
            .fill(primaryColor.opacity(0.88), style: FillStyle(eoFill: false))

            SVGPathShape(
                svgPath: AirPodsPro3VectorPaths.leftSecondaryPath,
                viewBox: AirPodsPro3VectorPaths.singleBudViewBox
            )
            .fill(primaryColor.opacity(0.45), style: FillStyle(eoFill: true))
        }
        .aspectRatio(AirPodsPro3VectorPaths.singleBudViewBox, contentMode: .fit)
    }
}

public struct AirPodsPro3RightSymbolView: View {
    public var primaryColor: Color = .primary
    public init(primaryColor: Color = .primary) {
        self.primaryColor = primaryColor
    }

    public var body: some View {
        ZStack {
            SVGPathShape(
                svgPath: AirPodsPro3VectorPaths.rightPrimaryPath,
                viewBox: AirPodsPro3VectorPaths.singleBudViewBox
            )
            .fill(primaryColor.opacity(0.88), style: FillStyle(eoFill: false))

            SVGPathShape(
                svgPath: AirPodsPro3VectorPaths.rightSecondaryPath,
                viewBox: AirPodsPro3VectorPaths.singleBudViewBox
            )
            .fill(primaryColor.opacity(0.45), style: FillStyle(eoFill: true))
        }
        .aspectRatio(AirPodsPro3VectorPaths.singleBudViewBox, contentMode: .fit)
    }
}

public struct AirPodsPro3CaseFillSymbolView: View {
    public var primaryColor: Color = .primary
    public init(primaryColor: Color = .primary) {
        self.primaryColor = primaryColor
    }

    public var body: some View {
        SVGPathShape(
            svgPath: AirPodsPro3VectorPaths.caseFillPath,
            viewBox: AirPodsPro3VectorPaths.caseViewBox
        )
        .fill(primaryColor.opacity(0.88))
        .aspectRatio(AirPodsPro3VectorPaths.caseViewBox, contentMode: .fit)
    }
}
