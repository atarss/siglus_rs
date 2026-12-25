import SwiftUI
import UIKit
import QuartzCore

// MARK: - Rust FFI (iOS host-mode)

@_silgen_name("siglus_ios_create")
private func siglus_ios_create(
    _ uiView: UnsafeMutableRawPointer,
    _ widthPx: UInt32,
    _ heightPx: UInt32,
    _ nativeScaleFactor: Double,
    _ gameRootUtf8: UnsafePointer<CChar>
) -> UnsafeMutableRawPointer?

@_silgen_name("siglus_ios_step")
private func siglus_ios_step(_ handle: UnsafeMutableRawPointer?, _ dtMs: UInt32) -> Int32

@_silgen_name("siglus_ios_resize")
private func siglus_ios_resize(_ handle: UnsafeMutableRawPointer?, _ widthPx: UInt32, _ heightPx: UInt32) -> Void

@_silgen_name("siglus_ios_resize_viewport")
private func siglus_ios_resize_viewport(
    _ handle: UnsafeMutableRawPointer?,
    _ widthPx: UInt32,
    _ heightPx: UInt32,
    _ viewportX: UInt32,
    _ viewportY: UInt32,
    _ viewportWidth: UInt32,
    _ viewportHeight: UInt32
) -> Void

@_silgen_name("siglus_ios_logical_size")
private func siglus_ios_logical_size(
    _ handle: UnsafeMutableRawPointer?,
    _ widthOut: UnsafeMutablePointer<UInt32>?,
    _ heightOut: UnsafeMutablePointer<UInt32>?
) -> Void

@_silgen_name("siglus_ios_destroy")
private func siglus_ios_destroy(_ handle: UnsafeMutableRawPointer?) -> Void

@_silgen_name("siglus_ios_touch")
private func siglus_ios_touch(_ handle: UnsafeMutableRawPointer?, _ phase: Int32, _ xPoints: Double, _ yPoints: Double) -> Void

@_silgen_name("siglus_ios_cancel_touch")
private func siglus_ios_cancel_touch(_ handle: UnsafeMutableRawPointer?) -> Void

@_silgen_name("siglus_ios_mouse_move")
private func siglus_ios_mouse_move(_ handle: UnsafeMutableRawPointer?, _ xPoints: Double, _ yPoints: Double) -> Void

@_silgen_name("siglus_ios_mouse_button")
private func siglus_ios_mouse_button(_ handle: UnsafeMutableRawPointer?, _ button: Int32, _ pressed: Int32) -> Void

@_silgen_name("siglus_ios_mouse_wheel")
private func siglus_ios_mouse_wheel(_ handle: UnsafeMutableRawPointer?, _ deltaY: Int32) -> Void

@_silgen_name("siglus_ios_copy_scene_title")
private func siglus_ios_copy_scene_title(
    _ handle: UnsafeMutableRawPointer?,
    _ buf: UnsafeMutablePointer<CChar>?,
    _ cap: Int
) -> Int

@_silgen_name("siglus_ios_dialogue_fingerprint")
private func siglus_ios_dialogue_fingerprint(_ handle: UnsafeMutableRawPointer?) -> UInt64

@_silgen_name("siglus_ios_copy_dialogue_json")
private func siglus_ios_copy_dialogue_json(
    _ handle: UnsafeMutableRawPointer?,
    _ buf: UnsafeMutablePointer<CChar>?,
    _ cap: Int
) -> Int

@_silgen_name("siglus_ios_key_down")
private func siglus_ios_key_down(_ handle: UnsafeMutableRawPointer?, _ keyCode: Int32) -> Void

@_silgen_name("siglus_ios_key_up")
private func siglus_ios_key_up(_ handle: UnsafeMutableRawPointer?, _ keyCode: Int32) -> Void

typealias SiglusMessageboxCallback = @convention(c) (
    UnsafeMutableRawPointer?,
    UInt64,
    Int32,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?
) -> Void

@_silgen_name("siglus_ios_set_native_messagebox_callback")
private func siglus_ios_set_native_messagebox_callback(
    _ handle: UnsafeMutableRawPointer?,
    _ callback: SiglusMessageboxCallback?,
    _ userData: UnsafeMutableRawPointer?
) -> Void

@_silgen_name("siglus_ios_submit_messagebox_result")
private func siglus_ios_submit_messagebox_result(_ handle: UnsafeMutableRawPointer?, _ requestId: UInt64, _ value: Int64) -> Void

private func siglusFallbackMessageboxValue(kind: Int32) -> Int64 {
    switch kind {
    case 0: return 0
    case 1: return 1
    case 2: return 1
    case 3: return 2
    default: return 0
    }
}

@_cdecl("siglus_ios_messagebox_callback")
func siglus_ios_messagebox_callback(
    userData: UnsafeMutableRawPointer?,
    requestId: UInt64,
    kind: Int32,
    titleUtf8: UnsafePointer<CChar>?,
    messageUtf8: UnsafePointer<CChar>?
) {
    guard let userData else { return }
    let controller = Unmanaged<SiglusPlayerViewController>.fromOpaque(userData).takeUnretainedValue()
    let title = titleUtf8.map { String(cString: $0) } ?? "Siglus"
    let message = messageUtf8.map { String(cString: $0) } ?? ""
    DispatchQueue.main.async {
        controller.showNativeMessagebox(requestId: requestId, kind: kind, title: title, message: message)
    }
}

// MARK: - Metal-backed UIView for wgpu

final class SiglusMetalView: UIView, UIGestureRecognizerDelegate {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    // phase: 0 began, 1 moved, 2 ended
    var onTouch: ((Int32, Double, Double) -> Void)?
    var onTouchCancel: (() -> Void)?
    var onTwoFingerTap: (() -> Void)?
    var onWheel: ((Int32) -> Void)?
    var onHover: ((Double, Double) -> Void)?

    private var activeTouch: UITouch?
    private var pendingTouchStartPoint: CGPoint = .zero
    private var hasDispatchedTouchDown = false
    private var pendingDownWorkItem: DispatchWorkItem?
    private var scrollAccumY: CGFloat = 0.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isOpaque = true
        backgroundColor = .black
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true

        // 2-finger tap -> Right-click (in-game menu / cancel / hide text box)
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.cancelsTouchesInView = true
        twoFingerTap.delegate = self
        addGestureRecognizer(twoFingerTap)

        // 2-finger vertical pan -> Mouse wheel up/down (Backlog / advance / Record scroll)
        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.cancelsTouchesInView = true
        twoFingerPan.delegate = self
        addGestureRecognizer(twoFingerPan)

        // iPadOS Trackpad / Mouse hover pointer support
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.delegate = self
        addGestureRecognizer(hover)
    }

    func configureScale(_ scale: CGFloat) {
        contentScaleFactor = scale
        if let layer = self.layer as? CAMetalLayer {
            layer.contentsScale = scale
        }
    }

    func configureDrawableSize(_ size: CGSize) {
        if let layer = self.layer as? CAMetalLayer {
            layer.drawableSize = size
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Ignore touches that land on overlaid title/control bars.
        return touch.view === self
    }

    private func dispatchPendingTouchDownIfNeeded(at point: CGPoint) {
        pendingDownWorkItem?.cancel()
        pendingDownWorkItem = nil
        guard !hasDispatchedTouchDown else { return }
        hasDispatchedTouchDown = true
        onTouch?(0, Double(point.x), Double(point.y))
    }

    func cancelActiveTouch() {
        pendingDownWorkItem?.cancel()
        pendingDownWorkItem = nil
        let wasDown = hasDispatchedTouchDown
        activeTouch = nil
        hasDispatchedTouchDown = false
        if wasDown {
            onTouchCancel?()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Defer to 2-finger gesture recognizers whenever multiple touches are present.
        if (event?.allTouches?.count ?? touches.count) > 1 {
            cancelActiveTouch()
            return
        }
        guard activeTouch == nil, let touch = touches.first else { return }
        let pt = touch.location(in: self)
        activeTouch = touch
        pendingTouchStartPoint = pt
        hasDispatchedTouchDown = false

        // Brief grace window prevents a stray left-click when two fingers land slightly staggered.
        let work = DispatchWorkItem { [weak self, weak touch] in
            guard let self, let touch, self.activeTouch === touch else { return }
            self.dispatchPendingTouchDownIfNeeded(at: self.pendingTouchStartPoint)
        }
        pendingDownWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if (event?.allTouches?.count ?? touches.count) > 1 {
            cancelActiveTouch()
            return
        }
        guard let active = activeTouch, touches.contains(active) else { return }
        let pt = active.location(in: self)
        if !hasDispatchedTouchDown {
            if hypot(pt.x - pendingTouchStartPoint.x, pt.y - pendingTouchStartPoint.y) > 8.0 {
                dispatchPendingTouchDownIfNeeded(at: pendingTouchStartPoint)
            }
        }
        if hasDispatchedTouchDown {
            onTouch?(1, Double(pt.x), Double(pt.y))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let active = activeTouch, touches.contains(active) else { return }
        let pt = active.location(in: self)
        pendingDownWorkItem?.cancel()
        pendingDownWorkItem = nil
        if !hasDispatchedTouchDown {
            onTouch?(0, Double(pt.x), Double(pt.y))
        }
        onTouch?(2, Double(pt.x), Double(pt.y))
        activeTouch = nil
        hasDispatchedTouchDown = false
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let active = activeTouch, touches.contains(active) {
            cancelActiveTouch()
        }
    }

    @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        cancelActiveTouch()
        onTwoFingerTap?()
    }

    @objc private func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            cancelActiveTouch()
            scrollAccumY = 0.0
        case .changed:
            let translation = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            scrollAccumY += translation.y
            let step: CGFloat = 34.0
            while abs(scrollAccumY) >= step {
                if scrollAccumY > 0 {
                    onWheel?(120)
                    scrollAccumY -= step
                } else {
                    onWheel?(-120)
                    scrollAccumY += step
                }
            }
        default:
            scrollAccumY = 0.0
        }
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed else { return }
        let p = gesture.location(in: self)
        onHover?(Double(p.x), Double(p.y))
    }
}

// MARK: - Bottom virtual control bar (iPad / touch convenience)

private final class VirtualControlButton: UIButton {
    private let onPress: () -> Void
    private let onRelease: (() -> Void)?
    private let repeatInterval: TimeInterval?

    private var isButtonPressed = false
    private var repeatDelayTimer: Timer?
    private var repeatTimer: Timer?

    private let normalBg = UIColor(white: 0.16, alpha: 0.88)
    private let pressedBg = UIColor(white: 0.34, alpha: 0.96)

    init(
        title: String,
        minWidth: CGFloat = 68,
        repeatInterval: TimeInterval? = nil,
        onPress: @escaping () -> Void,
        onRelease: (() -> Void)? = nil
    ) {
        self.onPress = onPress
        self.onRelease = onRelease
        self.repeatInterval = repeatInterval
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        setTitle(title, for: .normal)
        setTitleColor(.white, for: .normal)
        titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        backgroundColor = normalBg
        layer.cornerRadius = 9
        layer.borderWidth = 1
        layer.borderColor = UIColor(white: 1.0, alpha: 0.22).cgColor
        isExclusiveTouch = false

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 38),
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
        ])

        addTarget(self, action: #selector(handleTouchDown), for: .touchDown)
        addTarget(
            self,
            action: #selector(handleTouchEnd),
            for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit]
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        cancelTimers()
    }

    func forceRelease() {
        cancelTimers()
        if isButtonPressed {
            isButtonPressed = false
            backgroundColor = normalBg
            onRelease?()
        }
    }

    private func cancelTimers() {
        repeatDelayTimer?.invalidate()
        repeatDelayTimer = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    @objc private func handleTouchDown() {
        if isButtonPressed { return }
        isButtonPressed = true
        backgroundColor = pressedBg
        onPress()

        if let interval = repeatInterval {
            cancelTimers()
            repeatDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                guard let self, self.isButtonPressed else { return }
                self.onPress()
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                    guard let self, self.isButtonPressed else { return }
                    self.onPress()
                }
            }
        }
    }

    @objc private func handleTouchEnd() {
        forceRelease()
    }
}

private final class TouchBlockingBarView: UIView {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}
}

// MARK: - UIViewController that owns the engine + CADisplayLink

final class SiglusPlayerViewController: UIViewController {
    private let gameRoot: String
    private let gameTitle: String
    private let translator: DialogueTranslator
    private let onExit: () -> Void

    private var metalView: SiglusMetalView { view as! SiglusMetalView }

    private var handle: UnsafeMutableRawPointer? = nil
    private var displayLink: CADisplayLink? = nil
    private var lastTimestamp: CFTimeInterval? = nil

    private var lastDrawableSizePx: (UInt32, UInt32) = (0, 0)
    private var lastScale: Double = 0.0
    private var logicalSize: (UInt32, UInt32) = (1280, 720)
    private var viewportPx: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 1, 1)
    private var viewportPoints: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    private let titleBarHeight: CGFloat = 28
    private let titleBar = TouchBlockingBarView()
    private let titleLabel = UILabel()
    private let translateModeButton = UIButton(type: .system)
    private var titleBuf = [CChar](repeating: 0, count: 512)
    private var lastSceneTitleBytes: [CChar] = []

    private let subtitleBar = UIView()
    private let subtitleBackendBadge = UILabel()
    private let subtitleSpeakerLabel = UILabel()
    private let subtitleTextLabel = UILabel()
    private var subtitleBarTopConstraint: NSLayoutConstraint?
    private var subtitleBarBottomConstraint: NSLayoutConstraint?
    private var dialogueBuf = [CChar](repeating: 0, count: 8192)
    private var lastDialogueFingerprint: UInt64 = 0
    private let dialogueDecoder = JSONDecoder()

    private var controlsVisible = true
    private let controlBarHeight: CGFloat = 50
    private let controlBar = TouchBlockingBarView()
    private let showControlsButton = UIButton(type: .system)
    private var virtualButtons: [VirtualControlButton] = []

    init(
        gameRoot: String,
        gameTitle: String,
        translator: DialogueTranslator,
        onExit: @escaping () -> Void
    ) {
        self.gameRoot = gameRoot
        self.gameTitle = gameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        self.translator = translator
        self.onExit = onExit
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = SiglusMetalView(frame: .zero)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        metalView.onTouch = { [weak self] phase, x, y in
            guard let self = self else { return }
            guard let h = self.handle else { return }
            let gamePoint = self.mapPointToGame(x: x, y: y)
            siglus_ios_touch(h, phase, gamePoint.x, gamePoint.y)
        }

        metalView.onTouchCancel = { [weak self] in
            guard let self, let h = self.handle else { return }
            siglus_ios_cancel_touch(h)
        }

        metalView.onTwoFingerTap = { [weak self] in
            guard let self else { return }
            self.sendVirtualMouseButton(1, pressed: true)
            self.sendVirtualMouseButton(1, pressed: false)
        }

        metalView.onWheel = { [weak self] deltaY in
            self?.sendVirtualWheel(deltaY)
        }

        metalView.onHover = { [weak self] x, y in
            guard let self, let h = self.handle else { return }
            let gamePoint = self.mapPointToGame(x: x, y: y)
            siglus_ios_mouse_move(h, gamePoint.x, gamePoint.y)
        }

        setupTitleBar()
        setupSubtitleBar()
        setupVirtualControlBar()

        translator.onDisplayStateChange = { [weak self] state in
            self?.applySubtitleDisplayState(state)
        }
        applySubtitleDisplayState(translator.displayState)
    }

    private func setupTitleBar() {
        titleBar.translatesAutoresizingMaskIntoConstraints = false
        titleBar.backgroundColor = UIColor(white: 0.07, alpha: 0.94)
        titleBar.isHidden = true

        let separator = UIView()
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.backgroundColor = UIColor(white: 1.0, alpha: 0.14)
        titleBar.addSubview(separator)

        let iconView = UIImageView(image: UIImage(systemName: "macwindow"))
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.tintColor = UIColor(white: 0.62, alpha: 1.0)
        iconView.contentMode = .scaleAspectFit

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = UIFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = UIColor(white: 0.92, alpha: 1.0)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.text = formattedWindowTitle(scene: "")

        let row = UIStackView(arrangedSubviews: [iconView, titleLabel])
        row.axis = .horizontal
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        titleBar.addSubview(row)

        translateModeButton.translatesAutoresizingMaskIntoConstraints = false
        translateModeButton.titleLabel?.font = UIFont.systemFont(ofSize: 11.5, weight: .semibold)
        translateModeButton.layer.cornerRadius = 10
        translateModeButton.layer.borderWidth = 0.8
        translateModeButton.contentEdgeInsets = UIEdgeInsets(top: 2, left: 9, bottom: 2, right: 9)
        translateModeButton.addTarget(self, action: #selector(handleTranslateModeTap), for: .touchUpInside)
        titleBar.addSubview(translateModeButton)

        view.addSubview(titleBar)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            titleBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            titleBar.topAnchor.constraint(equalTo: view.topAnchor),
            titleBar.bottomAnchor.constraint(equalTo: guide.topAnchor, constant: titleBarHeight),

            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            translateModeButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -12),
            translateModeButton.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            translateModeButton.heightAnchor.constraint(equalToConstant: 21),

            row.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(lessThanOrEqualTo: translateModeButton.leadingAnchor, constant: -10),
            row.bottomAnchor.constraint(equalTo: titleBar.bottomAnchor, constant: -5),

            separator.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: titleBar.bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    private func setupSubtitleBar() {
        subtitleBar.translatesAutoresizingMaskIntoConstraints = false
        subtitleBar.backgroundColor = UIColor(white: 0.04, alpha: 0.92)
        subtitleBar.isUserInteractionEnabled = false
        subtitleBar.isHidden = true

        let topSeparator = UIView()
        topSeparator.translatesAutoresizingMaskIntoConstraints = false
        topSeparator.backgroundColor = UIColor(white: 1.0, alpha: 0.14)
        subtitleBar.addSubview(topSeparator)

        subtitleBackendBadge.translatesAutoresizingMaskIntoConstraints = false
        subtitleBackendBadge.font = UIFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        subtitleBackendBadge.textColor = UIColor(red: 0.56, green: 0.84, blue: 1.0, alpha: 0.95)
        subtitleBackendBadge.backgroundColor = UIColor(red: 0.14, green: 0.27, blue: 0.38, alpha: 0.85)
        subtitleBackendBadge.layer.cornerRadius = 4
        subtitleBackendBadge.layer.masksToBounds = true
        subtitleBackendBadge.textAlignment = .center
        subtitleBackendBadge.setContentHuggingPriority(.required, for: .horizontal)
        subtitleBackendBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        subtitleSpeakerLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleSpeakerLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        subtitleSpeakerLabel.textColor = UIColor(red: 0.98, green: 0.84, blue: 0.56, alpha: 1.0)
        subtitleSpeakerLabel.setContentHuggingPriority(.required, for: .horizontal)
        subtitleSpeakerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerRow = UIStackView(arrangedSubviews: [subtitleBackendBadge, subtitleSpeakerLabel])
        headerRow.axis = .horizontal
        headerRow.spacing = 6
        headerRow.alignment = .center
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        subtitleTextLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleTextLabel.font = UIFont.systemFont(ofSize: 15.5, weight: .regular)
        subtitleTextLabel.textColor = UIColor(white: 0.95, alpha: 1.0)
        subtitleTextLabel.numberOfLines = 3
        subtitleTextLabel.lineBreakMode = .byTruncatingTail
        subtitleTextLabel.adjustsFontSizeToFitWidth = true
        subtitleTextLabel.minimumScaleFactor = 0.72

        let contentStack = UIStackView(arrangedSubviews: [headerRow, subtitleTextLabel])
        contentStack.axis = .vertical
        contentStack.spacing = 2
        contentStack.alignment = .leading
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        subtitleBar.addSubview(contentStack)

        view.addSubview(subtitleBar)

        let guide = view.safeAreaLayoutGuide
        let topConstraint = subtitleBar.topAnchor.constraint(equalTo: view.topAnchor, constant: 600)
        let bottomConstraint = subtitleBar.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        subtitleBarTopConstraint = topConstraint
        subtitleBarBottomConstraint = bottomConstraint

        NSLayoutConstraint.activate([
            subtitleBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            subtitleBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topConstraint,
            bottomConstraint,

            topSeparator.leadingAnchor.constraint(equalTo: subtitleBar.leadingAnchor),
            topSeparator.trailingAnchor.constraint(equalTo: subtitleBar.trailingAnchor),
            topSeparator.topAnchor.constraint(equalTo: subtitleBar.topAnchor),
            topSeparator.heightAnchor.constraint(equalToConstant: 0.5),

            subtitleBackendBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 30),
            subtitleBackendBadge.heightAnchor.constraint(equalToConstant: 16),

            contentStack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 18),
            contentStack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -56),
            contentStack.centerYAnchor.constraint(equalTo: subtitleBar.centerYAnchor),
            contentStack.topAnchor.constraint(greaterThanOrEqualTo: subtitleBar.topAnchor, constant: 4),
            contentStack.bottomAnchor.constraint(lessThanOrEqualTo: subtitleBar.bottomAnchor, constant: -4),
        ])
    }

    @objc private func handleTranslateModeTap() {
        translator.cycleMode()
        applyViewportForCurrentLayout(reason: "translate_mode")
    }

    private func applySubtitleDisplayState(_ state: DialogueSubtitleDisplayState) {
        translateModeButton.setTitle(translator.buttonTitle, for: .normal)
        if state.isEnabled {
            let isAI = state.activeBackend == .appleIntelligence
            let accent = isAI
                ? UIColor(red: 0.72, green: 0.68, blue: 1.0, alpha: 1.0)
                : UIColor(red: 0.52, green: 0.84, blue: 1.0, alpha: 1.0)
            translateModeButton.setTitleColor(accent, for: .normal)
            translateModeButton.backgroundColor = accent.withAlphaComponent(0.16)
            translateModeButton.layer.borderColor = accent.withAlphaComponent(0.55).cgColor
        } else {
            translateModeButton.setTitleColor(UIColor(white: 0.72, alpha: 1.0), for: .normal)
            translateModeButton.backgroundColor = UIColor(white: 0.16, alpha: 0.75)
            translateModeButton.layer.borderColor = UIColor(white: 1.0, alpha: 0.18).cgColor
        }

        let showBar = state.isEnabled && (state.isDialogueVisible || !state.statusHint.isEmpty)
        subtitleBar.isHidden = !showBar
        guard showBar else { return }

        let badge = state.activeBackend.badgeText
        subtitleBackendBadge.isHidden = badge.isEmpty
        subtitleBackendBadge.text = badge.isEmpty ? "" : " \(badge) "
        if state.activeBackend == .appleIntelligence {
            subtitleBackendBadge.textColor = UIColor(red: 0.84, green: 0.78, blue: 1.0, alpha: 1.0)
            subtitleBackendBadge.backgroundColor = UIColor(red: 0.30, green: 0.22, blue: 0.50, alpha: 0.9)
        } else {
            subtitleBackendBadge.textColor = UIColor(red: 0.60, green: 0.86, blue: 1.0, alpha: 1.0)
            subtitleBackendBadge.backgroundColor = UIColor(red: 0.14, green: 0.27, blue: 0.38, alpha: 0.9)
        }

        subtitleSpeakerLabel.isHidden = state.speaker.isEmpty
        subtitleSpeakerLabel.text = state.speaker

        if !state.translatedText.isEmpty {
            subtitleTextLabel.textColor = UIColor(white: 0.95, alpha: 1.0)
            subtitleTextLabel.text = state.translatedText
        } else if state.isTranslating {
            subtitleTextLabel.textColor = UIColor(white: 0.62, alpha: 1.0)
            subtitleTextLabel.text = "翻译中…"
        } else if !state.statusHint.isEmpty {
            subtitleTextLabel.textColor = UIColor(white: 0.70, alpha: 1.0)
            subtitleTextLabel.text = state.statusHint
        } else {
            subtitleTextLabel.text = ""
        }
    }

    private func refreshDialogueIfNeeded() {
        guard let h = handle else { return }
        let fp = siglus_ios_dialogue_fingerprint(h)
        if fp == lastDialogueFingerprint {
            return
        }
        lastDialogueFingerprint = fp

        let needed = siglus_ios_copy_dialogue_json(h, nil, 0)
        if needed == 0 {
            translator.updateDialogue(.hidden)
            return
        }
        if needed + 1 > dialogueBuf.count {
            dialogueBuf = [CChar](repeating: 0, count: needed + 256)
        }
        let n = siglus_ios_copy_dialogue_json(h, &dialogueBuf, dialogueBuf.count)
        guard n > 0 else {
            translator.updateDialogue(.hidden)
            return
        }
        let data = dialogueBuf.withUnsafeBytes { raw in
            Data(bytes: raw.baseAddress!, count: n)
        }
        if let snapshot = try? dialogueDecoder.decode(DialogueSnapshot.self, from: data) {
            translator.updateDialogue(snapshot)
        }
    }

    private func formattedWindowTitle(scene: String) -> String {
        let base = gameTitle.isEmpty ? "Siglus" : gameTitle
        let trimmed = scene.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == base {
            return base
        }
        return "\(base) - \(trimmed)"
    }

    private func refreshWindowTitleIfNeeded() {
        guard let h = handle else { return }
        let n = siglus_ios_copy_scene_title(h, &titleBuf, titleBuf.count)
        let slice = titleBuf.prefix(n)
        if slice.elementsEqual(lastSceneTitleBytes) {
            return
        }
        lastSceneTitleBytes = Array(slice)
        let scene = String(cString: titleBuf)
        titleLabel.text = formattedWindowTitle(scene: scene)
    }

    private func sendVirtualMouseButton(_ button: Int32, pressed: Bool) {
        guard let h = handle else { return }
        if pressed {
            // Move pointer off-screen so virtual clicks do not re-trigger the last tapped UI button.
            siglus_ios_mouse_move(h, -1, -1)
        }
        siglus_ios_mouse_button(h, button, pressed ? 1 : 0)
    }

    private func sendVirtualKey(_ keyCode: Int32, pressed: Bool) {
        guard let h = handle else { return }
        if pressed {
            siglus_ios_key_down(h, keyCode)
        } else {
            siglus_ios_key_up(h, keyCode)
        }
    }

    private func sendVirtualWheel(_ deltaY: Int32) {
        guard let h = handle else { return }
        siglus_ios_mouse_wheel(h, deltaY)
    }

    private func setupVirtualControlBar() {
        controlBar.translatesAutoresizingMaskIntoConstraints = false
        controlBar.backgroundColor = UIColor(white: 0.05, alpha: 0.72)

        let escBtn = VirtualControlButton(
            title: "Esc",
            minWidth: 62,
            onPress: { [weak self] in self?.sendVirtualKey(0x1B, pressed: true) },
            onRelease: { [weak self] in self?.sendVirtualKey(0x1B, pressed: false) }
        )
        let ctrlBtn = VirtualControlButton(
            title: "Ctrl",
            minWidth: 62,
            onPress: { [weak self] in self?.sendVirtualKey(0x11, pressed: true) },
            onRelease: { [weak self] in self?.sendVirtualKey(0x11, pressed: false) }
        )
        let wheelUpBtn = VirtualControlButton(
            title: "滚轮 ↑",
            minWidth: 74,
            repeatInterval: 0.11,
            onPress: { [weak self] in self?.sendVirtualWheel(120) }
        )
        let wheelDownBtn = VirtualControlButton(
            title: "滚轮 ↓",
            minWidth: 74,
            repeatInterval: 0.11,
            onPress: { [weak self] in self?.sendVirtualWheel(-120) }
        )

        let enterBtn = VirtualControlButton(
            title: "Enter",
            minWidth: 70,
            onPress: { [weak self] in self?.sendVirtualKey(0x0D, pressed: true) },
            onRelease: { [weak self] in self?.sendVirtualKey(0x0D, pressed: false) }
        )
        let leftClickBtn = VirtualControlButton(
            title: "左键",
            minWidth: 68,
            onPress: { [weak self] in self?.sendVirtualMouseButton(0, pressed: true) },
            onRelease: { [weak self] in self?.sendVirtualMouseButton(0, pressed: false) }
        )
        let rightClickBtn = VirtualControlButton(
            title: "右键",
            minWidth: 68,
            onPress: { [weak self] in self?.sendVirtualMouseButton(1, pressed: true) },
            onRelease: { [weak self] in self?.sendVirtualMouseButton(1, pressed: false) }
        )

        virtualButtons = [escBtn, ctrlBtn, wheelUpBtn, wheelDownBtn, enterBtn, leftClickBtn, rightClickBtn]

        let hideBtn = UIButton(type: .system)
        hideBtn.translatesAutoresizingMaskIntoConstraints = false
        hideBtn.setImage(UIImage(systemName: "chevron.down"), for: .normal)
        hideBtn.tintColor = UIColor(white: 0.85, alpha: 1.0)
        hideBtn.backgroundColor = UIColor(white: 0.16, alpha: 0.88)
        hideBtn.layer.cornerRadius = 9
        hideBtn.layer.borderWidth = 1
        hideBtn.layer.borderColor = UIColor(white: 1.0, alpha: 0.22).cgColor
        hideBtn.addTarget(self, action: #selector(toggleControlsVisibility), for: .touchUpInside)
        NSLayoutConstraint.activate([
            hideBtn.widthAnchor.constraint(equalToConstant: 38),
            hideBtn.heightAnchor.constraint(equalToConstant: 38),
        ])

        let leftStack = UIStackView(arrangedSubviews: [escBtn, ctrlBtn, wheelUpBtn, wheelDownBtn])
        leftStack.axis = .horizontal
        leftStack.spacing = 8
        leftStack.alignment = .center
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = UIStackView(arrangedSubviews: [enterBtn, leftClickBtn, rightClickBtn, hideBtn])
        rightStack.axis = .horizontal
        rightStack.spacing = 8
        rightStack.alignment = .center
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        controlBar.addSubview(leftStack)
        controlBar.addSubview(rightStack)
        view.addSubview(controlBar)

        showControlsButton.translatesAutoresizingMaskIntoConstraints = false
        showControlsButton.setImage(UIImage(systemName: "chevron.up"), for: .normal)
        showControlsButton.tintColor = UIColor(white: 0.9, alpha: 0.85)
        showControlsButton.backgroundColor = UIColor(white: 0.12, alpha: 0.72)
        showControlsButton.layer.cornerRadius = 15
        showControlsButton.layer.borderWidth = 1
        showControlsButton.layer.borderColor = UIColor(white: 1.0, alpha: 0.2).cgColor
        showControlsButton.addTarget(self, action: #selector(toggleControlsVisibility), for: .touchUpInside)
        showControlsButton.isHidden = true
        view.addSubview(showControlsButton)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            controlBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controlBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controlBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            controlBar.topAnchor.constraint(equalTo: guide.bottomAnchor, constant: -controlBarHeight),

            leftStack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 12),
            leftStack.topAnchor.constraint(equalTo: controlBar.topAnchor, constant: 4),

            rightStack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -12),
            rightStack.topAnchor.constraint(equalTo: controlBar.topAnchor, constant: 4),

            showControlsButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -10),
            showControlsButton.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -8),
            showControlsButton.widthAnchor.constraint(equalToConstant: 36),
            showControlsButton.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    @objc private func toggleControlsVisibility() {
        releaseAllVirtualButtons()
        controlsVisible.toggle()
        controlBar.isHidden = !controlsVisible
        showControlsButton.isHidden = controlsVisible
        applyViewportForCurrentLayout(reason: controlsVisible ? "controls_show" : "controls_hide")
    }

    private func releaseAllVirtualButtons() {
        for btn in virtualButtons {
            btn.forceRelease()
        }
    }

    private func reservedBottomPoints() -> CGFloat {
        guard controlsVisible else { return 0 }
        return controlBarHeight + view.safeAreaInsets.bottom
    }

    private func applyViewportForCurrentLayout(reason: String) {
        let sizePoints = view.bounds.size
        if sizePoints.width <= 0 || sizePoints.height <= 0 { return }
        let screen = view.window?.screen ?? UIScreen.main
        let scale = screen.scale
        let wPx = UInt32(max(1.0, (sizePoints.width * scale).rounded(.toNearestOrAwayFromZero)))
        let hPx = UInt32(max(1.0, (sizePoints.height * scale).rounded(.toNearestOrAwayFromZero)))
        recomputeViewport(wPx: wPx, hPx: hPx, scale: scale, reason: reason)
        if let h = handle {
            lastDrawableSizePx = (wPx, hPx)
            lastScale = scale
            siglus_ios_resize_viewport(h, wPx, hPx, viewportPx.0, viewportPx.1, viewportPx.2, viewportPx.3)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let sizePoints = view.bounds.size
        if sizePoints.width <= 0 || sizePoints.height <= 0 { return }

        let screen = view.window?.screen ?? UIScreen.main
        let scale = screen.scale
        metalView.configureScale(CGFloat(scale))

        let wPx = UInt32(max(1.0, (sizePoints.width * scale).rounded(.toNearestOrAwayFromZero)))
        let hPx = UInt32(max(1.0, (sizePoints.height * scale).rounded(.toNearestOrAwayFromZero)))
        metalView.configureDrawableSize(CGSize(width: CGFloat(wPx), height: CGFloat(hPx)))
        let prevViewport = viewportPx
        recomputeViewport(wPx: wPx, hPx: hPx, scale: scale, reason: "layout")

        if handle == nil {
            createEngineIfNeeded(wPx: wPx, hPx: hPx, scale: scale)
        } else {
            if wPx != lastDrawableSizePx.0
                || hPx != lastDrawableSizePx.1
                || scale != lastScale
                || prevViewport != viewportPx
            {
                lastDrawableSizePx = (wPx, hPx)
                lastScale = scale
                siglus_ios_resize_viewport(handle, wPx, hPx, viewportPx.0, viewportPx.1, viewportPx.2, viewportPx.3)
            }
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        applyViewportForCurrentLayout(reason: "safe_area")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        if #available(iOS 16.0, *) {
            if let scene = view.window?.windowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
            }
        }

        setNeedsStatusBarAppearanceUpdate()
        startDisplayLink()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        metalView.cancelActiveTouch()
        releaseAllVirtualButtons()
        translator.cancelAll()
        stopDisplayLink()
    }

    deinit {
        stopDisplayLink()
        if handle != nil {
            siglus_ios_set_native_messagebox_callback(handle, nil, nil)
            siglus_ios_destroy(handle)
            handle = nil
        }
    }

    private func createEngineIfNeeded(wPx: UInt32, hPx: UInt32, scale: Double) {
        let viewPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(metalView).toOpaque())

        gameRoot.withCString { gameC in
            let hnd = siglus_ios_create(viewPtr, wPx, hPx, scale, gameC)
            self.handle = hnd
            if hnd != nil {
                var lw: UInt32 = 1280
                var lh: UInt32 = 720
                siglus_ios_logical_size(hnd, &lw, &lh)
                self.logicalSize = (max(1, lw), max(1, lh))
                self.recomputeViewport(wPx: wPx, hPx: hPx, scale: scale, reason: "create")
                siglus_ios_resize_viewport(hnd, wPx, hPx, self.viewportPx.0, self.viewportPx.1, self.viewportPx.2, self.viewportPx.3)
                let userData = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
                siglus_ios_set_native_messagebox_callback(hnd, siglus_ios_messagebox_callback, userData)
            }
            self.lastDrawableSizePx = (wPx, hPx)
            self.lastScale = scale
        }

        if handle == nil {
            onExit()
        }
    }

    private func recomputeViewport(wPx: UInt32, hPx: UInt32, scale: Double, reason: String) {
        let lw = Double(max(1, logicalSize.0))
        let lh = Double(max(1, logicalSize.1))
        let sw = Double(max(1, wPx))
        let sh = Double(max(1, hPx))
        let fit = min(sw / lw, sh / lh)
        let vw = UInt32(max(1.0, min(sw, (lw * fit).rounded())))
        let vh = UInt32(max(1.0, min(sh, (lh * fit).rounded())))
        let vx = (max(1, wPx) - vw) / 2
        let verticalSlack = hPx > vh ? (hPx - vh) : 0
        let topBarTotalPt = titleBarHeight + view.safeAreaInsets.top
        let topBarPx = UInt32(max(0.0, (Double(topBarTotalPt) * scale).rounded()))
        let showTitleBar = verticalSlack >= topBarPx
        titleBar.isHidden = !showTitleBar
        let reservedTopPx: UInt32 = showTitleBar ? topBarPx : 0
        let reservedBottomPx: UInt32 = controlsVisible
            ? UInt32(max(0.0, (Double(reservedBottomPoints()) * scale).rounded()))
            : 0
        let vy: UInt32
        if translator.mode != .off && verticalSlack >= reservedTopPx {
            // Anchor the 16:9 canvas right beneath the top title bar so the entire
            // remaining bottom letterbox area is available for translated subtitles.
            vy = reservedTopPx
        } else if verticalSlack >= reservedTopPx + reservedBottomPx {
            vy = reservedTopPx + (verticalSlack - reservedTopPx - reservedBottomPx) / 2
        } else if verticalSlack >= reservedTopPx {
            vy = reservedTopPx
        } else {
            vy = verticalSlack / 2
        }
        viewportPx = (vx, vy, vw, vh)
        viewportPoints = CGRect(
            x: CGFloat(Double(vx) / max(scale, 1.0)),
            y: CGFloat(Double(vy) / max(scale, 1.0)),
            width: CGFloat(Double(vw) / max(scale, 1.0)),
            height: CGFloat(Double(vh) / max(scale, 1.0))
        )
        updateSubtitleBarLayout()
        logViewport(reason: reason, wPx: wPx, hPx: hPx, scale: scale)
    }

    private func updateSubtitleBarLayout() {
        let bottomReserved = controlsVisible ? reservedBottomPoints() : 0
        let availableBottom = max(0, view.bounds.height - viewportPoints.maxY - bottomReserved)
        let topY: CGFloat
        if availableBottom >= 42 {
            topY = viewportPoints.maxY
        } else {
            // If virtual controls consume most of the bottom slack, keep a compact
            // readable bar anchored just above the control bar.
            topY = max(0, view.bounds.height - bottomReserved - 56)
        }
        subtitleBarTopConstraint?.constant = topY
        subtitleBarBottomConstraint?.constant = -bottomReserved
    }

    private func mapPointToGame(x: Double, y: Double) -> (x: Double, y: Double) {
        let rect = viewportPoints
        let gx = (x - Double(rect.minX)) * Double(logicalSize.0) / max(Double(rect.width), 1.0)
        let gy = (y - Double(rect.minY)) * Double(logicalSize.1) / max(Double(rect.height), 1.0)
        return (gx, gy)
    }

    private func logViewport(reason: String, wPx: UInt32, hPx: UInt32, scale: Double) {
        let orientation = view.window?.windowScene?.interfaceOrientation.rawValue ?? -1
        let insets = view.safeAreaInsets
        let drawable = (metalView.layer as? CAMetalLayer)?.drawableSize ?? .zero
        print(
            "[SIGLUS_IOS_VIEWPORT] swift reason=\(reason) bounds_points=\(view.bounds.width)x\(view.bounds.height) " +
            "screen_scale=\(scale) drawable_px=\(wPx)x\(hPx) layer_drawable=\(drawable.width)x\(drawable.height) " +
            "safe_area=(\(insets.top),\(insets.left),\(insets.bottom),\(insets.right)) orientation=\(orientation) " +
            "rust_resize=\(wPx)x\(hPx) logical=\(logicalSize.0)x\(logicalSize.1) " +
            "viewport_px=\(viewportPx.2)x\(viewportPx.3)+\(viewportPx.0)+\(viewportPx.1) " +
            "viewport_points=\(viewportPoints.width)x\(viewportPoints.height)+\(viewportPoints.minX)+\(viewportPoints.minY)"
        )
    }

    private func startDisplayLink() {
        if displayLink != nil { return }
        let link = CADisplayLink(target: self, selector: #selector(onDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        lastTimestamp = nil
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = nil
    }

    @objc private func onDisplayLink(_ link: CADisplayLink) {
        guard let handle else { return }

        let now = link.timestamp
        let dtSec: Double
        if let last = lastTimestamp {
            dtSec = now - last
        } else {
            dtSec = link.duration
        }
        lastTimestamp = now

        let clamped = min(max(dtSec, 0.0), 0.2)
        let dtMs = UInt32((clamped * 1000.0).rounded(.toNearestOrAwayFromZero))

        let status = siglus_ios_step(handle, dtMs)
        if status == 0 {
            refreshWindowTitleIfNeeded()
            refreshDialogueIfNeeded()
        } else if status == 1 {
            print("[SIGLUS_IOS_STATUS] swift engine requested exit; returning to launcher")
            onExit()
        } else if status != 0 {
            print("[SIGLUS_IOS_ERROR] swift engine step failed status=\(status); keeping player open for diagnostics")
            stopDisplayLink()
        }
    }

    func showNativeMessagebox(requestId: UInt64, kind: Int32, title: String, message: String) {
        guard let handle else {
            return
        }
        let alert = UIAlertController(title: title.isEmpty ? "Siglus" : title, message: message, preferredStyle: .alert)

        switch kind {
        case 0:
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 0)
            })
        case 1:
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 0)
            })
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 1)
            })
        case 2:
            alert.addAction(UIAlertAction(title: "Yes", style: .default) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 0)
            })
            alert.addAction(UIAlertAction(title: "No", style: .cancel) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 1)
            })
        case 3:
            alert.addAction(UIAlertAction(title: "Yes", style: .default) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 0)
            })
            alert.addAction(UIAlertAction(title: "No", style: .default) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 1)
            })
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 2)
            })
        default:
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                siglus_ios_submit_messagebox_result(handle, requestId, 0)
            })
        }

        if presentedViewController != nil {
            dismiss(animated: false) { [weak self] in
                self?.present(alert, animated: true)
            }
        } else {
            present(alert, animated: true)
        }
    }

    // MARK: - Fullscreen / orientation (mobile semantics)

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
}

// MARK: - SwiftUI bridge

struct SiglusPlayerContainer: UIViewControllerRepresentable {
    let gameRoot: String
    let gameTitle: String
    let translator: DialogueTranslator
    let onExit: () -> Void

    func makeUIViewController(context: Context) -> SiglusPlayerViewController {
        SiglusPlayerViewController(
            gameRoot: gameRoot,
            gameTitle: gameTitle,
            translator: translator,
            onExit: onExit
        )
    }

    func updateUIViewController(_ uiViewController: SiglusPlayerViewController, context: Context) {
        // No-op
    }
}

struct SiglusPlayerScreen: View {
    @EnvironmentObject var library: GameLibrary
    @StateObject private var translator = DialogueTranslator()
    let game: GameEntry

    var body: some View {
        SiglusPlayerContainer(
            gameRoot: game.rootPath,
            gameTitle: game.title,
            translator: translator,
            onExit: {
                DispatchQueue.main.async {
                    library.activeGame = nil
                }
            }
        )
        .attachDialogueTranslationBridge(translator)
        .ignoresSafeArea()
        .statusBarHidden(true)
    }
}
