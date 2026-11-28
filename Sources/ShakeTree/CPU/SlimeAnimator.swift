import AppKit
import QuartzCore

/// 메뉴바 버튼의 클릭 영역과 분리된 아이콘 전용 뷰. 레이어 애니메이션은
/// WindowServer가 처리하므로 앱 메인 스레드를 프레임마다 깨우지 않는다.
@MainActor
private final class SlimeIconView: NSView {
    var onAppearanceChange: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

/// CPU 사용률에 따라 출렁임의 세기·속도를 바꾸는 메뉴바 슬라임.
///
/// 바닥 가운데를 축으로 납작해졌다(옆으로 퍼짐) 늘어났다를 반복한다. 숫자 transform만
/// Core Animation에 넘기므로 앱 코드는 CPU 구간, 색, 잠들지 않기 상태가 바뀔 때만
/// 실행된다. 잠들지 않기 상태는 얼굴로 보여준다: 감은 눈 ↔ 뜬 눈.
@MainActor
final class SlimeAnimator {
    private let iconView: SlimeIconView
    private let bodyLayer = CAShapeLayer()
    private var cpuBucket = 0
    private var awake = false
    private var warningLevel: UsageLevel = .normal
    private var suspended = false
    private var stopped = false
    private var frameRate: Float = 12

    func configure(enabled: Bool, frameRate: Float) {
        let changed = self.frameRate != frameRate
        self.frameRate = frameRate
        setSuspended(!enabled)
        if changed && !suspended { installCurrentAnimation() }
    }

    private static let bucketCount = 10
    private static let sampleCount = 24
    private static let squashAnimationKey = "ShakeTree.slime-squash"

    init(button: NSStatusBarButton) {
        // 투명 이미지는 status item의 폭만 잡는다. 실제 슬라임은 독립 레이어가 그린다.
        let placeholder = NSImage(size: SlimeIcon.canvas)
        placeholder.isTemplate = true
        button.image = placeholder
        button.imagePosition = .imageOnly

        let iconView = SlimeIconView(frame: NSRect(origin: .zero, size: SlimeIcon.canvas))
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.wantsLayer = true
        self.iconView = iconView

        button.addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: SlimeIcon.canvas.width),
            iconView.heightAnchor.constraint(equalToConstant: SlimeIcon.canvas.height),
            iconView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])

        configureLayers()
        iconView.onAppearanceChange = { [weak self] in self?.applyState() }
        applyState()
    }

    func update(cpuUsage: Double) {
        let clamped = min(max(cpuUsage, 0), 1)
        let rawBucket = sqrt(clamped) * Double(Self.bucketCount)
        let nextBucket = min(max(Int(rawBucket.rounded()), 0), Self.bucketCount)
        guard nextBucket != cpuBucket else { return }

        // 경계 근처의 작은 샘플 노이즈가 0.5초마다 애니메이션을 재시작하지 않게 한다.
        guard abs(rawBucket - Double(cpuBucket)) >= 0.75 else { return }
        cpuBucket = nextBucket
        applyState()
    }

    /// 잠들지 않기 활성 여부 — 슬라임이 눈을 뜬다.
    func setAwake(_ value: Bool) {
        guard awake != value else { return }
        awake = value
        applyState()
    }

    func setWarningLevel(_ level: UsageLevel) {
        guard warningLevel != level else { return }
        warningLevel = level
        applyState()
    }

    func setSuspended(_ value: Bool) {
        guard suspended != value, !stopped else { return }
        suspended = value
        value ? removeAnimationsAndReset() : installCurrentAnimation()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        removeAnimationsAndReset()
        iconView.removeFromSuperview()
    }

    /// 회귀 테스트용. 출렁임을 담당하는 애니메이션이 걸려 있는지.
    var animatedLayerCountForDiagnostics: Int {
        bodyLayer.animation(forKey: Self.squashAnimationKey) == nil ? 0 : 1
    }

    /// 지금 화면에 보이는 세로 배율 (1보다 작으면 납작해진 상태).
    var verticalScaleForDiagnostics: CGFloat {
        (bodyLayer.presentation() ?? bodyLayer).transform.m22
    }

    var faceForDiagnostics: SlimeIcon.Face { awake ? .awake : .sleeping }

    private func configureLayers() {
        guard let rootLayer = iconView.layer else { return }
        rootLayer.masksToBounds = false

        // 바닥 가운데를 고정점으로 두어 납작해질 때 땅에 붙은 채 옆으로 퍼진다.
        bodyLayer.bounds = CGRect(origin: .zero, size: SlimeIcon.canvas)
        bodyLayer.anchorPoint = CGPoint(
            x: SlimeIcon.anchor.x / SlimeIcon.canvas.width,
            y: SlimeIcon.anchor.y / SlimeIcon.canvas.height)
        bodyLayer.position = SlimeIcon.anchor
        bodyLayer.fillRule = .evenOdd
        rootLayer.addSublayer(bodyLayer)
    }

    private func applyState() {
        guard !stopped else { return }
        let color = resolvedTint(for: warningLevel).cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bodyLayer.fillColor = color
        bodyLayer.path = SlimeIcon.path(face: awake ? .awake : .sleeping)
        CATransaction.commit()

        suspended ? removeAnimationsAndReset() : installCurrentAnimation()
    }

    private func installCurrentAnimation() {
        guard cpuBucket > 0 else {
            removeAnimationsAndReset()
            return
        }

        // 납작(+)·길쭉(−)을 오가되 한쪽으로 살짝 더 눌리는 비대칭 출렁임.
        let transforms = (0...Self.sampleCount).map { index -> NSValue in
            let phase = CGFloat(index) / CGFloat(Self.sampleCount) * 2 * .pi
            let squash = amplitude * (sin(phase) + 0.25 * sin(2 * phase))
            return NSValue(caTransform3D: CATransform3DMakeScale(1 + squash * 0.8, 1 - squash, 1))
        }
        let keyTimes = (0...Self.sampleCount).map {
            NSNumber(value: Double($0) / Double(Self.sampleCount))
        }
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = transforms
        animation.keyTimes = keyTimes
        animation.calculationMode = .linear
        animation.duration = cycleDuration
        animation.repeatCount = .infinity
        animation.preferredFrameRateRange = CAFrameRateRange(
            minimum: min(2, frameRate), maximum: frameRate, preferred: frameRate)

        // 타이머 콜백에서 애니메이션을 교체할 때도 추가 작업까지 확실히 커밋한다.
        // 제거/초기화만 먼저 커밋하면 status item은 첫 자세에 고정될 수 있다.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bodyLayer.removeAnimation(forKey: Self.squashAnimationKey)
        bodyLayer.transform = CATransform3DIdentity
        bodyLayer.add(animation, forKey: Self.squashAnimationKey)
        CATransaction.commit()
    }

    private func removeAnimationsAndReset() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bodyLayer.removeAnimation(forKey: Self.squashAnimationKey)
        bodyLayer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    private var normalizedBucket: CGFloat {
        CGFloat(cpuBucket) / CGFloat(Self.bucketCount)
    }

    /// 한가할 땐 살짝 숨쉬듯, 바쁠수록 크게 (최대 세로 ±약 15%).
    private var amplitude: CGFloat {
        0.02 + 0.10 * normalizedBucket
    }

    private var cycleDuration: TimeInterval {
        let frequency = 1.8 + 8.2 * Double(normalizedBucket)
        return 2 * .pi / frequency
    }

    private func resolvedTint(for level: UsageLevel) -> NSColor {
        var color = Theme.warningColor(for: level) ?? .labelColor
        iconView.effectiveAppearance.performAsCurrentDrawingAppearance {
            color = (Theme.warningColor(for: level) ?? .labelColor)
                .usingColorSpace(.deviceRGB) ?? .labelColor
        }
        return color
    }
}
