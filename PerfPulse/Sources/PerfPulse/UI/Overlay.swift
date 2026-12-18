import UIKit

/// Window that only intercepts touches that land on the button or the panel.
final class PassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === rootViewController?.view ? nil : hit
    }
}

final class OverlayManager {
    static let shared = OverlayManager()
    private init() {}

    private var window: PassthroughWindow?
    private var root: OverlayRootViewController?
    private var activeObserver: NSObjectProtocol?

    func install() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.install() }; return }
        guard window == nil else { return }

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first

        if scene == nil, UIApplication.shared.applicationState != .active {
            // Called too early (didFinishLaunching). Retry once the app is active.
            guard activeObserver == nil else { return }
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    if let o = self?.activeObserver { NotificationCenter.default.removeObserver(o) }
                    self?.activeObserver = nil
                    self?.install()
            }
            return
        }

        let w: PassthroughWindow
        if let scene = scene { w = PassthroughWindow(windowScene: scene) } else { w = PassthroughWindow(frame: UIScreen.main.bounds) }
        let vc = OverlayRootViewController()
        w.rootViewController = vc
        w.windowLevel = UIWindow.Level.alert + 100
        w.backgroundColor = .clear
        w.isHidden = false
        window = w
        root = vc
    }

    func uninstall() {
        window?.isHidden = true
        window = nil
        root = nil
    }

    func showPanel() {
        install()
        root?.presentPanel()
    }
}

// MARK: - Floating button

final class FloatingButtonView: UIView {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: 74, height: 46))
        layer.cornerRadius = 14
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.3
        layer.shadowRadius = 6
        layer.shadowOffset = CGSize(width: 0, height: 2)
        label.numberOfLines = 2
        label.textAlignment = .center
        label.textColor = .white
        label.font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        label.frame = bounds.insetBy(dx: 4, dy: 2)
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(label)
        backgroundColor = .systemGreen
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func refresh() {
        guard let s = PerfStore.shared.latest else { return }
        let bg = LifecycleMonitor.shared.isBackground
        label.text = String(format: "%.0f MB\n%@", s.memoryMB, bg ? "bg" : "\(s.fps) fps")
        switch PerfStore.shared.alertCount {
        case 0: backgroundColor = .systemGreen
        case 1: backgroundColor = .systemOrange
        default: backgroundColor = .systemRed
        }
    }
}

// MARK: - Root controller

final class OverlayRootViewController: UIViewController {
    private let button = FloatingButtonView(frame: .zero)
    private var panel: PanelViewController?
    private var observer: NSObjectProtocol?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.addSubview(button)
        button.center = CGPoint(x: view.bounds.width - 50, y: 140)
        button.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))
        observer = NotificationCenter.default.addObserver(forName: PerfStore.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.button.refresh()
        }
        button.refresh()
    }

    deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        button.center = clamp(button.center)
    }

    @objc private func tapped() { panel == nil ? presentPanel() : dismissPanel() }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: view)
        button.center = CGPoint(x: button.center.x + t.x, y: button.center.y + t.y)
        g.setTranslation(.zero, in: view)
        if g.state == .ended || g.state == .cancelled {
            // Snap to the nearest horizontal edge.
            let target = clamp(CGPoint(x: button.center.x < view.bounds.midX ? 50 : view.bounds.width - 50, y: button.center.y))
            UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0, options: []) {
                self.button.center = target
            }
        }
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        let inset = view.safeAreaInsets
        let halfW = button.bounds.width / 2, halfH = button.bounds.height / 2
        return CGPoint(x: min(max(p.x, halfW + 4), view.bounds.width - halfW - 4),
                       y: min(max(p.y, inset.top + halfH), view.bounds.height - inset.bottom - halfH))
    }

    // MARK: Panel

    func presentPanel() {
        guard panel == nil else { return }
        let p = PanelViewController()
        p.onClose = { [weak self] in self?.dismissPanel() }
        p.onShare = { [weak self] in self?.share() }
        addChild(p)
        let height = view.bounds.height * 0.72
        p.view.frame = CGRect(x: 0, y: view.bounds.height, width: view.bounds.width, height: height)
        p.view.autoresizingMask = [.flexibleWidth, .flexibleTopMargin]
        view.insertSubview(p.view, belowSubview: button)
        p.didMove(toParent: self)
        panel = p
        UIView.animate(withDuration: 0.28) { p.view.frame.origin.y = self.view.bounds.height - height }
    }

    func dismissPanel() {
        guard let p = panel else { return }
        panel = nil
        UIView.animate(withDuration: 0.22, animations: { p.view.frame.origin.y = self.view.bounds.height }) { _ in
            p.willMove(toParent: nil)
            p.view.removeFromSuperview()
            p.removeFromParent()
        }
    }

    private func share() {
        let vc = UIActivityViewController(activityItems: [PerfPulse.shared.report()], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = panel?.view
        vc.popoverPresentationController?.sourceRect = CGRect(x: panel?.view.bounds.midX ?? 0, y: 40, width: 1, height: 1)
        present(vc, animated: true)
    }
}
