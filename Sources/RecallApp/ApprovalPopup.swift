import AppKit
import RecallCore
import SwiftUI

/// Shows each task that is waiting for approval, one at a time, in a small floating window. It never takes the keyboard, so typing in another app cannot answer it.
@MainActor
final class ApprovalPopup: NSObject, NSWindowDelegate {
    private static let width: CGFloat = 520, maxHeight: CGFloat = 640, laterKey = "approvalsLater"
    private let model: AppModel
    private var panel: NSPanel?
    private var shownID: String?

    init(model: AppModel) { self.model = model }

    /// A task is asked about once when it is added or changed, and once more if it comes due before it was approved.
    private var pending: [(key: String, task: RecallTask)] {
        model.tasks.filter {
            $0.needsApproval && ($0.status == .active || model.waiting($0) != nil)
        }.map { ("\($0.id):\($0.approvalHash):\(model.waiting($0)?.id ?? "")", $0) }
    }

    private var later: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.laterKey) ?? []) }
        set {
            if newValue != later {
                UserDefaults.standard.set(newValue.sorted(), forKey: Self.laterKey)
            }
        }
    }

    /// Called whenever the tasks were read again.
    func update() {
        let pending = pending
        later.formIntersection(pending.map(\.key))
        // Whatever is on screen stays until it is answered. The banner itself points out if the task changed underneath.
        if let shownID, pending.contains(where: { $0.task.id == shownID }) { return }
        guard let next = pending.first(where: { !later.contains($0.key) }) else { return close() }
        show(next.task)
    }

    private func show(_ task: RecallTask) {
        let view = ApprovalPopupView(task: task) { [weak self] in
            self?.decideLater()
        } showNewVersion: { [weak self] in
            self.flatMap { popup in popup.model.task(task.id).map(popup.show) }
        }.frame(width: Self.width).environment(model)
        // Measured without the scroll view, which would always claim the full height.
        let height = min(
            NSHostingController(rootView: view).sizeThatFits(
                in: CGSize(width: Self.width, height: .greatestFiniteMagnitude)
            ).height, Self.maxHeight)
        let panel = panel ?? makePanel()
        // Scrolls when long. The buttons come last, so the whole command has been on screen before it can be approved.
        panel.contentViewController = NSHostingController(rootView: ScrollView { view })
        panel.setContentSize(CGSize(width: Self.width, height: height))
        if !panel.isVisible,
            let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? .main
        {
            // Where macOS puts its own alerts: centred, a little above the middle.
            panel.setFrameOrigin(
                CGPoint(
                    x: screen.visibleFrame.midX - panel.frame.width / 2,
                    y: screen.visibleFrame.minY + (screen.visibleFrame.height - panel.frame.height)
                        * 0.65))
        }
        self.panel = panel
        shownID = task.id
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered, defer: true)
        panel.title = "Recall needs your approval"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        return panel
    }

    /// Puts off everything that is waiting, not just the task on screen, so ten tasks do not mean ten popups to dismiss.
    private func decideLater() {
        later.formUnion(pending.map(\.key))
        close()
    }

    private func close() {
        shownID = nil
        panel?.orderOut(nil)
        panel?.contentViewController = nil
    }

    /// The red button means the same as Decide later.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        decideLater()
        return false
    }
}

private struct ApprovalPopupView: View {
    @Environment(AppModel.self) private var model
    let task: RecallTask
    let later: () -> Void
    let showNewVersion: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(Visible.text(task.title, .single)).font(.title3.weight(.semibold)).fixedSize(
                    horizontal: false, vertical: true)
                if model.waiting(task) != nil {
                    Text("This was due and is waiting for you.").foregroundStyle(.orange)
                }
                if model.needsYouCount > 1 {
                    Text("\(model.needsYouCount - 1) more waiting for you").font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            ApprovalBanner(
                task: model.task(task.id) ?? task, later: later, showNewVersion: showNewVersion)
        }
        .padding(16)
    }
}
