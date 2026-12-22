import Foundation
import UIKit

// IconExtract — APK 图标补齐：adaptive-icon（mipmap-anydpi
// XML 前景/背景合成）、vector drawable 渲染、layer-list /
// inset / bitmap / shape、webp/png/jpg 位图。旧路径只取
// adaptive 前景位图：前景是 vector XML 时把 XML 字节当图
// 存下，UIImage 解不出，主页只剩绿色机器人占位（Mihon）。
// 这里统一产出可解码的 PNG（位图原样保留），解不出返回
// nil，绝不把 XML 当图标落盘。
enum IconExtract {
    /// Resolve one APK entry (bitmap or drawable XML) to
    /// image bytes. Depth-capped; cycles return nil.
    static func resolve(entry: String, apkURL: URL,
                        resources: Data,
                        read: (String) -> Data?,
                        depth: Int = 0) -> Data? {
        guard depth <= 6 else { return nil }
        let lower = entry.lowercased()
        if lower.hasSuffix(".png") || lower.hasSuffix(".webp")
            || lower.hasSuffix(".jpg")
            || lower.hasSuffix(".jpeg") {
            guard let data = read(entry),
                  UIImage(data: data) != nil else { return nil }
            return data
        }
        guard lower.hasSuffix(".xml"),
              let xml = read(entry) else { return nil }

        // Adaptive icon: background + foreground composited
        // (monochrome only when there is no foreground).
        let layers = ApkMetadata.adaptiveLayers(xml)
        if layers.isAdaptive {
            var bgImage: UIImage?
            var bgColor: UInt32? = layers.backgroundColor
            if let bg = layers.background {
                if let c = ApkMetadata.color(
                    for: bg, resources: resources) {
                    bgColor = c
                } else if let path = ApkMetadata.bitmap(
                    for: bg, resources: resources),
                          let data = resolve(
                            entry: path, apkURL: apkURL,
                            resources: resources, read: read,
                            depth: depth + 1) {
                    bgImage = UIImage(data: data)
                }
            }
            var fgImage: UIImage?
            for ref in [layers.foreground, layers.monochrome]
            where fgImage == nil {
                guard let ref,
                      let path = ApkMetadata.bitmap(
                        for: ref, resources: resources),
                      let data = resolve(
                        entry: path, apkURL: apkURL,
                        resources: resources, read: read,
                        depth: depth + 1) else { continue }
                fgImage = UIImage(data: data)
            }
            if bgImage == nil, bgColor == nil, fgImage == nil {
                return nil
            }
            return composite(background: bgImage,
                             backgroundColor: bgColor,
                             foreground: fgImage)
        }

        // Vector drawable: render the paths.
        if let vector = ApkMetadata.vectorDrawable(
            xml, resources: resources) {
            return render(vector)
        }

        // Shape with a solid colour (adaptive background).
        if let color = ApkMetadata.shapeColor(
            xml, resources: resources) {
            return composite(background: nil,
                             backgroundColor: color,
                             foreground: nil)
        }

        // Layer-list / inset / bitmap / selector: composite
        // every referenced drawable back to front.
        let refs = ApkMetadata.drawableRefs(xml)
        if !refs.isEmpty {
            var images: [UIImage] = []
            for ref in refs {
                if let c = ApkMetadata.color(
                    for: ref, resources: resources),
                   ApkMetadata.bitmap(
                    for: ref, resources: resources) == nil {
                    if let data = composite(
                        background: nil, backgroundColor: c,
                        foreground: nil),
                       let img = UIImage(data: data) {
                        images.append(img)
                    }
                    continue
                }
                guard let path = ApkMetadata.bitmap(
                    for: ref, resources: resources),
                      let data = resolve(
                        entry: path, apkURL: apkURL,
                        resources: resources, read: read,
                        depth: depth + 1),
                      let img = UIImage(data: data)
                else { continue }
                images.append(img)
            }
            guard let first = images.first else { return nil }
            var result = first
            for img in images.dropFirst() {
                guard let data = composite(
                    background: result, backgroundColor: nil,
                    foreground: img),
                      let merged = UIImage(data: data)
                else { continue }
                result = merged
            }
            return result.pngData()
        }
        return nil
    }

    /// 432x432 PNG: background full-bleed, foreground over
    /// it at the same extent (adaptive layers share the
    /// 108dp canvas; the mark sits in the safe zone).
    static func composite(background: UIImage?,
                          backgroundColor: UInt32?,
                          foreground: UIImage?) -> Data? {
        let side: CGFloat = 432
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = backgroundColor != nil
            || background != nil
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format)
        let image = renderer.image { ctx in
            if let backgroundColor {
                uiColor(backgroundColor).setFill()
                ctx.fill(CGRect(x: 0, y: 0,
                                width: side, height: side))
            }
            background?.draw(in: CGRect(
                x: 0, y: 0, width: side, height: side))
            foreground?.draw(in: CGRect(
                x: 0, y: 0, width: side, height: side))
        }
        return image.pngData()
    }

    static func uiColor(_ argb: UInt32,
                        alphaScale: Float = 1) -> UIColor {
        UIColor(
            red: CGFloat((argb >> 16) & 0xFF) / 255,
            green: CGFloat((argb >> 8) & 0xFF) / 255,
            blue: CGFloat(argb & 0xFF) / 255,
            alpha: CGFloat((argb >> 24) & 0xFF) / 255
                * CGFloat(max(0, min(1, alphaScale))))
    }

    /// Render a vector drawable at 432px on its long side.
    static func render(
        _ vector: ApkMetadata.VectorDrawable) -> Data? {
        let vw = CGFloat(vector.viewportWidth)
        let vh = CGFloat(vector.viewportHeight)
        guard vw > 0, vh > 0 else { return nil }
        let side: CGFloat = 432
        let scale = side / max(vw, vh)
        let size = CGSize(width: vw * scale, height: vh * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(
            size: size, format: format)
        var drew = false
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            cg.scaleBy(x: scale, y: scale)
            cg.setAlpha(CGFloat(vector.alpha))
            for path in vector.paths {
                guard let cgPath = PathData.parse(path.pathData)
                else { continue }
                cg.saveGState()
                // Group transform: translate * pivot-rotate-scale.
                cg.translateBy(
                    x: CGFloat(path.groupTranslateX),
                    y: CGFloat(path.groupTranslateY))
                cg.translateBy(
                    x: CGFloat(path.groupPivotX),
                    y: CGFloat(path.groupPivotY))
                if path.groupRotation != 0 {
                    cg.rotate(by: CGFloat(path.groupRotation)
                        * .pi / 180)
                }
                cg.scaleBy(x: CGFloat(path.groupScaleX),
                           y: CGFloat(path.groupScaleY))
                cg.translateBy(
                    x: -CGFloat(path.groupPivotX),
                    y: -CGFloat(path.groupPivotY))
                if let fill = path.fillColor {
                    cg.addPath(cgPath)
                    cg.setFillColor(uiColor(
                        fill, alphaScale: path.fillAlpha)
                        .cgColor)
                    cg.fillPath(using: path.fillType == 1
                        ? .evenOdd : .winding)
                    drew = true
                }
                if let stroke = path.strokeColor,
                   path.strokeWidth > 0 {
                    cg.addPath(cgPath)
                    cg.setStrokeColor(uiColor(
                        stroke, alphaScale: path.strokeAlpha)
                        .cgColor)
                    cg.setLineWidth(CGFloat(path.strokeWidth))
                    cg.setLineCap(path.strokeLineCap == 1
                        ? .round
                        : path.strokeLineCap == 2
                            ? .square : .butt)
                    cg.setLineJoin(path.strokeLineJoin == 1
                        ? .round
                        : path.strokeLineJoin == 2
                            ? .bevel : .miter)
                    cg.strokePath()
                    drew = true
                }
                cg.restoreGState()
            }
        }
        return drew ? image.pngData() : nil
    }
}

/// Android vector pathData (SVG path subset): M/L/H/V/C/S/
/// Q/T/A/Z, absolute and relative, implicit repeats.
enum PathData {
    static func parse(_ text: String) -> CGPath? {
        var tokens: [Token] = []
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch.isLetter {
                tokens.append(.cmd(ch))
                i = text.index(after: i)
            } else if ch.isNumber || ch == "-" || ch == "+"
                        || ch == "." {
                var j = i
                if text[j] == "-" || text[j] == "+" {
                    j = text.index(after: j)
                }
                var seenDot = false
                var seenExp = false
                while j < text.endIndex {
                    let c = text[j]
                    if c.isNumber {
                        j = text.index(after: j)
                    } else if c == ".", !seenDot, !seenExp {
                        seenDot = true
                        j = text.index(after: j)
                    } else if (c == "e" || c == "E"), !seenExp {
                        seenExp = true
                        j = text.index(after: j)
                        if j < text.endIndex,
                           text[j] == "-" || text[j] == "+" {
                            j = text.index(after: j)
                        }
                    } else { break }
                }
                guard let v = Double(text[i..<j]) else {
                    return nil
                }
                tokens.append(.num(CGFloat(v)))
                i = j
            } else {
                i = text.index(after: i)
            }
        }

        let path = CGMutablePath()
        var pos = CGPoint.zero
        var start = CGPoint.zero
        var lastCtrl: CGPoint?
        var lastCmd: Character = " "
        var idx = 0
        func nextNum() -> CGFloat? {
            guard idx < tokens.count,
                  case .num(let v) = tokens[idx] else {
                return nil
            }
            idx += 1
            return v
        }
        func hasNum() -> Bool {
            idx < tokens.count
                && { if case .num = tokens[idx] {
                    return true } else { return false } }()
        }
        var segments = 0
        while idx < tokens.count {
            var cmd: Character
            if case .cmd(let c) = tokens[idx] {
                cmd = c
                idx += 1
            } else if lastCmd == "M" {
                cmd = "L"
            } else if lastCmd == "m" {
                cmd = "l"
            } else if "LlHhVvCcSsQqTtAa".contains(lastCmd) {
                cmd = lastCmd
            } else {
                return segments > 0 ? path : nil
            }
            let rel = cmd.isLowercase
            func point() -> CGPoint? {
                guard let x = nextNum(), let y = nextNum()
                else { return nil }
                return rel
                    ? CGPoint(x: pos.x + x, y: pos.y + y)
                    : CGPoint(x: x, y: y)
            }
            switch Character(cmd.lowercased()) {
            case "m":
                guard let p = point() else { return nil }
                path.move(to: p)
                pos = p; start = p; lastCtrl = nil
            case "l":
                guard let p = point() else { return nil }
                path.addLine(to: p)
                pos = p; lastCtrl = nil
            case "h":
                guard let x = nextNum() else { return nil }
                pos = CGPoint(x: rel ? pos.x + x : x, y: pos.y)
                path.addLine(to: pos); lastCtrl = nil
            case "v":
                guard let y = nextNum() else { return nil }
                pos = CGPoint(x: pos.x, y: rel ? pos.y + y : y)
                path.addLine(to: pos); lastCtrl = nil
            case "c":
                guard let c1 = point(), let c2 = point(),
                      let p = point() else { return nil }
                path.addCurve(to: p, control1: c1, control2: c2)
                lastCtrl = c2; pos = p
            case "s":
                let c1 = lastCtrl.map {
                    CGPoint(x: 2 * pos.x - $0.x,
                            y: 2 * pos.y - $0.y)
                } ?? pos
                guard let c2 = point(), let p = point()
                else { return nil }
                path.addCurve(to: p, control1: c1, control2: c2)
                lastCtrl = c2; pos = p
            case "q":
                guard let c = point(), let p = point()
                else { return nil }
                path.addQuadCurve(to: p, control: c)
                lastCtrl = c; pos = p
            case "t":
                let c = lastCtrl.map {
                    CGPoint(x: 2 * pos.x - $0.x,
                            y: 2 * pos.y - $0.y)
                } ?? pos
                guard let p = point() else { return nil }
                path.addQuadCurve(to: p, control: c)
                lastCtrl = c; pos = p
            case "a":
                guard let rx = nextNum(), let ry = nextNum(),
                      let rot = nextNum(),
                      let large = nextNum(), let sweep = nextNum(),
                      let p = point() else { return nil }
                arc(path, from: pos, to: p, rx: abs(rx),
                    ry: abs(ry), rotation: rot,
                    largeArc: large != 0, sweep: sweep != 0)
                lastCtrl = nil; pos = p
            case "z":
                path.closeSubpath()
                pos = start; lastCtrl = nil
            default:
                return segments > 0 ? path : nil
            }
            lastCmd = cmd
            segments += 1
            if segments > 20000 { break }
            _ = hasNum
        }
        return segments > 0 ? path : nil
    }

    private enum Token {
        case cmd(Character)
        case num(CGFloat)
    }

    /// SVG endpoint arc to centre parametrisation, sampled.
    private static func arc(_ path: CGMutablePath,
                            from p0: CGPoint, to p1: CGPoint,
                            rx: CGFloat, ry: CGFloat,
                            rotation: CGFloat,
                            largeArc: Bool, sweep: Bool) {
        guard rx > 0, ry > 0, p0 != p1 else {
            path.addLine(to: p1)
            return
        }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy
        var rx2 = rx * rx, ry2 = ry * ry
        let lambda = x1 * x1 / rx2 + y1 * y1 / ry2
        var rX = rx, rY = ry
        if lambda > 1 {
            rX *= sqrt(lambda); rY *= sqrt(lambda)
            rx2 = rX * rX; ry2 = rY * rY
        }
        let num = rx2 * ry2 - rx2 * y1 * y1 - ry2 * x1 * x1
        let den = rx2 * y1 * y1 + ry2 * x1 * x1
        var co = den > 0 ? sqrt(max(0, num / den)) : 0
        if largeArc == sweep { co = -co }
        let cx1 = co * rX * y1 / rY
        let cy1 = -co * rY * x1 / rX
        let cx = cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat,
                   _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dot = ux * vx + uy * vy
            let len = sqrt((ux * ux + uy * uy)
                * (vx * vx + vy * vy))
            var a = acos(max(-1, min(1, dot / max(len, 1e-9))))
            if ux * vy - uy * vx < 0 { a = -a }
            return a
        }
        let theta = angle(1, 0, (x1 - cx1) / rX, (y1 - cy1) / rY)
        var delta = angle((x1 - cx1) / rX, (y1 - cy1) / rY,
                          (-x1 - cx1) / rX, (-y1 - cy1) / rY)
        if !sweep, delta > 0 { delta -= 2 * .pi }
        if sweep, delta < 0 { delta += 2 * .pi }
        let steps = max(4, Int(abs(delta) / (.pi / 24)))
        for s in 1...steps {
            let t = theta + delta * CGFloat(s) / CGFloat(steps)
            let ex = rX * cos(t), ey = rY * sin(t)
            path.addLine(to: CGPoint(
                x: cosPhi * ex - sinPhi * ey + cx,
                y: sinPhi * ex + cosPhi * ey + cy))
        }
    }
}
