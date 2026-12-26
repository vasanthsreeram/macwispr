import AppKit
import MacWisprCore
import SwiftUI

/// Shows a `UserNotice` under the menu bar without taking focus.
@MainActor
final class FailureBannerController {
    static let shared = FailureBannerController()

    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?

    private init() {}

    func show(_ notice: UserNotice) {
        hideTask?.cancel()
        let view = NoticeView(
            notice: notice,
            onAction: { [weak self] action in
                AppState.shared?.perform(action, for: notice)
                // Keep the notice up after a copy, so its text can still be read.
                if action != .copyDetails { self?.hide() }
            },
            onDismiss: { AppState.shared?.dismissFailureBanner() }
        )

        let panel = ensurePanel()
        let host = NSHostingView(rootView: view)
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        position(panel)
        panel.orderFrontRegardless()
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [
                .announcement: "\(notice.title). \(notice.message)",
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )

        guard let seconds = notice.autoHideSeconds else { return }
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false // Drawn by the view, so it follows the rounded shape.
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        panel = p
        return p
    }

    /// Centered under the menu bar of the screen the user is working on.
    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(
            x: visible.midX - panel.frame.width / 2,
            y: visible.maxY - panel.frame.height
        ))
    }
}

extension NoticeAction {
    var label: String {
        switch self {
        case .tryAgain: return "Try Again"
        case .openAccessibility: return "Turn On…"
        case .openMicrophone: return "Microphone Settings…"
        case .openSpeechSettings: return "Speech Settings…"
        case .openStorage: return "Manage Storage…"
        case .pasteAgain: return "Paste Again"
        case .copyDetails: return "Copy Details"
        }
    }
}

struct NoticeView: View {
    let notice: UserNotice
    var onAction: (NoticeAction) -> Void
    var onDismiss: () -> Void

    private var tint: Color { notice.tone == .problem ? DS.ember : .secondary }

    var body: some View {
        HStack(alignment: .top, spacing: DS.Space.m) {
            Image(systemName: notice.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(Circle().fill(tint.opacity(0.14)))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(notice.title)
                    .font(.system(size: 13, weight: .semibold))
                Text(notice.message)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !notice.actions.isEmpty {
                    HStack(spacing: DS.Space.s) {
                        ForEach(notice.actions, id: \.self) { action in
                            button(action, isPrimary: action == notice.actions.first && action != .copyDetails)
                        }
                    }
                    .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.tertiary)
                .frame(width: 20, height: 20)
                .appKitTap("Dismiss", action: onDismiss)
        }
        .padding(DS.Space.m + 2)
        .frame(width: 360)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        // Room for the shadow inside the borderless panel.
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 26)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: DS.Radius.l, style: .continuous)
    }

    private func button(_ action: NoticeAction, isPrimary: Bool) -> some View {
        Text(action.label)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isPrimary ? Color(nsColor: .windowBackgroundColor) : Color.primary)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.primary.opacity(isPrimary ? 0.88 : 0.08)))
            .appKitTap(action.label) { onAction(action) }
            .fixedSize()
    }
}
