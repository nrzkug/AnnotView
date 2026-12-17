import CoreGraphics
import Foundation

/// Generates Acrobat-, Preview-, and Chrome-compatible PDF `/AP` (`/N` Form XObject) appearance streams.
enum PDFAppearanceGenerator {
    struct Color: Sendable {
        let red, green, blue, opacity: Double

        init(red: Double, green: Double, blue: Double, opacity: Double = 1.0) {
            self.red = min(max(red, 0), 1)
            self.green = min(max(green, 0), 1)
            self.blue = min(max(blue, 0), 1)
            self.opacity = min(max(opacity, 0), 1)
        }

        init(_ color: Annotation.Color) {
            self.init(red: Double(color.red), green: Double(color.green), blue: Double(color.blue), opacity: Double(color.alpha))
        }
    }

    static func markupStream(subtype: String, quads: [PDFMarkupQuad], rect: CGRect, color: Color) -> PDFObject? {
        var cmds: [String] = ["q", "/GS0 gs"]
        switch subtype {
        case "Highlight":
            cmds.append("\(fmt(color.red)) \(fmt(color.green)) \(fmt(color.blue)) rg")
            for q in quads {
                cmds.append("\(fmt(q.topLeft.x)) \(fmt(q.topLeft.y)) m")
                cmds.append("\(fmt(q.topRight.x)) \(fmt(q.topRight.y)) l")
                cmds.append("\(fmt(q.bottomRight.x)) \(fmt(q.bottomRight.y)) l")
                cmds.append("\(fmt(q.bottomLeft.x)) \(fmt(q.bottomLeft.y)) l")
                cmds.append("h")
            }
            if !quads.isEmpty { cmds.append("f") }
            cmds.append("Q")
            return formXObject(body: cmds.joined(separator: "\n") + "\n", bbox: rectArray(rect), opacity: color.opacity, blendMode: "Multiply")

        case "Underline", "StrikeOut":
            cmds += ["1 w", "0 J", "\(fmt(color.red)) \(fmt(color.green)) \(fmt(color.blue)) RG"]
            for q in quads {
                let (start, end): (CGPoint, CGPoint)
                if subtype == "Underline" {
                    let lDx = q.topLeft.x - q.bottomLeft.x, lDy = q.topLeft.y - q.bottomLeft.y, lLen = hypot(lDx, lDy)
                    let rDx = q.topRight.x - q.bottomRight.x, rDy = q.topRight.y - q.bottomRight.y, rLen = hypot(rDx, rDy)
                    if lLen > 1 && rLen > 1 {
                        let inset = min(0.5, min(lLen, rLen) * 0.1)
                        start = CGPoint(x: q.bottomLeft.x + (lDx / lLen) * inset, y: q.bottomLeft.y + (lDy / lLen) * inset)
                        end = CGPoint(x: q.bottomRight.x + (rDx / rLen) * inset, y: q.bottomRight.y + (rDy / rLen) * inset)
                    } else {
                        (start, end) = (q.bottomLeft, q.bottomRight)
                    }
                } else {
                    start = PDFMarkupQuad.strikeoutPoint(bottom: q.bottomLeft, top: q.topLeft)
                    end = PDFMarkupQuad.strikeoutPoint(bottom: q.bottomRight, top: q.topRight)
                }
                cmds.append("\(fmt(start.x)) \(fmt(start.y)) m\n\(fmt(end.x)) \(fmt(end.y)) l\nS")
            }
            cmds.append("Q")
            return formXObject(body: cmds.joined(separator: "\n") + "\n", bbox: rectArray(rect), opacity: color.opacity)

        default:
            return nil
        }
    }

    static func noteStream(color: Color) -> PDFObject {
        let sr = max(0, color.red * 0.45), sg = max(0, color.green * 0.45), sb = max(0, color.blue * 0.45)
        let body = """
        q
        /GS0 gs
        \(fmt(color.red)) \(fmt(color.green)) \(fmt(color.blue)) rg
        \(fmt(sr)) \(fmt(sg)) \(fmt(sb)) RG
        1 w
        1 j
        1 J
        3.5 18 m
        16.5 18 l
        17.88 18 19 16.88 19 15.5 c
        19 7.5 l
        19 6.12 17.88 5 16.5 5 c
        9 5 l
        4.5 1.5 l
        5.5 5 l
        3.5 5 l
        2.12 5 1 6.12 1 7.5 c
        1 15.5 l
        1 16.88 2.12 18 3.5 18 c
        h
        B
        0.9 w
        4.5 13.5 m 15.5 13.5 l S
        4.5 10.75 m 15.5 10.75 l S
        4.5 8 m 11.5 8 l S
        Q
        """ + "\n"
        return formXObject(body: body, bbox: .array([.int(0), .int(0), .int(20), .int(20)]), opacity: color.opacity)
    }

    static func caretStream(color: Color) -> PDFObject {
        let r = fmt(color.red), g = fmt(color.green), b = fmt(color.blue)
        let glyph = """
        \(r) \(g) \(b) RG
        0.6007 w
        \(r) \(g) \(b) rg
        0 0 m
        3.8227 0 3.8227 3.0035 3.8227 6.007 c
        3.8227 3.0035 3.8227 0 7.6454 0 c
        h
        f
        S
        """
        let bbox: PDFObject = .array([.real(-0.30035), .real(-0.30035), .real(7.94575), .real(6.30735)])
        if color.opacity < 0.999 {
            return formXObject(body: "q\n/GS0 gs\n\(glyph)\nQ\n", bbox: bbox, opacity: color.opacity)
        }
        return formXObject(body: glyph + "\n", bbox: bbox, opacity: nil)
    }

    static func inkStream(strokes: [[CGPoint]], strokeWidth: CGFloat, rect: CGRect, color: Color) -> PDFObject? {
        let valid = strokes.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return nil }
        let width = max(0.5, Double(strokeWidth))
        var cmds: [String] = ["q", "/GS0 gs", "\(fmt(width)) w", "1 J", "1 j", "\(fmt(color.red)) \(fmt(color.green)) \(fmt(color.blue)) RG"]
        for stroke in valid {
            guard let first = stroke.first else { continue }
            cmds.append("\(fmt(first.x)) \(fmt(first.y)) m")
            if stroke.count == 1 {
                cmds.append("\(fmt(first.x + 0.01)) \(fmt(first.y)) l")
            } else {
                for p in stroke.dropFirst() { cmds.append("\(fmt(p.x)) \(fmt(p.y)) l") }
            }
            cmds.append("S")
        }
        cmds.append("Q")
        return formXObject(body: cmds.joined(separator: "\n") + "\n", bbox: rectArray(rect), opacity: color.opacity)
    }

    static func boundingRect(for quads: [PDFMarkupQuad]) -> CGRect {
        let pts = quads.flatMap(\.points)
        guard let first = pts.first else { return .zero }
        var minX = first.x, minY = first.y, maxX = first.x, maxY = first.y
        for p in pts.dropFirst() {
            minX = min(minX, p.x); minY = min(minY, p.y)
            maxX = max(maxX, p.x); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func formXObject(body: String, bbox: PDFObject, opacity: Double?, blendMode: String? = nil) -> PDFObject {
        let data = Data(body.utf8)
        var dict: [String: PDFObject] = [
            "Type": .name("XObject"), "Subtype": .name("Form"), "FormType": .int(1),
            "BBox": bbox, "Length": .int(Int64(data.count)),
        ]
        if let opacity {
            var gs: [String: PDFObject] = ["Type": .name("ExtGState"), "ca": .real(opacity), "CA": .real(opacity)]
            if let blendMode { gs["BM"] = .name(blendMode) }
            dict["Resources"] = .dict(["ExtGState": .dict(["GS0": .dict(gs)])])
        }
        return .stream(dict: dict, data: data)
    }

    private static func rectArray(_ r: CGRect) -> PDFObject {
        .array([.real(Double(r.minX)), .real(Double(r.minY)), .real(Double(r.maxX)), .real(Double(r.maxY))])
    }

    private static func fmt<T: BinaryFloatingPoint>(_ value: T) -> String {
        PDFSerializer.formatNumber(Double(value))
    }
}
