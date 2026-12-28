import SwiftUI
import AppKit

/// One alert-style window for the whole in-app update: the question, then the
/// progress (downloading → checking → installing), and — after the app has
/// restarted into the new version — the result. Same window, same look.
@MainActor
final class UpdatePanel: ObservableObject {
    static let shared = UpdatePanel()

    enum Phase: Equatable {
        case confirm(String)            // new version number
        case downloadRunning            // a video download is in progress
        case downloading(Double)
        case verifying
        case installing
        case finishing                  // the old installer is checking this launch
        case finished(String)           // version now installed
        case rolledBack
        case failed(String)

        var blocksUserExit: Bool {
            switch self {
            case .downloading, .verifying, .installing, .finishing: return true
            case .confirm, .downloadRunning, .finished, .rolledBack, .failed: return false
            }
        }
    }

    @Published private(set) var phase: Phase = .confirm("")
    var highlightsVersion: String? {
        guard case .finished(let version) = phase, ContentView.changelogFooter(for: version) != nil else { return nil }
        return version
    }

    var onConfirm: () -> Void = {}
    var onClosed: () -> Void = {}

    private var window: NSWindow?

    func show(_ phase: Phase, onClosed: @escaping () -> Void = {}) {
        update(phase)
        if let window, window.isVisible {
            self.onClosed = onClosed
            window.makeKeyAndOrderFront(nil)
            return
        }
        self.onClosed = onClosed
        NSApp.activate(ignoringOtherApps: true)
        let hosting = NSHostingController(rootView: UpdatePanelView(panel: self))
        let win = NSWindow(contentViewController: hosting)
        win.styleMask = [.titled]          // no ✕: buttons decide, and it can't be closed mid-update
        win.title = "Scorpena – video downloader"
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        fit(win)
        win.makeKeyAndOrderFront(nil)
        window = win
    }

    private func fit(_ win: NSWindow) {
        var size = NSSize(width: 440, height: 270)
        if highlightsVersion != nil {
            // The existing controller can still be laying out the progress view.
            let notes = NSHostingView(rootView: UpdatePanelView(panel: self))
            size.height = max(size.height, ceil(notes.fittingSize.height))
        }
        win.setContentSize(size)
        win.centerExactlyOnScreen()
    }

    func update(_ phase: Phase) {
        let previous = self.phase
        self.phase = phase
        if previous.blocksUserExit != phase.blocksUserExit {
            MainWindow.shared.window?.standardWindowButton(.closeButton)?.isEnabled = !phase.blocksUserExit
        }
        if case .finished = phase, let window { fit(window) }
    }

    func preventUserExit() -> Bool {
        guard phase.blocksUserExit else { return false }
        window?.makeKeyAndOrderFront(nil)
        return true
    }

    func close() {
        guard !phase.blocksUserExit else { return }
        window?.close()
        window = nil
        let callback = onClosed
        onClosed = {}
        callback()
    }

    fileprivate func confirm() { onConfirm() }
    fileprivate func openDownloadPage() {
        NSWorkspace.shared.open(AppInstaller.downloadURL)
        close()
    }
}

private struct UpdatePanelView: View {
    @ObservedObject var panel: UpdatePanel
    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        let sideInset: CGFloat = panel.highlightsVersion == nil ? 28 : 20
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
            Text(title)
                .font(.title3.bold())
                .multilineTextAlignment(.center)
            if let version = panel.highlightsVersion {
                ReleaseNotesBody(version: version)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !detail.isEmpty {
                Text(detail)
                    .font(.callout)
                    .frame(maxWidth: detailWidth)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            progress
            HStack(spacing: 10) { buttons }
                .padding(.top, 8)
        }
        .padding(EdgeInsets(top: 24, leading: sideInset, bottom: 22, trailing: sideInset))
        .frame(width: 440)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var progress: some View {
        switch panel.phase {
        case .downloading(let fraction):
            ProgressView(value: fraction).progressViewStyle(.linear)
        case .verifying, .installing, .finishing:
            ProgressView().progressViewStyle(.linear)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var buttons: some View {
        switch panel.phase {
        case .confirm:
            DialogButton(title: tr("Позже")) { panel.close() }
            DialogButton(title: tr("Обновить"), primary: true) { panel.confirm() }
        case .downloadRunning:
            DialogButton(title: tr("Понятно"), primary: true) { panel.close() }
        case .finished:
            DialogButton(title: tr("Отлично"), primary: true) { panel.close() }
        case .rolledBack, .failed:
            DialogButton(title: tr("Закрыть")) { panel.close() }
            DialogButton(title: tr("Скачать вручную"), primary: true) { panel.openDownloadPage() }
        case .downloading, .verifying, .installing, .finishing:
            EmptyView()
        }
    }

    private var title: String {
        switch panel.phase {
        case .confirm(let version):  return trf("Вышла новая версия %@", version)
        case .downloadRunning:       return tr("Сейчас идёт скачивание")
        case .downloading, .verifying, .installing, .finishing:
            return tr("Идёт обновление…")
        case .finished(let version): return trf("Готово! Теперь у тебя версия %@ ✅", version)
        case .rolledBack, .failed:   return AppInstaller.failureTitle
        }
    }

    // Keep the last sentence together in the Chinese confirmation.
    private var detailWidth: CGFloat? {
        if case .confirm = panel.phase, languageSettings.language == .zh { return 266 }
        return nil
    }

    private var detail: String {
        switch panel.phase {
        case .confirm:
            return tr("Обновимся прямо сейчас? Займёт около минуты, программа сама перезапустится. Настройки и история сохранятся.")
        case .downloadRunning:
            return tr("Дождись окончания скачивания и нажми кнопку обновления ещё раз.")
        case .downloading(let fraction):
            return "\(Int(fraction * 100))%"
        case .verifying:
            return tr("Убеждаюсь, что всё скачалось без повреждений.")
        case .installing:
            return tr("Сейчас программа перезапустится.")
        case .finishing:
            return ""
        case .finished(let version):
            return ContentView.updateSummaries[version].map(tr) ?? ""
        case .rolledBack:
            return tr("Обновление не установилось. Сейчас работает прежняя версия.")
        case .failed(let reason):
            let localized = retranslated(reason) ?? reason
            return localized == AppInstaller.failureTitle ? "" : localized
        }
    }
}
