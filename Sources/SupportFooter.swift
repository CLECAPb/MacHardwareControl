import AppKit
import Combine
import SwiftUI

enum SupportConfig {
    static let githubURL = URL(string: "https://github.com/CLECAPb/MacHardwareControl")!
    /// Сервис поддержки разработчика (Tribute — выплаты в рублях).
    static let supportURL = URL(string: "https://web.tribute.tg/d/X10")!
    static let footerHeight: CGFloat = 28

    static func githubMark() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "GitHubMark", withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        image.size = NSSize(width: 13, height: 13)
        return image
    }
}

// MARK: - Современный SwiftUI (macOS 13+)

@available(macOS 13.0, *)
struct SupportFooterView: View {
    @ObservedObject private var language = LanguageManager.shared

    var body: some View {
        HStack(spacing: 6) {
            Text(L("Hardware Control бесплатен и открыт", "Hardware Control is free and open"))
            Text("·")
            Button {
                NSWorkspace.shared.open(SupportConfig.githubURL)
            } label: {
                HStack(spacing: 4) {
                    if let mark = SupportConfig.githubMark() {
                        Image(nsImage: mark)
                            .renderingMode(.template)
                            .resizable()
                            .frame(width: 13, height: 13)
                    }
                    Text(L("Звезда на GitHub", "Star on GitHub"))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .buttonStyle(.plain)
            Text("·")
            Button {
                NSWorkspace.shared.open(SupportConfig.supportURL)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "heart")
                    Text(L("Поддержать", "Support"))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .buttonStyle(.plain)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: SupportConfig.footerHeight)
    }
}

// MARK: - Совместимый AppKit (macOS 10.15–12)

@MainActor
final class SupportFooterNSView: NSView {
    private let stack = NSStackView()
    private var cancellables = Set<AnyCancellable>()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: SupportConfig.footerHeight),
        ])
        LanguageManager.shared.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.rebuild() } }
            .store(in: &cancellables)
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func textLabel(_ text: String) -> NSTextField {
        let l = makeLabel(text, font: UITheme.font(12), color: UITheme.secondaryText)
        l.setContentHuggingPriority(.required, for: .horizontal)
        return l
    }

    private func linkButton(_ title: String, image: NSImage?, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        b.translatesAutoresizingMaskIntoConstraints = false
        b.setButtonType(.momentaryChange)
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: UITheme.font(12),
            .foregroundColor: UITheme.secondaryText,
        ])
        if let image {
            b.image = image
            b.imagePosition = .imageLeading
            b.imageScaling = .scaleProportionallyDown
            b.contentTintColor = UITheme.secondaryText
        }
        return b
    }

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let mark = SupportConfig.githubMark() else {
            stack.addArrangedSubview(textLabel(L("Hardware Control бесплатен и открыт",
                                                 "Hardware Control is free and open")))
            stack.addArrangedSubview(textLabel("·"))
            stack.addArrangedSubview(linkButton(L("Звезда на GitHub ↗", "Star on GitHub ↗"),
                                                image: nil, action: #selector(openGitHub)))
            stack.addArrangedSubview(textLabel("·"))
            stack.addArrangedSubview(linkButton(L("♡ Поддержать ↗", "♡ Support ↗"),
                                                image: nil, action: #selector(openSupport)))
            return
        }
        stack.addArrangedSubview(textLabel(L("Hardware Control бесплатен и открыт",
                                             "Hardware Control is free and open")))
        stack.addArrangedSubview(textLabel("·"))
        stack.addArrangedSubview(linkButton(L("Звезда на GitHub ↗", "Star on GitHub ↗"),
                                            image: mark, action: #selector(openGitHub)))
        stack.addArrangedSubview(textLabel("·"))
        stack.addArrangedSubview(linkButton(L("♡ Поддержать ↗", "♡ Support ↗"),
                                            image: nil, action: #selector(openSupport)))
    }

    @objc private func openGitHub() { NSWorkspace.shared.open(SupportConfig.githubURL) }
    @objc private func openSupport() { NSWorkspace.shared.open(SupportConfig.supportURL) }
}
