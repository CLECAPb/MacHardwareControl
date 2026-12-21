import AppKit
import Foundation
import Combine

// MARK: - Форматирование и локализация

func ruPlural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    let mod10 = abs(n) % 10
    let mod100 = abs(n) % 100
    if mod10 == 1 && mod100 != 11 { return one }
    if mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14) { return few }
    return many
}

func coresText(_ n: Int) -> String {
    let ru = "\(n) \(ruPlural(n, "ядро", "ядра", "ядер"))"
    let en = n == 1 ? "1 core" : "\(n) cores"
    return L(ru, en)
}

func threadsText(_ n: Int) -> String {
    let ru = "\(n) \(ruPlural(n, "поток", "потока", "потоков"))"
    let en = n == 1 ? "1 thread" : "\(n) threads"
    return L(ru, en)
}

func activeSummary(_ st: CoreStatus) -> String {
    let ru = "\(st.active_cores) из \(st.max_cores) ядер · \(st.active_threads) из \(st.max_threads) потоков"
    let en = "\(st.active_cores) of \(st.max_cores) cores · \(st.active_threads) of \(st.max_threads) threads"
    return L(ru, en)
}

func footnoteText(_ st: CoreStatus) -> String {
    let ruCache: String
    let enCache: String
    if let mb = st.l3_cache_mb, mb > 0 {
        ruCache = " (\(mb) МБ)"
        enCache = " (\(mb) MB)"
    } else {
        ruCache = ""
        enCache = ""
    }
    let ru = "Меняется только число активных ядер и потоков. Кэш\(ruCache) и частоты остаются прежними. "
           + "После перезагрузки macOS вернёт все ядра."
    let en = "Only the number of active cores and threads changes. Cache\(enCache) and clock speeds stay the same. "
           + "After a reboot macOS restores all cores."
    return L(ru, en)
}

/// Быстрый выбор: для 8 ядер — [8, 6, 4, 2]; для 2 ядер — [2, 1];
/// для 4/6 ядер добавляется вариант «1 ядро», чтобы влезло не больше 4 пунктов.
func presetCoreCounts(maxCores: Int) -> [Int] {
    guard maxCores >= 1 else { return [] }
    if maxCores <= 2 {
        return Array(1...maxCores).reversed()
    }
    var result: [Int] = []
    var value = maxCores
    while value >= 2 && result.count < 4 {
        result.append(value)
        value -= 2
    }
    if result.count < 4 && !result.contains(1) {
        result.append(1)
    }
    return result
}

// MARK: - Что показывать в строке меню

enum MenuBarDisplay: String, CaseIterable, Identifiable {
    case cpuTemp
    case gpuTemp
    case bothTemps
    case fanRPM
    case cores
    case turbo
    case iconOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cpuTemp: return L("Температура CPU", "CPU temperature")
        case .gpuTemp: return L("Температура GPU", "GPU temperature")
        case .bothTemps: return L("Температуры CPU и GPU", "CPU & GPU temperatures")
        case .fanRPM: return L("Обороты вентиляторов", "Fan speed")
        case .cores: return L("Количество ядер", "Core count")
        case .turbo: return L("Turbo Boost (вкл/выкл)", "Turbo Boost (on/off)")
        case .iconOnly: return L("Только значок", "Icon only")
        }
    }

    var iconName: String {
        switch self {
        case .cpuTemp: return "cpu"
        case .gpuTemp: return "memorychip"
        case .bothTemps: return "thermometer.medium"
        case .fanRPM: return "fanblades"
        case .cores: return "cpu"
        case .turbo: return "bolt.fill"
        case .iconOnly: return "fanblades"
        }
    }
}

let menuBarDisplayDefaultsKey = "menuBarDisplayV1"
let showInDockDefaultsKey = "showInDockV1"

func storedShowInDock() -> Bool {
    let defaults = UserDefaults.standard
    if defaults.object(forKey: showInDockDefaultsKey) == nil {
        return true
    }
    return defaults.bool(forKey: showInDockDefaultsKey)
}

// MARK: - Цвета и шрифты

enum UITheme {
    static var cardBackground: NSColor {
        NSColor.controlBackgroundColor
    }
    static var cardBorder: NSColor {
        NSColor.separatorColor.withAlphaComponent(0.55)
    }
    static var pageBackground: NSColor {
        NSColor.windowBackgroundColor
    }
    static var accent: NSColor {
        NSColor.controlAccentColor
    }
    static var secondaryText: NSColor {
        NSColor.secondaryLabelColor
    }
    static var tertiaryText: NSColor {
        NSColor.tertiaryLabelColor
    }
    static var separator: NSColor {
        NSColor.separatorColor
    }
    static var positive: NSColor {
        NSColor.systemGreen
    }
    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: weight)
    }
    static func monoFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    }
}

// MARK: - Базовые вью

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Карточка в стиле группированной формы macOS.
class CardView: NSView {
    var cornerRadius: CGFloat = 10

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 1
        updateColors()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func updateLayer() {
        super.updateLayer()
        updateColors()
    }

    func updateColors() {
        layer?.backgroundColor = UITheme.cardBackground.cgColor
        layer?.borderColor = UITheme.cardBorder.cgColor
    }
}

final class SeparatorLine: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
        updateColor()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        updateColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        layer?.backgroundColor = UITheme.separator.withAlphaComponent(0.55).cgColor
    }
}

func makeLabel(_ text: String,
               font: NSFont = UITheme.font(13),
               color: NSColor = NSColor.labelColor,
               alignment: NSTextAlignment = .left,
               wraps: Bool = false) -> NSTextField {
    let label: NSTextField
    if wraps {
        label = NSTextField(wrappingLabelWithString: text)
    } else {
        label = NSTextField(labelWithString: text)
    }
    label.font = font
    label.textColor = color
    label.alignment = alignment
    label.isSelectable = false
    label.isEditable = false
    label.isBordered = false
    label.drawsBackground = false
    label.translatesAutoresizingMaskIntoConstraints = false
    if !wraps {
        label.maximumNumberOfLines = 1
        label.cell?.lineBreakMode = .byTruncatingTail
    } else {
        label.maximumNumberOfLines = 0
        label.cell?.lineBreakMode = .byWordWrapping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    label.setContentHuggingPriority(.defaultLow, for: .horizontal)
    return label
}

func makeStack(_ orientation: NSUserInterfaceLayoutOrientation,
               spacing: CGFloat = 8,
               alignment: NSLayoutConstraint.Attribute? = nil) -> NSStackView {
    let stack = NSStackView()
    stack.orientation = orientation
    stack.spacing = spacing
    stack.translatesAutoresizingMaskIntoConstraints = false
    if let alignment {
        stack.alignment = alignment
    }
    return stack
}

func makeSpacer() -> NSView {
    let v = NSView()
    v.translatesAutoresizingMaskIntoConstraints = false
    v.setContentHuggingPriority(.init(1), for: .horizontal)
    v.setContentHuggingPriority(.init(1), for: .vertical)
    v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    v.setContentCompressionResistancePriority(.init(1), for: .vertical)
    return v
}

func pinToEdges(_ child: NSView, in parent: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
    child.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(child)
    NSLayoutConstraint.activate([
        child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets.left),
        child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets.right),
        child.topAnchor.constraint(equalTo: parent.topAnchor, constant: insets.top),
        child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets.bottom),
    ])
}

/// Кнопка-пилюля для верхней панели (активная — синяя).
final class PillButton: NSButton {
    var isActive = false {
        didSet { applyStyle() }
    }
    var isDimmed = false {
        didSet { applyStyle() }
    }
    private var titleText: String = ""

    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.titleText = title
        self.target = target
        self.action = action
        configure()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        setButtonType(.momentaryChange)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        applyStyle()
    }

    func setTitleText(_ text: String) {
        titleText = text
        applyStyle()
    }

    override var isEnabled: Bool {
        didSet { applyStyle() }
    }

    private func applyStyle() {
        let font = UITheme.font(13, .medium)
        let textColor: NSColor
        if isActive {
            layer?.backgroundColor = UITheme.accent.cgColor
            layer?.borderColor = UITheme.accent.cgColor
            textColor = .white
        } else {
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
            textColor = isEnabled ? NSColor.labelColor : NSColor.tertiaryLabelColor
        }
        if !isEnabled && !isActive {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.5).cgColor
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        attributedTitle = NSAttributedString(string: titleText, attributes: [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ])
        let alpha: CGFloat = isDimmed ? 0.55 : 1.0
        alphaValue = alpha
    }
}

/// Кнопка-ссылка (например, «Сбросить кривую»).
final class LinkButton: NSButton {
    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        setLinkTitle(title)
        self.target = target
        self.action = action
    }

    func setLinkTitle(_ title: String) {
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: UITheme.font(12),
            .foregroundColor: UITheme.accent,
        ])
    }
}

/// Кнопка с иконкой-шестерёнкой.
func makeGearButton(target: AnyObject?, action: Selector?) -> NSButton {
    let button = NSButton(title: "⚙︎", target: target, action: action)
    button.isBordered = false
    button.font = UITheme.font(17)
    button.contentTintColor = NSColor.secondaryLabelColor
    button.translatesAutoresizingMaskIntoConstraints = false
    button.toolTip = L("Настройки", "Settings")
    return button
}

// MARK: - Иконки строки меню

enum StatusIcon {
    static func image(for display: MenuBarDisplay) -> NSImage {
        switch display {
        case .cpuTemp, .cores:
            return chipImage(gpu: false)
        case .gpuTemp:
            return chipImage(gpu: true)
        case .bothTemps:
            return thermometerImage()
        case .fanRPM:
            return fanImage()
        case .turbo:
            return boltImage()
        case .iconOnly:
            let img = (NSImage(named: "AppIcon") ?? NSImage(named: NSImage.applicationIconName)) ?? chipImage(gpu: false)
            img.size = NSSize(width: 18, height: 18)
            return img
        }
    }

    static func boltImage() -> NSImage {
        drawTemplate(size: NSSize(width: 15, height: 16)) { _ in
            let p = NSBezierPath()
            p.move(to: NSPoint(x: 9.4, y: 15.2))
            p.line(to: NSPoint(x: 2.6, y: 8.4))
            p.line(to: NSPoint(x: 7.0, y: 8.4))
            p.line(to: NSPoint(x: 5.2, y: 0.8))
            p.line(to: NSPoint(x: 12.6, y: 9.3))
            p.line(to: NSPoint(x: 8.2, y: 9.3))
            p.close()
            p.fill()
        }
    }

    private static func drawTemplate(size: NSSize, _ body: @escaping (NSRect) -> Void) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            body(rect)
            return true
        }
        image.isTemplate = true
        return image
    }

    static func chipImage(gpu: Bool) -> NSImage {
        drawTemplate(size: NSSize(width: 16, height: 16)) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let box = NSRect(x: 4, y: 3.5, width: 8, height: 9)
            let body = NSBezierPath(roundedRect: box, xRadius: 1.4, yRadius: 1.4)
            body.lineWidth = 1.3
            body.stroke()
            let pin: CGFloat = 3
            for i in 0..<3 {
                let x = 5.3 + CGFloat(i) * 2.1
                let p1 = NSBezierPath()
                p1.move(to: NSPoint(x: x, y: 12.5))
                p1.line(to: NSPoint(x: x, y: 14.5))
                p1.lineWidth = 1.2
                p1.stroke()
                let p2 = NSBezierPath()
                p2.move(to: NSPoint(x: x, y: 3.5))
                p2.line(to: NSPoint(x: x, y: 1.5))
                p2.lineWidth = 1.2
                p2.stroke()
            }
            for i in 0..<2 {
                let y = 5.2 + CGFloat(i) * 2.8
                let p1 = NSBezierPath()
                p1.move(to: NSPoint(x: 2.2, y: y))
                p1.line(to: NSPoint(x: 4, y: y))
                p1.lineWidth = 1.2
                p1.stroke()
                let p2 = NSBezierPath()
                p2.move(to: NSPoint(x: 12, y: y))
                p2.line(to: NSPoint(x: pin + 11, y: y))
                p2.lineWidth = 1.2
                p2.stroke()
            }
            if gpu {
                let inner = NSBezierPath(roundedRect: NSRect(x: 6.2, y: 5.4, width: 3.6, height: 5.2),
                                         xRadius: 0.8, yRadius: 0.8)
                inner.lineWidth = 1.1
                inner.stroke()
            } else {
                let inner = NSBezierPath(ovalIn: NSRect(x: 5.8, y: 5.5, width: 4.4, height: 4.4))
                inner.lineWidth = 1.1
                inner.stroke()
            }
        }
    }

    static func thermometerImage() -> NSImage {
        drawTemplate(size: NSSize(width: 16, height: 16)) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let stem = NSBezierPath(roundedRect: NSRect(x: 6.4, y: 5.5, width: 3.2, height: 9),
                                    xRadius: 1.6, yRadius: 1.6)
            stem.lineWidth = 1.3
            stem.stroke()
            let bulb = NSBezierPath(ovalIn: NSRect(x: 4.8, y: 1.3, width: 6.4, height: 6.4))
            bulb.fill()
        }
    }

    static func fanImage() -> NSImage {
        drawTemplate(size: NSSize(width: 16, height: 16)) { _ in
            NSColor.black.setFill()
            let hub = NSBezierPath(ovalIn: NSRect(x: 6.2, y: 6.2, width: 3.6, height: 3.6))
            hub.fill()
            for k in 0..<4 {
                let angle = CGFloat(k) * .pi / 2 + 0.5
                let cx = 8 + cos(angle) * 3.7
                let cy = 8 + sin(angle) * 3.7
                let blade = NSBezierPath(ovalIn: NSRect(x: cx - 1.6, y: cy - 1.6, width: 3.2, height: 3.2))
                blade.fill()
            }
        }
    }
}

// MARK: - Кнопки основного окна

func makeBorderedButton(_ title: String, target: AnyObject?, action: Selector?) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.bezelStyle = .rounded
    b.font = UITheme.font(13, .medium)
    b.translatesAutoresizingMaskIntoConstraints = false
    b.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    return b
}

/// Акцентная кнопка (синяя заливка, белый текст) — стабильно выглядит на Catalina+.
final class FilledButton: NSButton {
    private var titleText: String = ""

    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.titleText = title
        self.target = target
        self.action = action
        configure()
        updateStyle()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        setButtonType(.momentaryChange)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    }

    func setTitleText(_ title: String) {
        titleText = title
        invalidateIntrinsicContentSize()
        updateStyle()
    }

    override var isEnabled: Bool {
        didSet { updateStyle() }
    }

    private func updateStyle() {
        layer?.backgroundColor = UITheme.accent.withAlphaComponent(isEnabled ? 1.0 : 0.45).cgColor
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        attributedTitle = NSAttributedString(string: titleText, attributes: [
            .font: UITheme.font(13, .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(isEnabled ? 1.0 : 0.85),
            .paragraphStyle: style,
        ])
    }

    override var intrinsicContentSize: NSSize {
        let size = (titleText as NSString).size(withAttributes: [.font: UITheme.font(13, .semibold)])
        return NSSize(width: ceil(size.width) + 28, height: 28)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStyle()
    }
}

func makeProminentButton(_ title: String, target: AnyObject?, action: Selector?) -> FilledButton {
    FilledButton(title: title, target: target, action: action)
}

func setButtonTitle(_ button: NSButton, _ title: String, prominent: Bool) {
    button.title = title
    if let filled = button as? FilledButton {
        filled.setTitleText(title)
    } else if prominent {
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: UITheme.font(13, .semibold),
            .foregroundColor: NSColor.white,
        ])
    } else {
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: UITheme.font(13, .medium),
            .foregroundColor: NSColor.labelColor,
        ])
    }
}

func makeProgressIndicator() -> NSProgressIndicator {
    let p = NSProgressIndicator()
    p.style = .spinning
    p.controlSize = .small
    p.isDisplayedWhenStopped = false
    p.translatesAutoresizingMaskIntoConstraints = false
    return p
}

func makeSeparatorLine() -> SeparatorLine {
    SeparatorLine()
}
