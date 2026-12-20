import AppKit
import Combine
import Foundation

@MainActor
final class MainRootViewController: NSViewController {
    let coreModel: CoreModel
    let gpuModel: GpuModel
    let fanModel: FanModel
    private let profile = HardwareProfile.shared
    private var cancellables = Set<AnyCancellable>()
    private var segmented: NSSegmentedControl?
    private var gearButton: NSButton?
    private var container = NSView()
    private var footer: SupportFooterNSView?
    private var panes: [Int: NSViewController] = [:]
    private var currentTag: Int?
    private var tabTags: [Int] = []
    var onHeightChange: ((CGFloat) -> Void)?
    var onSettings: (() -> Void)?

    static let headerHeight: CGFloat = 38

    init(coreModel: CoreModel, gpuModel: GpuModel, fanModel: FanModel) {
        self.coreModel = coreModel
        self.gpuModel = gpuModel
        self.fanModel = fanModel
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let defaultTag = profile.defaultTab
        let root = NSView(frame: NSRect(x: 0, y: 0, width: AppLayout.windowWidth,
                                        height: Self.headerHeight + height(forTag: defaultTag) + SupportConfig.footerHeight))
        root.wantsLayer = true
        root.layer?.backgroundColor = UITheme.pageBackground.cgColor
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildHeader()
        let foot = SupportFooterNSView(frame: .zero)
        view.addSubview(foot)
        footer = foot
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)
        NSLayoutConstraint.activate([
            foot.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            foot.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            foot.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: foot.topAnchor),
            container.topAnchor.constraint(equalTo: view.topAnchor, constant: Self.headerHeight),
        ])
        LanguageManager.shared.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateHeaderTexts() }
            }
            .store(in: &cancellables)
        showPane(for: profile.defaultTab, notifyHeight: false)
    }

    private func buildHeader() {
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.topAnchor.constraint(equalTo: view.topAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
        ])
        tabTags = profile.availableTabTags
        if tabTags.count > 1 {
            let labels = tabTags.map { title(forTag: $0) }
            let seg = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: self,
                                         action: #selector(tabChanged(_:)))
            seg.segmentStyle = .automatic
            seg.translatesAutoresizingMaskIntoConstraints = false
            seg.selectedSegment = tabTags.firstIndex(of: profile.defaultTab) ?? 0
            header.addSubview(seg)
            NSLayoutConstraint.activate([
                seg.centerXAnchor.constraint(equalTo: header.centerXAnchor),
                seg.centerYAnchor.constraint(equalTo: header.centerYAnchor, constant: 1),
            ])
            segmented = seg
        }
        let gear = makeGearButton(target: self, action: #selector(settingsTapped))
        header.addSubview(gear)
        NSLayoutConstraint.activate([
            gear.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            gear.centerYAnchor.constraint(equalTo: header.centerYAnchor, constant: 1),
            gear.widthAnchor.constraint(equalToConstant: 24),
            gear.heightAnchor.constraint(equalToConstant: 24),
        ])
        gearButton = gear
    }

    private func title(forTag tag: Int) -> String {
        switch tag {
        case 0: return L("Процессор", "Processor")
        case 1: return L("Графика", "Graphics")
        case 2: return L("Вентиляторы", "Fans")
        default: return ""
        }
    }

    private func updateHeaderTexts() {
        guard let seg = segmented else { return }
        for (index, tag) in tabTags.enumerated() where index < seg.segmentCount {
            seg.setLabel(title(forTag: tag), forSegment: index)
        }
        gearButton?.toolTip = L("Настройки", "Settings")
    }

    func height(forTag tag: Int) -> CGFloat {
        switch tag {
        case 0: return AppLayout.coreContentHeight(maxCores: profile.maxCores)
        case 1: return AppLayout.gpuContentHeight
        case 2: return AppLayout.fanContentHeight
        default: return AppLayout.emptyContentHeight
        }
    }

    func showPane(for tag: Int, notifyHeight: Bool = true) {
        let targetTag = profile.availableTabTags.contains(tag) ? tag : profile.defaultTab
        if currentTag == targetTag { return }
        if let oldTag = currentTag, let oldPane = panes[oldTag] {
            oldPane.view.removeFromSuperview()
            oldPane.removeFromParent()
        }
        currentTag = targetTag
        if let seg = segmented, let idx = tabTags.firstIndex(of: targetTag) {
            seg.selectedSegment = idx
        }
        let pane: NSViewController
        if let cached = panes[targetTag] {
            pane = cached
        } else {
            switch targetTag {
            case 0: pane = CorePaneController(model: coreModel)
            case 1: pane = GpuPaneController(model: gpuModel)
            case 2: pane = FanPaneController(model: fanModel)
            default:
                let placeholder = NSViewController()
                let v = NSView()
                v.wantsLayer = true
                v.layer?.backgroundColor = UITheme.pageBackground.cgColor
                placeholder.view = v
                addEmptyState(to: v)
                pane = placeholder
            }
            panes[targetTag] = pane
        }
        addChild(pane)
        pinToEdges(pane.view, in: container)
        container.layoutSubtreeIfNeeded()
        if notifyHeight {
            onHeightChange?(Self.headerHeight + height(forTag: targetTag) + SupportConfig.footerHeight)
        }
    }

    private func addEmptyState(to v: NSView) {
        let stack = makeStack(.vertical, spacing: 10, alignment: .centerX)
        stack.addArrangedSubview(makeLabel("✓", font: UITheme.font(32), color: UITheme.secondaryText, alignment: .center))
        stack.addArrangedSubview(makeLabel(L("Нет доступных функций управления", "No control features available"),
                                           font: UITheme.font(17, .semibold), alignment: .center))
        let body = makeLabel(L("На этом Mac отключение ядер, переключение видеокарты и управление вентиляторами недоступны. Приложение остаётся в верхней панели для показа температур и оборотов.",
                               "Core control, GPU switching, and fan control are unavailable on this Mac. The app stays in the menu bar to show temperatures and fan speeds."),
                             font: UITheme.font(13), color: UITheme.secondaryText, alignment: .center, wraps: true)
        body.widthAnchor.constraint(lessThanOrEqualToConstant: 400).isActive = true
        stack.addArrangedSubview(body)
        v.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: v.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -24),
        ])
    }

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard idx >= 0, idx < tabTags.count else { return }
        showPane(for: tabTags[idx])
    }

    @objc private func settingsTapped() {
        onSettings?()
    }
}

@MainActor
final class MainWindowController: NSWindowController {
    private let rootVC: MainRootViewController

    init(coreModel: CoreModel, gpuModel: GpuModel, fanModel: FanModel) {
        rootVC = MainRootViewController(coreModel: coreModel, gpuModel: gpuModel, fanModel: fanModel)
        let profile = HardwareProfile.shared
        let initialHeight = MainRootViewController.headerHeight + rootVC.height(forTag: profile.defaultTab) + SupportConfig.footerHeight
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: AppLayout.windowWidth, height: initialHeight),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Hardware Control"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = UITheme.pageBackground
        window.contentViewController = rootVC
        window.center()
        super.init(window: window)
        rootVC.onHeightChange = { [weak self] newHeight in
            self?.resize(toContentHeight: newHeight)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSettingsHandler(_ handler: @escaping () -> Void) {
        rootVC.onSettings = handler
    }

    func selectTab(_ tag: Int) {
        rootVC.showPane(for: tag)
    }

    /// Меняет высоту окна, сохраняя верхнюю кромку на месте.
    private func resize(toContentHeight newHeight: CGFloat) {
        guard let window else { return }
        let oldFrame = window.frame
        var newFrame = oldFrame
        let delta = newHeight - oldFrame.height
        newFrame.size.height = newHeight
        newFrame.origin.y -= delta
        window.setFrame(newFrame, display: true, animate: false)
    }
}
