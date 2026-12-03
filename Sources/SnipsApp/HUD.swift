import AppKit

/// A small, non-activating overlay used to confirm commands ("Saved /phone") without
/// stealing focus from the app the user is typing in.
@MainActor
final class HUD {
    private var panel: NSPanel?
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var hideTask: DispatchWorkItem?

    func show(_ title: String, detail: String? = nil, isError: Bool = false) {
        let panel = self.panel ?? makePanel()
        self.panel = panel

        titleLabel.stringValue = title
        titleLabel.textColor = isError ? .systemRed : .labelColor
        // Messages are shown in full; snippet text is shown as a one-line preview.
        detailLabel.stringValue = detail.map { isError ? $0 : Self.preview($0) } ?? ""
        detailLabel.maximumNumberOfLines = isError ? 4 : 1
        detailLabel.isHidden = detailLabel.stringValue.isEmpty

        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? NSSize(width: 240, height: 48)
        let width = min(max(size.width, 200), 520)
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            panel.setFrame(
                NSRect(
                    x: visible.midX - width / 2,
                    y: visible.minY + visible.height * 0.16,
                    width: width,
                    height: size.height
                ),
                display: true
            )
        }

        hideTask?.cancel()
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        let task = DispatchWorkItem { [weak self] in self?.fadeOut() }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + (isError ? 4.0 : 1.8), execute: task)
    }

    private func fadeOut() {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.panel?.alphaValue == 0 else { return }
                self.panel?.orderOut(nil)
            }
        })
    }

    private static func preview(_ text: String) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ⏎ ")
        return singleLine.count > 80 ? String(singleLine.prefix(79)) + "…" : singleLine
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 48),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.preferredMaxLayoutWidth = 440

        let stack = NSStackView(views: [titleLabel, detailLabel])
        stack.orientation = .vertical
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
        ])
        panel.contentView = background
        return panel
    }
}
