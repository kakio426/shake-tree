import AppKit

/// 메뉴바용 슬라임 아이콘. 아래가 웅덩이처럼 녹아 퍼진 젤리 덩어리이고, 얼굴이
/// 잠들지 않기 상태를 알려준다: 평소엔 눈을 감고(Mac이 잠들 수 있음), 잠들지 않기를
/// 켜면 눈을 동그랗게 뜬다. 한 가지 색으로 칠하고 눈은 몸통에 구멍을 뚫어(even-odd)
/// 그리므로, 템플릿 이미지처럼 라이트/다크 메뉴바와 경고색 모두에 그대로 쓰인다.
enum SlimeIcon {
    enum Face: Equatable { case sleeping, awake }

    static let canvas = NSSize(width: 22, height: 20)
    /// 몸통을 이만큼 올려 메뉴바 가운데에 오게 한다(아래 2pt에서 시작하면 낮아 보인다).
    /// 가장 많이 늘어날 때(세로 약 +15%)도 위쪽 캔버스 안에 들어온다.
    private static let lift: CGFloat = 1.5
    /// 출렁일 때 고정되는 점: 바닥 가운데.
    static let anchor = CGPoint(x: 11, y: 2 + lift)

    static func path(face: Face) -> CGPath {
        let path = CGMutablePath()
        // 모든 이음매의 접선을 맞춰 어깨나 바닥에 꺾임이 없다.
        path.move(to: CGPoint(x: 0.8, y: 2.0))
        path.addLine(to: CGPoint(x: 21.2, y: 2.0))
        path.addCurve(to: CGPoint(x: 19.0, y: 4.9),
                      control1: CGPoint(x: 20.0, y: 2.2), control2: CGPoint(x: 19.0, y: 3.2))
        path.addCurve(to: CGPoint(x: 11.0, y: 14.6),
                      control1: CGPoint(x: 19.0, y: 10.6), control2: CGPoint(x: 15.6, y: 14.6))
        path.addCurve(to: CGPoint(x: 3.0, y: 4.9),
                      control1: CGPoint(x: 6.4, y: 14.6), control2: CGPoint(x: 3.0, y: 10.6))
        path.addCurve(to: CGPoint(x: 0.8, y: 2.0),
                      control1: CGPoint(x: 3.0, y: 3.2), control2: CGPoint(x: 2.0, y: 2.2))
        path.closeSubpath()
        for eyeX: CGFloat in [8.0, 14.0] {
            switch face {
            case .awake:
                path.addEllipse(in: CGRect(x: eyeX - 1.15, y: 8.0 - 1.65, width: 2.3, height: 3.3))
            case .sleeping:
                addClosedEye(to: path, centerX: eyeX, y: 8.3)
            }
        }
        var raise = CGAffineTransform(translationX: 0, y: lift)
        return path.copy(using: &raise) ?? path
    }

    /// 감은 눈 "︶": 아래로 휜 얇은 띠.
    private static func addClosedEye(to path: CGMutablePath, centerX x: CGFloat, y: CGFloat) {
        let half: CGFloat = 1.6, depth: CGFloat = 1.5, thickness: CGFloat = 1.15
        path.move(to: CGPoint(x: x - half, y: y))
        path.addCurve(to: CGPoint(x: x + half, y: y),
                      control1: CGPoint(x: x - half / 2, y: y - depth),
                      control2: CGPoint(x: x + half / 2, y: y - depth))
        path.addLine(to: CGPoint(x: x + half - 0.3, y: y + thickness * 0.7))
        path.addCurve(to: CGPoint(x: x - half + 0.3, y: y + thickness * 0.7),
                      control1: CGPoint(x: x + half / 2, y: y - depth + thickness),
                      control2: CGPoint(x: x - half / 2, y: y - depth + thickness))
        path.closeSubpath()
    }

    // MARK: 디자인 확인용 PNG (SHAKETREE_DUMP, SHAKETREE_DUMP_WARNING)

    /// 평소·잠들지 않기 얼굴과 출렁임 단계를 프레임으로 저장한다.
    static func dump(to dir: String) {
        let dirURL = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        writePNG(face: .sleeping, to: dirURL.appendingPathComponent("sleeping.png"))
        writePNG(face: .awake, to: dirURL.appendingPathComponent("awake.png"))
        for (index, squash) in [-0.12, -0.05, 0, 0.05, 0.12].enumerated() {
            writePNG(face: .awake, squash: squash, to: dirURL.appendingPathComponent("squash\(index).png"))
        }
        print("wrote slime faces + squash frames to \(dir)")
    }

    static func dumpWarningColors(to dir: String) {
        let dirURL = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        for (name, color) in [("normal", nil), ("warning", NSColor.systemOrange), ("critical", .systemRed)] {
            writePNG(face: .sleeping, tint: color, to: dirURL.appendingPathComponent("\(name).png"))
        }
        print("wrote warning color previews to \(dir)")
    }

    /// squash > 0: 납작하고 넓게, < 0: 길쭉하게 (애니메이터와 같은 공식).
    private static func writePNG(face: Face, squash: CGFloat = 0, tint: NSColor? = nil, to url: URL) {
        let scale: CGFloat = 14
        guard let context = CGContext(
            data: nil, width: Int(canvas.width * scale), height: Int(canvas.height * scale),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: canvas.width * scale, height: canvas.height * scale))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: anchor.x, y: anchor.y)
        context.scaleBy(x: 1 + squash * 0.8, y: 1 - squash)
        context.translateBy(x: -anchor.x, y: -anchor.y)
        context.addPath(path(face: face))
        context.setFillColor((tint ?? .black).cgColor)
        context.fillPath(using: .evenOdd)
        guard let image = context.makeImage() else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
    }
}
