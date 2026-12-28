import SwiftUI
import AppKit
import AVFoundation

struct ContentView: View {

    @ObservedObject var manager: DownloadManager
    @ObservedObject private var queue = DownloadQueue.shared
    @ObservedObject var updateChecker: UpdateChecker
    @StateObject private var windowFitter = MainWindowFitter()
    /// «Позже» hides just this version for the rest of the session.
    @State private var dismissedUpdate: String?
    /// How far the content is pushed down by the update bar (the bar and the gap under it); the GitHub mark moves with it.
    @State private var updateBarShift: CGFloat = 0
    @State private var showAccessHint = false
    @State private var playlistStatus: String?
    @State private var launchSoundPlayer: AVAudioPlayer?
    @State private var shareAnchorView: NSView?

    @AppStorage("destinationFolder") private var destinationPath: String =
        (FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path)
        ?? NSHomeDirectory()

    @AppStorage("muteLaunchSound") private var muteLaunchSound = false
    @AppStorage("videoNoAudio") private var videoNoAudio = false
    @AppStorage(VideoFormat.key) private var videoFormat = VideoFormat.mp4.rawValue
    @AppStorage(AudioFormat.key) private var audioFormat = AudioFormat.mp3.rawValue
    @AppStorage("downloadMode") private var downloadMode = "video"      // video | audio — what «Скачать» saves
    @AppStorage("lastSeenChangelogVersion") private var lastSeenChangelogVersion = ""
    @AppStorage("appearance") private var appearance = "auto"   // auto (the system's) | light | dark
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var languageSettings = LanguageSettings.shared   // unused directly — just
                                                                 // makes SwiftUI re-render this view (and
                                                                 // every tr()/trf() call in it) when the
                                                                 // language changes anywhere in the app.

    @State private var urlString = ""
    @State private var qualityCheckWork: DispatchWorkItem?
    @State private var fileMissingNote = false
    @State private var lastSeenPasteboardChange = -1
    /// Clipboard state when a link went into the queue — that same link must
    /// not be pasted back into the freshly emptied field.
    @State private var clipboardChangeAtQueue = -1
    @StateObject private var reports = ManualReports()
    @State private var runStartTime: Date?
    @State private var batchStartTime: Date?
    @State private var batchElapsed: TimeInterval = 0

    // 0 = «Максимальное»; otherwise a height in px.
    @AppStorage("qualityHeight") private var qualityHeight = 0

    /// «850 КБ», «1,4 МБ», «38 МБ», «1,25 ГБ» — never «0 МБ» for something small.
    static func formatBytes(_ bytes: Int64) -> String {
        let parts = formatBytesParts(bytes)
        return parts.number + " " + parts.unit
    }

    /// The number and the unit apart, so that «10 из 558 МБ» can say the unit once.
    static func formatBytesParts(_ bytes: Int64) -> (number: String, unit: String) {
        let mb = Double(bytes) / 1_000_000
        func localized(_ text: String) -> String {
            LanguageSettings.shared.language.usesDecimalComma ? text.replacingOccurrences(of: ".", with: ",") : text
        }
        if mb >= 1000 { return (localized(String(format: "%.2f", mb / 1000)), tr("ГБ")) }
        if mb >= 10 { return (String(format: "%.0f", mb), tr("МБ")) }
        if mb >= 1 { return (localized(String(format: "%.1f", mb)), tr("МБ")) }
        return (String(format: "%.0f", bytes <= 0 ? 0 : max(1, Double(bytes) / 1000)), tr("КБ"))
    }

    /// «10 из 558 МБ» (the unit once when it is the same for both).
    static func progressAmounts(done: Int64, total: Int64, estimated: Bool = false) -> String {
        let d = formatBytesParts(done), t = formatBytesParts(total)
        let totalLabel = (estimated ? "≈ " : "") + "\(t.number) \(t.unit)"
        let text = d.unit == t.unit ? "\(d.number) " + tr("из") + " " + totalLabel
                                    : "\(d.number) \(d.unit) " + tr("из") + " " + totalLabel
        return text
    }

    private var destinationURL: URL { URL(fileURLWithPath: destinationPath) }

    /// File extensions that mean "this is a file, not a domain" when they
    /// show up where a TLD would be (bare filenames people paste by mistake).
    private static let nonDomainExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "bmp", "tiff", "heic", "svg",
        "mp4", "mov", "avi", "mkv", "webm", "flv", "wmv", "m4v",
        "mp3", "wav", "aac", "flac", "m4a", "ogg",
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf",
        "zip", "rar", "7z", "tar", "gz",
    ]

    /// Returns the parsed URL for anything that plausibly points at a video
    /// page — a full http(s) link, or the shorthand people actually
    /// type/paste, like "www.site.com/…" or a bare "site.com/…" with no
    /// scheme at all — nil otherwise.
    private static func urlIfPlausible(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }

        let hasHTTPScheme = URL(string: trimmed)
            .flatMap(\.scheme)
            .map { $0.lowercased() == "http" || $0.lowercased() == "https" } ?? false
        let candidate = hasHTTPScheme ? trimmed : "https://" + trimmed

        guard let url = URL(string: candidate),
              let host = url.host, host.contains("."), !host.contains("_"),
              let tld = host.split(separator: ".").last.map(String.init),
              tld.count >= 2, tld.allSatisfy({ $0.isLetter }),
              !nonDomainExtensions.contains(tld.lowercased())
        else { return nil }
        return url
    }

    static func isPlausibleURLString(_ raw: String) -> Bool {
        urlIfPlausible(raw) != nil
    }


    /// The line under a link field — the same in every window that has one.
    static func linkHint(_ raw: String) -> (text: String, color: Color)? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard let url = urlIfPlausible(raw) else {
            return (tr("Кажется, это не ссылка: проверь, что скопировалось"), .red)
        }
        if isBareHomepage(url) { return (tr("Вставь ссылку на конкретное видео или плейлист"), .red) }
        if SupportedSites.isKnown(host: url.host ?? "") { return (tr("Сайт есть в списке поддерживаемых ✅"), .green) }
        return (tr("Сайта нет в списке. Попробуем скачать видео"), .orange)
    }

    static func isBareHomepage(_ url: URL) -> Bool {
        SupportedSites.isKnown(host: url.host ?? "") && url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty && (url.query?.isEmpty ?? true)
    }

    /// True when the link is usable and not just a site's front page — worth looking up its qualities.
    static func isCheckable(_ raw: String) -> Bool {
        guard let url = urlIfPlausible(raw) else { return false }
        return !isBareHomepage(url)
    }

    private var canDownload: Bool {
        Self.isCheckable(urlString)
        && updateChecker.installState == .idle
        && manager.toolsReady
    }

    /// `ViewThatFits(in: .vertical)` was tried here to pick a roomy layout
    /// vs. a tighter one before falling back to scrolling — it turned out to
    /// misjudge whether the tighter layout actually fits (confirmed by an
    /// actual clipped footer in testing), so it's not safe to rely on. A
    /// plain ScrollView is the one approach that's provably correct: nothing
    /// is ever cut off, whatever the window height, at the cost of an
    /// occasional scroll when a window is unusually short.
    var body: some View {
        ScrollView {
            mainContent(spacing: 16)
                .background(AlwaysVisibleScroller())
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                })
        }
        .onPreferenceChange(ContentHeightKey.self) { windowFitter.fit(toContent: $0) }
        .onPreferenceChange(UpdateBarShiftKey.self) { updateBarShift = $0 }
        .overlay(alignment: .topTrailing) {
            // The centre of the icon is 22.5 pt from the window's edge: exactly under the sun / moon.
            // With the update bar above everything, it stays beside the logo as before (the bar pushes both down).
            GitHubLinkButton().padding(.top, 8 + updateBarShift).padding(.trailing, 12.5)
        }
        .modifier(MenuWindowOpeners(manager: manager, urlString: $urlString))
        .toolbar {
            // Keep the five actions together, with the theme icon aligned above GitHub.
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) {
                    // Hiding the shared background also removes its 4 pt outer inset.
                    toolbarButtons.padding(.trailing, 4)
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) { toolbarButtons }
            }
            #else
            ToolbarItem(placement: .primaryAction) { toolbarButtons }
            #endif
        }
        .background(WindowAccessor { window in
            guard windowFitter.window !== window else { return }
            windowFitter.window = window
            // No full-screen / zoom button: this window is small by design.
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.collectionBehavior.insert(.fullScreenNone)
            applyInitialWindowSize(to: window)
            MainWindow.shared.attach(window)
        })
        .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            guard !MainWindow.shared.didStart else { return }
            MainWindow.shared.didStart = true
            // A specific resolution picked in a past probe (persisted across
            // launches) has no matching option until this video is probed
            // too — reset it so the picker shows "Максимально доступное"
            // instead of appearing blank.
            if qualityHeight != 0, !manager.availableHeights.contains(qualityHeight) {
                qualityHeight = 0
            }
            AdvancedSettingsPanel.shared.manager = manager
            AdvancedSettingsPanel.shared.updateChecker = updateChecker
            queue.attach(manager)
            if queue.batchActive && queue.hasRunningDownloads { batchStartTime = Date() }
            Cleanup.checkOnLaunch(queue: queue)
            manager.refreshTools()
            manager.autoUpdateToolsIfDue()
            applyAppearance()
            updateChecker.check()
            playLaunchSound()
            fillURLFromClipboard()
            DispatchQueue.main.async {
                runLaunchWindowSequenceWhenActive()
            }
            #if SCORPENA_TEST
            TestHooks.run(queue: queue, destination: destinationURL)
            #endif
        }
        .onChange(of: appearance) { _ in applyAppearance() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            fillURLFromClipboard()
            updateChecker.check()
        }
        .onChange(of: manager.progress) { _ in updateDockProgress() }
        .onReceive(manager.$phase) { phase in
            if phase == .running { reports.beginDownload() }
        }
        .onChange(of: queue.batchDone) { _ in updateDockProgress() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if queue.batchActive { updateDockProgress() }
        }
        .onChange(of: manager.isRunning) { running in
            updateDockProgress()
            runStartTime = running ? Date() : nil
        }
        .onChange(of: queue.items.count) { _ in updateDockProgress() }
        .onChange(of: queue.running.count) { _ in updateDockProgress() }
        .onChange(of: queue.batchActive && queue.hasRunningDownloads) { downloading in
            let now = Date()
            if queue.batchActive, let start = batchStartTime { batchElapsed += now.timeIntervalSince(start) }
            batchStartTime = downloading ? now : nil
        }
        .onChange(of: queue.batchActive) { active in
            if !active { batchElapsed = 0 }
        }
    }

    /// A new version of the app: blue text (like the links), one thin line under it, «Обновить» and a cross for «not now».
    private var updateBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Text(trf("Вышла новая версия %@", updateChecker.latestVersion ?? ""))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color(nsColor: .linkColor))   // the same blue as the links at the bottom
                Spacer(minLength: 8)
                Button(tr("Обновить")) {
                    updateChecker.startUpdate()
                }
                .buttonStyle(SoftPillStyle(compact: true))
                .disabled(updateChecker.installState != .idle)
                Button {
                    dismissedUpdate = updateChecker.latestVersion
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tr("Позже"))
                .accessibilityLabel(tr("Позже"))
                .disabled(updateChecker.installState != .idle)
            }
            Divider()
        }
        .frame(maxWidth: 560)
    }

    private var toolbarButtons: some View {
        HStack(spacing: 0) {
            toolbarButton("queue", title: tr("Очередь загрузок"), count: queue.pendingCount) {
                DownloadsPanel.shared.show(manager: manager, tab: .queue) { picked in urlString = picked }
            }
            toolbarButton("history", title: tr("История скачиваний")) {
                DownloadsPanel.shared.show(manager: manager, tab: .history) { picked in urlString = picked }
            }
            toolbarButton("scissors", title: tr("Вырезать фрагмент")) {
                TrimPanel.shared.show()
            }
            toolbarButton("settings", title: tr("Дополнительно")) {
                AdvancedSettingsPanel.shared.show(manager: manager)
            }
            toolbarButton(colorScheme == .dark ? "sun" : "moon", title: tr("Светлая / тёмная тема")) {
                appearance = (colorScheme == .dark) ? "light" : "dark"
            }
        }
        .fixedSize()
    }

    private func toolbarButton(_ icon: String, title: String, count: Int = 0,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ToolbarIcon(name: icon, dimension: 20)
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text("\(count)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .background(Capsule().fill(Color.red))
                            .fixedSize()
                            .offset(x: 8, y: -6)
                            .allowsHitTesting(false)
                    }
                }
                // Each hit target owns half of the 8 pt gap, including the outer edges.
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private func mainContent(spacing: CGFloat) -> some View {
        VStack(spacing: 18) {
            if updateChecker.updateAvailable && dismissedUpdate != updateChecker.latestVersion {
                updateBar.background(GeometryReader { proxy in
                    Color.clear.preference(key: UpdateBarShiftKey.self, value: proxy.size.height + 18)
                })
            }
            brandRow
            VStack(spacing: 14) {
                urlField
                formatRow
                settingsLine
            }
            .frame(maxWidth: 560)
            progressSection
                .frame(maxWidth: 560)
            if let pending = reports.retryable {
                HStack(spacing: 8) {
                    Text(tr("Не удалось отправить отчёт")).font(.caption)
                    Button(tr("Повторить")) { reports.retry(pending) }
                }
            }
            if manager.needsFullDiskAccess || showAccessHint { fullDiskAccessBanner }
            if !manager.toolsReady { missingToolsBanner }
            footer
        }
        .padding(EdgeInsets(top: 22, leading: 28, bottom: 20, trailing: 28))
        .frame(maxWidth: .infinity, alignment: .top)
    }

    /// Creating and ordering-front a new `NSWindow` (the language picker,
    /// "what's new") *before* the app has actually finished becoming the
    /// active app can leave that window self-reporting as visible/key while
    /// the WindowServer never actually composites it on screen — seen
    /// directly while testing a cold, first-ever launch (Gatekeeper's
    /// "downloaded from the internet" flow makes launch slower and less
    /// predictable than a plain local relaunch). Waiting for
    /// `didBecomeActiveNotification` when the app isn't active yet sidesteps
    /// the race instead of assuming `onAppear` already means it's safe.
    private func runLaunchWindowSequenceWhenActive() {
        guard NSApp.isActive else {
            var observer: NSObjectProtocol?
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                if let observer { NotificationCenter.default.removeObserver(observer) }
                runLaunchWindowSequenceNow()
            }
            return
        }
        runLaunchWindowSequenceNow()
    }

    private func runLaunchWindowSequenceNow() {
        if let result = updateChecker.takeLaunchResult() {
            UpdatePanel.shared.show(result, onClosed: { continueLaunchWindowSequence() })
        } else {
            continueLaunchWindowSequence()
        }
    }

    private func continueLaunchWindowSequence() {
        if LanguagePickerPanel.shouldShowOnLaunch {
            LanguagePickerPanel.shared.show(onDismiss: { showWhatsNewIfNeeded() })
        } else {
            showWhatsNewIfNeeded()
        }
    }

    /// The user's preferred window shape. Resizing afterwards is completely
    /// free (no locked aspect ratio) — this only picks the size the window
    /// opens at.
    static let preferredWindowSize = NSSize(width: 640, height: 470)

    /// Sizes the window once at launch to `preferredWindowSize`, scaled down
    /// to fit a smaller screen if needed. The aspect ratio always wins over
    /// the literal pixel size, so it never overflows a small display.
    /// Resizing afterwards is completely free and is never remembered
    /// across launches — every launch opens at the same size on purpose.
    private func applyInitialWindowSize(to window: NSWindow) {
        // Matches the fix already applied to every other window in the app
        // (InfoPanel, AdvancedSettingsPanel, etc.) — macOS silently persists
        // and later restores this window's frame on its own otherwise,
        // fighting whatever size we set here.
        window.isRestorable = false

        var target = Self.preferredWindowSize
        if let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let margin: CGFloat = 60
            let scale = min(1, (visible.width - margin) / target.width, (visible.height - margin) / target.height)
            if scale < 1 {
                target = NSSize(width: target.width * scale, height: target.height * scale)
            }
        }

        // Use the same content size as the SwiftUI scene, excluding the title bar.
        window.setContentSize(target)
        windowFitter.setBase(contentHeight: window.contentLayoutRect.height)
    }

    /// Draws a thin progress bar over the app's Dock icon while a download runs.
    private func updateDockProgress() {
        if queue.batchActive {
            // Several downloads: the bar shows the whole list, not the one on the main window.
            NSApp.dockTile.contentView = DockProgressView(progress: queue.batchFraction())
        } else if manager.isRunning {
            NSApp.dockTile.contentView = DockProgressView(progress: manager.progress)
        } else {
            NSApp.dockTile.contentView = nil
        }
        NSApp.dockTile.badgeLabel = queue.badgeLabel
        NSApp.dockTile.display()
    }

    /// Plays a short sound once, when the app first launches.
    private func playLaunchSound() {
        guard !muteLaunchSound,
              let url = Bundle.main.url(forResource: "AppLaunch", withExtension: "mp3"),
              let player = try? AVAudioPlayer(contentsOf: url)
        else { return }
        player.prepareToPlay()
        player.play()
        launchSoundPlayer = player   // keep a strong ref while it plays
    }

    /// Shows the "what's new" panel once per version, right after an update.
    /// `lastSeenChangelogVersion` is only written once the user actually
    /// clicks the button under the list (`onAcknowledge`) — not the instant
    /// `.show()` is called — so if the window is ever created but somehow
    /// never reaches the user (any future rendering hiccup, a launch that
    /// gets interrupted, …), it simply shows again next launch instead of
    /// silently burning its one chance.
    private func showWhatsNewIfNeeded() {
        guard let version = Self.appVersionString, version != lastSeenChangelogVersion,
              Self.opensChangelogOnLaunch(version)
        else {
            offerUnfinishedDownload()
            return
        }
        WhatsNewPanel.shared.show(version: version, closeTitle: tr("Круто"), onAcknowledge: {
            lastSeenChangelogVersion = version
            offerUnfinishedDownload()
        })
    }

    /// The last session ended in the middle of a download (paused, or the app
    /// was closed): offer to carry on — yt-dlp continues from the partial file.
    private func offerUnfinishedDownload() {
        guard !manager.isRunning, !manager.isPaused, manager.toolsReady,
              let saved = UnfinishedDownload.saved else { return }
        // The queue brought it back by itself — nothing to ask.
        if DownloadQueue.shared.restoredURLs.contains(saved.url) {
            UnfinishedDownload.clear()
            return
        }
        let alert = NSAlert()
        alert.messageText = tr("Скачивание не закончилось")
        alert.informativeText = tr("Скачивание прервалось. Продолжить?")
        alert.addButton(withTitle: tr("Продолжить"))
        alert.addButton(withTitle: tr("Не нужно"))
        if alert.runModal() == .alertFirstButtonReturn {
            urlString = saved.url
            queue.submit(QueuedDownload(url: saved.url, destination: URL(fileURLWithPath: saved.destination),
                                        maxHeight: saved.maxHeight, audioOnly: saved.audioOnly, stripAudio: saved.stripAudio,
                                        videoFormat: VideoFormat(rawValue: saved.videoFormat) ?? .mp4,
                                        audioFormat: AudioFormat(rawValue: saved.audioFormat) ?? .mp3, section: saved.section,
                                        resumedFromSaved: true, exactHeight: saved.exactHeight,
                                        workspaceID: saved.workspaceID, restartID: saved.restartID ?? UUID()))
        } else {
            UnfinishedDownload.clear()
        }
    }

    /// Drops a link from the clipboard into the field: always when the
    /// clipboard has changed since we last looked (so a freshly copied link
    /// replaces the previous one), and, as before, when the field is empty.
    /// An unchanged clipboard never overwrites what's already typed.
    private func fillURLFromClipboard() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != clipboardChangeAtQueue else { return }
        let clipboardIsNew = pasteboard.changeCount != lastSeenPasteboardChange
        lastSeenPasteboardChange = pasteboard.changeCount

        let fieldIsEmpty = urlString.trimmingCharacters(in: .whitespaces).isEmpty
        guard clipboardIsNew || fieldIsEmpty else { return }

        // Copying an image (e.g. "Copy Image" in a browser) often also puts
        // the image's own URL on the pasteboard as plain text — that's not
        // a video link, so skip auto-fill entirely when there's image data.
        guard !pasteboard.canReadItem(withDataConformingToTypes: ["public.image"]) else { return }
        guard let clip = pasteboard.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isPlausibleURLString(clip),
              clip != urlString
        else { return }
        urlString = clip
    }

    // MARK: Appearance

    private func applyAppearance() {
        switch appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":  NSApp.appearance = NSAppearance(named: .darkAqua)
        default:      NSApp.appearance = nil
        }
    }

    private static let appVersionString: String? =
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

    /// Releases with a summary use the success dialog. If there are also
    /// highlights, the summary is a separate closing line below them.
    static let updateSummaries: [String: String] = [
        "4.0": "Повышена стабильность работы и исправлены ошибки.",
        "3.3": "Повышена стабильность работы и исправлены ошибки.",
        "3.2.7": "Повышена стабильность работы и исправлены ошибки.",
        "3.2.8": "Исправлен критический баг с обновлением.",
    ]

    static func opensChangelogOnLaunch(_ version: String) -> Bool {
        changelog[version] != nil && updateSummaries[version] == nil
    }

    /// The Help menu and the version in About still open the release notes.
    static func changelogItems(for version: String) -> [String] {
        if let items = changelog[version] { return items }
        if let summary = updateSummaries[version] { return [summary] }
        return []
    }

    static func changelogFooter(for version: String) -> String? {
        changelog[version] == nil ? nil : updateSummaries[version]
    }

    /// A festive heading (and a line under it) shown above the list for versions that have one.
    static let changelogHeadlines: [String: (intro: String, name: String, subtitle: String)] = [
        "3.1.1": ("Встречайте! Новое название и новый дизайн!",
                  "Scorpena – video downloader",
                  "Новый облик, новые возможности, и всё работает лучше и быстрее, чем раньше."),
        "3.1": ("Встречайте! Новое название и новый дизайн!",
                "Scorpena – video downloader",
                "Новый облик, новые возможности, и всё работает лучше и быстрее, чем раньше."),
        "3.0": ("Встречайте! Теперь у программы есть название!",
                "Scorpena – video downloader",
                "Новый облик, новые возможности, и всё работает лучше, чем раньше."),
    ]

    /// A thin line after this many items, to set a fix apart from the rest of the list.
    static let changelogDividerAfter: [String: Int] = ["3.1.1": 1]

    /// A call to action shown under the list, highlighted so it isn't missed.
    static let changelogCallouts: [String: String] = [:]

    /// Lines starting with «## » are section headings (Новое / Улучшения / Исправлено), the rest are bullets.
    static let changelog: [String: [String]] = [
        "4.0": [
            "**Обрезка видео** с компьютера без интернета.",
            "**Сохранение нескольких фрагментов** за один раз.",
            "**Извлечение звука** из видео на Mac в MP3, WAV и M4A.",
            "**Автоматическая проверка звука** при скачивании видео.",
            "**Новая иконка** Scorpena.",
            "И ещё множество полезных улучшений.",
        ],
        "3.3": [
            "Масштабирование шкалы времени для точной обрезки видео.",
            "Изменение порядка загрузок перетаскиванием.",
            "И ещё множество полезных улучшений.",
        ],
        "3.2.6": [
            "**Крупные исправления** и небольшие улучшения.",
        ],
        "3.2.5": [
            "**Крупные исправления** и небольшие улучшения.",
        ],
        "3.2.4": [
            "**Исправления и улучшения:** устранение ошибок, повышение стабильности",
        ],
        "3.2.3": [
            "## Улучшения",
            "**Обновление программы:** заметная полоса с кнопкой «Обновить» вверху окна",
            "**Настройки:** раздел «Обновления». Обновление программы и обновление внутренних инструментов теперь разделены",
            "**Меню:** упрощённый состав пунктов, сочетания клавиш работают",
            "**Исправления и улучшения:** устранение ошибок, повышение стабильности",
        ],
        "3.2.2": [
            "## Внеплановое обновление",
            "Исправление критических ошибок",
            "## Новое",
            "**Вырезание фрагмента:** скачивание части видео по отметкам начала и конца, управление клавишами",
            "**Очередь загрузок:** одновременное скачивание нескольких видео, пауза, сохранение очереди при закрытии программы",
            "**Языки и тема:** русский, английский, китайский, хинди, испанский, светлая и тёмная тема",
            "**Открытие папки:** автоматически после загрузки, включается в настройках",
            "## Улучшения",
            "**История:** длительность видео, время скачивания, удаление записей",
            "**Плейлисты:** скачивание в отдельную папку",
            "**Качество:** определение сразу после вставки ссылки",
            "**Значки и окна:** новые значки, закрытие на Esc",
            "## Исправлено",
            "**Ограничение скорости:** смена во время скачивания больше не сбрасывает загрузку",
            "**Стабильность:** общие улучшения",
        ],
        "3.2.1": [
            "## Новое",
            "Ножницы: вырезание нужного куска видео, ввод времени вручную, навигация клавишами",
            "## Исправлено",
            "Общие улучшения стабильности",
        ],
        "3.2": [
            "## Новое",
            "Ножницы: вырезание нужного куска видео, ввод времени вручную, навигация клавишами",
            "Пять языков: русский, английский, китайский, хинди, испанский",
            "Светлая и тёмная тема",
            "Галочка «Открывать папку после загрузки»",
            "## Улучшения",
            "Ссылки на видео можно вставлять прямо в окне очереди, как на главной",
            "В истории видно, сколько длится видео и когда его скачали, записи можно удалять",
            "Плейлист скачивается в свою папку",
            "Качество определяется, как только вставишь ссылку",
            "Полоса скачивания больше не дёргается, рядом написано, сколько уже скачано",
            "Новые значки, окна закрываются на Esc",
            "## Исправлено",
            "Полоса скачивания больше не замирает и не идёт назад",
            "Если поменять скорость во время скачивания, оно не сбрасывается",
            "Для звука больше не показывается качество видео",
            "Общие улучшения стабильности",
        ],
        "3.1.1": [
            "Исправлена ошибка при скачивании, когда мешает VPN или нет интернета.",
            "Можно качать несколько видео сразу.",
            "Скачивание плейлистов.",
            "Новое окно «Загрузки»: очередь и история в одном месте.",
            "Очередь и пауза запоминаются при закрытии программы.",
            "Теперь доступен выбор формата видео и звука.",
            "Скачивание и проверка качества стали гораздо быстрее.",
            "Ограничение скорости скачивания. (нажми на шестеренку справа вверху)",
            "Если для видео нужен вход в аккаунт, Scorpena подскажет, что делать.",
            "Напоминание об очистке старой истории и недокачанных файлов.",
            "Множество мелких улучшений и исправлений.",
        ],
        "3.1": [
            "Можно качать несколько видео сразу.",
            "Скачивание плейлистов.",
            "Новое окно «Загрузки»: очередь и история в одном месте.",
            "Очередь и пауза запоминаются при закрытии программы.",
            "Теперь доступен выбор формата видео и звука.",
            "Скачивание и проверка качества стали гораздо быстрее.",
            "Ограничение скорости скачивания. (нажми на шестеренку справа вверху)",
            "Если для видео нужен вход в аккаунт, Scorpena подскажет, что делать.",
            "Напоминание об очистке старой истории и недокачанных файлов.",
            "Множество мелких улучшений и исправлений.",
        ],
        "3.0": [
            "Теперь доступен выбор формата видео и звука.",
            "Появилась возможность паузы и докачки видео даже после закрытия программы.",
            "Ограничение скорости скачивания. (нажми на шестеренку справа вверху)",
            "Скачивание и проверка качества стали гораздо быстрее.",
            "Множество мелких улучшений и исправлений.",
        ],
        "2.1": [
            "Обновление программы теперь одной кнопкой (наконец-то).",
            "Встроенный загрузчик обновляется сам.",
            "История скачиваний.",
            "Поправлен баг – новая скопированная ссылка теперь сама заменяет старую.",
            "Анонимные отчёты о сбоях теперь автоматические (отключаются в «Дополнительно»).",
            "Мелкие внутренние улучшения и исправления.",
        ],
        "2.0": [
            "Отдельные кнопки «Скачать видео» и «Скачать звук» вместо одной галочки.",
            "Новая галочка «Скачать видео без звука».",
            "Проверка качества видео — размер файла виден для каждого варианта.",
            "Понимает ссылки в любом виде и предупреждает, если это не похоже на ссылку.",
            "Автоподстановка ссылки из буфера обмена.",
            "Таймер во время скачивания и показ итогового времени в конце.",
            "«Сообщить об ошибке» — если скачивание не удалось, можно одной кнопкой отправить мне отчёт.",
            "Выбор языка (русский/английский) — при первом запуске, и в любой момент в «Дополнительно».",
            "«Дополнительно» — теперь отдельное окно, а не выпадающий список внизу.",
            "«Поделиться» — можно быстро отправить другу ссылку на программу.",
            "Обновление встроенных инструментов — понятный раздел: «Проверить обновление» показывает, есть ли новая версия, кнопка «Обновить» активна только когда реально есть что обновлять.",
            "«Обратная связь» — отдельный раздел: написать вопрос, пожелание или что угодно ещё, по желанию оставив имя и контакт.",
            "Версия программы видна в шапке окна.",
            "Технический журнал скрыт от пользователя.",
            "Мелкие внутренние улучшения и исправления.",
        ],
    ]

    // MARK: Sections

    /// Logo and name, centred. (The version number lives in «О программе».)
    private var brandRow: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 50, height: 50)
            VStack(alignment: .leading, spacing: 0) {
                Text("SCORPENA")
                    .font(.title2.bold())
                Text("video downloader")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The link row plus signature can outgrow a narrow window (more so now
    /// with 4 links) — `ViewThatFits` reflows it onto two lines instead of
    /// letting the single-row HStack overflow and get clipped by the window
    /// edge (there's no horizontal scroll to reveal what got cut off).
    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 14) {
                footerLinks
                Spacer(minLength: 8)
                footerSignature
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 14) { footerLinks }
                footerSignature.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(.caption)
    }

    private var footerLinks: some View {
        Group {
            Button(tr("О программе")) { InfoPanel.about.show() }
                .buttonStyle(.link)
            Button(tr("Правовая информация")) { InfoPanel.legal.show() }
                .buttonStyle(.link)
            Button(tr("Обратная связь")) { InfoPanel.feedback.show() }
                .buttonStyle(.link)
            Button(tr("Поделиться")) { ShareHelper.shared.share(from: shareAnchorView) }
                .buttonStyle(.link)
                .background(ViewAnchor { shareAnchorView = $0 })
            Button(tr("Поддержать")) { DonateLink.open() }
                .buttonStyle(.link)
        }
    }

    private var footerSignature: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text("by Yaroslav Lukyanov")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var urlField: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "link")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                TextField(tr("Вставь ссылку на видео"), text: $urlString)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .disableAutocorrection(true)
                    .onSubmit { if canDownload { startDownload(audioOnly: downloadMode == "audio") } }
                    .onChange(of: urlString) { _ in
                        manager.resetProbe()
                        showAccessHint = false
                        scheduleQualityCheck()
                    }
                Button {
                    startDownload(audioOnly: downloadMode == "audio")
                } label: {
                    // Dark pill with light text when it can be pressed; a soft grey
                    // pill with clearly readable grey text when it can't.
                    Text(tr("Скачать"))
                        .fontWeight(.medium)
                        .foregroundColor(canDownload ? Color(nsColor: .windowBackgroundColor) : Color.secondary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8)
                            .fill(canDownload ? Color.primary : Color.primary.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(!canDownload)
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))

            // Always renders (blank when not applicable) so this row's
            // height is reserved up front — showing/hiding it used to shove
            // everything below it up and down as you typed.
            let hint = Self.linkHint(urlString)
            HStack(spacing: 10) {
                Text(hint?.text ?? " ")
                    .foregroundStyle(hint?.color ?? .secondary)
                    .opacity(hint == nil ? 0 : 1)
                    .layoutPriority(1)
                if let playlistStatus { Text(retranslated(playlistStatus) ?? playlistStatus).foregroundStyle(.secondary) }
                Text(manager.probedTitle.map { "▸ \($0)" } ?? " ")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .opacity(manager.probedTitle == nil ? 0 : 1)
                Spacer(minLength: 0)
            }
            .font(.caption)
        }
    }

    /// One choice for the whole download: pick a video container or an audio
    /// format, and «Скачать» saves exactly that.
    private var formatRow: some View {
        return HStack(spacing: 20) {
            FormatSegments(title: tr("Видео"),
                           options: VideoFormat.allCases.map { ($0.rawValue, $0.title) },
                           selected: videoFormat,
                           active: downloadMode == "video",
                           disabled: false) { picked in
                videoFormat = picked
                downloadMode = "video"
            }
            FormatSegments(title: tr("Звук"),
                           options: AudioFormat.allCases.map { ($0.rawValue, $0.title) },
                           selected: audioFormat,
                           active: downloadMode == "audio",
                           disabled: false) { picked in
                audioFormat = picked
                downloadMode = "audio"
            }
        }
    }

    /// The qualities of a link are looked up by themselves, a moment after it is pasted or typed
    /// (the wait is so that half-typed links aren't checked).
    private func scheduleQualityCheck() {
        qualityCheckWork?.cancel()
        guard Self.isCheckable(urlString), PlaylistLink.detect(urlString)?.hasVideo != false else {
            TrimModel.cancelPrefetch()
            return
        }
        let link = urlString
        let work = DispatchWorkItem {
            guard urlString == link else { return }
            TrimModel.prefetch(link, using: manager)
            if manager.availableHeights.isEmpty, !manager.isProbing { manager.probeQuality(urlString: link) }
        }
        qualityCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private var folderName: String {
        let name = URL(fileURLWithPath: destinationPath).lastPathComponent
        return name.isEmpty ? destinationPath : name
    }

    /// Quality · folder · "no audio" in one quiet line. Downloading never
    /// requires any of it — «Скачать» works straight off the link.
    private var settingsLine: some View {
        return HStack(spacing: 8) {
            // Sound only has no picture: no «без звука» and no quality to choose.
            if downloadMode != "audio" {
                Toggle(tr("без звука"), isOn: $videoNoAudio)
                    .toggleStyle(.checkbox)
                Text("·")
                if PlaylistLink.detect(urlString)?.hasVideo != false {
                    QualityPicker(manager: manager, stripAudio: videoNoAudio, height: $qualityHeight)
                    Text("·")
                }
            }
            Button { chooseFolder() } label: {
                Text(tr("Папка:") + " " + folderName)
            }
            .buttonStyle(.plain)
            .help(destinationPath)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var progressSection: some View {
        if let waiting = queue.running.first(where: { $0.manager.needsFolder }) {
            VStack(alignment: .leading, spacing: 5) {
                if queue.batchActive { batchProgressSection }
                Text(DestinationPicker.recoveryMessage(for: waiting.manager))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                if !waiting.manager.waitingForDisk {
                    Button(DestinationPicker.recoveryButton) { DestinationPicker.recover(waiting.manager) }
                        .buttonStyle(SoftPillStyle(compact: true))
                }
            }
        } else if queue.batchActive {
            batchProgressSection
        } else {
            singleProgressSection
        }
    }

    /// Several downloads at once: one common bar and a line that opens the queue.
    private var batchProgressSection: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            VStack(alignment: .leading, spacing: 4) {
                SmoothBar(value: queue.batchFraction())
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    let timer = batchStartTime.map { Self.elapsedText(batchElapsed + context.date.timeIntervalSince($0)) + " · " }
                    Text((timer ?? "") + queue.batchStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 8)
                    Button(tr("Открыть очередь")) {
                        DownloadsPanel.shared.show(manager: manager, tab: .queue) { picked in urlString = picked }
                    }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundColor(.accentColor)
                        .fixedSize()
                }
            }
        }
    }

    /// «45 с» up to a minute, then «2:05».
    private static func elapsedText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return total < 60 ? "\(total) " + tr("с") : String(format: "%d:%02d", total / 60, total % 60)
    }

    private var singleProgressSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if manager.isRunning && manager.indeterminate {
                ProgressView().progressViewStyle(.linear)
            } else {
                SmoothBar(value: manager.progress, creeping: manager.isRunning && !manager.isPaused)
            }
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(manager.statusLine.isEmpty ? " " : manager.statusLine)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                // Only what can be pressed right now: nothing greyed out. While a download
                // runs (or waits) — pause and cancel; afterwards — the file.
                if manager.isRunning || manager.isPaused {
                    if manager.isPaused {
                        Button(tr("Продолжить")) { manager.resume() }
                    } else if manager.pausable {
                        Button(tr("Пауза")) { manager.pause() }
                            .disabled(!manager.canPause)
                    }
                    Button(tr("Отменить")) { manager.cancel() }
                } else if let file = manager.lastDownloadedFile {
                    if fileMissingNote {
                        Text(FileReveal.missingText(folder: false)).foregroundStyle(.red)
                    } else {
                        Button(FileReveal.buttonTitle(folder: false)) {
                            if !FileReveal.show(file) {
                                fileMissingNote = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { fileMissingNote = false }
                            }
                        }
                    }
                }
            }
            .frame(minHeight: 18)
            .buttonStyle(.plain)
            .font(.caption)

            // A running counter under the status line — so a long, quiet
            // wait (transcode, download not yet started)
            // still visibly shows the app is working, not stuck.
            if manager.isRunning, let start = runStartTime {
                TimelineView(.periodic(from: start, by: 1)) { context in
                    Text("\(Int(context.date.timeIntervalSince(start))) " + tr("с"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            // Compares against the same tr() call DownloadManager used to
            // build statusLine, so the match works regardless of language.
            if manager.isRunning && manager.statusLine.hasPrefix(tr("Скачивание сейчас начнётся…")) {
                Text(tr("Программа запрашивает у сайта данные о видео: адреса потоков и способ обхода защиты. Обычно 2–10 секунд."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if manager.isRunning && manager.fragmentedDownload && manager.slowFragmentedSite {
                Text(tr("Сайт отдаёт видео множеством мелких кусков, а не одним файлом. Их приходится качать по очереди, поэтому медленнее обычного. У Vimeo почти всегда так."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if case let .failed(message) = manager.phase {
                DownloadIssueDetails(codes: manager.issue?.countries ?? []) {
                    Text(manager.issue?.text ?? message)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .font(.caption)
                HStack(spacing: 8) {
                    if manager.issue?.restartFromBeginning == true, let id = queue.restartInMainWindow {
                        Button(tr("Скачать заново")) { queue.retry(id) }.controlSize(.small)
                    }
                    if reports.status != .failed {
                        Button {
                            reports.submit(message: message, version: Self.appVersionString ?? "?",
                                           link: manager.isLocalExport ? nil : manager.pendingURL, log: manager.log)
                        } label: {
                            if reports.status == .sending {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(tr("Сообщить об ошибке"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(reports.status != .idle)
                    }

                    if case .sent(let number) = reports.status {
                        Text(trf("Отправлено (обращение №%@). Спасибо!", String(number)))
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                }
            }
        }
    }

    private var fullDiskAccessBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(tr("Нужен доступ к диску"), systemImage: "lock.shield")
                .font(.callout.bold())
            Text(tr("Чтобы программа могла показать сайту, что ты не робот, используя куки."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(tr("Открыть настройки")) { DiskAccessSettings.open() }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.yellow.opacity(0.5)))
    }

    private var missingToolsBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(tr("Внутри программы не хватает файлов"), systemImage: "exclamationmark.triangle")
                .font(.callout.bold())
            Text(tr("Скачай Scorpena заново: все файлы встанут на место, настройки и история сохранятся."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(tr("Открыть страницу загрузки")) {
                if let url = URL(string: "https://github.com/erickkey/Scorpena/releases/latest") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.4)))
    }

    // MARK: Actions

    private func startDownload(audioOnly: Bool) {
        guard Self.isCheckable(urlString) else { return }
        showAccessHint = false
        // Before a probe, the UI only shows "Максимально доступное" — honor
        // that rather than a stale specific height picked in a past probe.
        let effectiveMaxHeight = manager.selectedHeight(qualityHeight)
        let item = QueuedDownload(
            url: urlString.trimmingCharacters(in: .whitespacesAndNewlines),
            destination: destinationURL,
            maxHeight: effectiveMaxHeight,
            audioOnly: audioOnly,
            stripAudio: videoNoAudio && !audioOnly,
            videoFormat: .current,
            audioFormat: .current,
            expectedBytes: manager.expectedSize(height: effectiveMaxHeight, audioOnly: audioOnly, stripAudio: videoNoAudio),
            exactHeight: effectiveMaxHeight != nil)
        // A playlist lookup and its question can outlive the contents of the field.
        if let list = PlaylistLink.detect(item.url) {
            PlaylistFlow.start(list, ytDlp: manager.ytDlpPath, request: item,
                               hooks: .init(status: { text, isError in
                                   playlistStatus = text
                                   if let text, text != tr("Читаю плейлист…") {
                                       DispatchQueue.main.asyncAfter(deadline: .now() + (isError ? 8 : 6)) {
                                           if playlistStatus == text { playlistStatus = nil }
                                       }
                                   }
                               }, safariBlocked: {
                                   if item.matchesInput(urlString) { showAccessHint = true }
                               }, single: { submit(item) }, added: { clearSubmittedLink(item) }))
        } else {
            submit(item)
        }
    }

    private func clearSubmittedLink(_ item: QueuedDownload) {
        guard item.matchesInput(urlString) else { return }
        clipboardChangeAtQueue = NSPasteboard.general.changeCount
        urlString = ""
    }

    private func submit(_ item: QueuedDownload) {
        if queue.isActive(url: item.url, audioOnly: item.audioOnly) {
            playlistStatus = tr("Эта ссылка уже скачивается или стоит в очереди")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { playlistStatus = nil }
            return
        }
        let wasBusy = queue.busyCount > 0
        queue.submitUnlessDownloaded(item) {
            // Behind another download: the link has gone to the queue, so the field
            // is free for the next one.
            if wasBusy { clearSubmittedLink(item) }
        }
    }

    private func chooseFolder() {
        if let url = DestinationPicker.choose(startingAt: destinationURL) { destinationPath = url.path }
    }
}

// MARK: - Resize grip

/// Height of the main column's content, reported up so the window can grow
/// when something (an error message, a banner) makes it taller than the window.
private struct UpdateBarShiftKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A manual open can arrive before SwiftUI has handed us its window, or after
/// the window was closed while another panel kept the application alive.
@MainActor
final class MainWindow {
    static let id = "main"
    static let shared = MainWindow()
    var didStart = false
    private(set) weak var window: NSWindow?
    var openWindow: OpenWindowAction?
    private var pending = false

    func attach(_ window: NSWindow) {
        self.window = window
        if UpdatePanel.shared.phase.blocksUserExit {
            window.standardWindowButton(.closeButton)?.isEnabled = false
        }
        if pending { show() }
    }

    func show() {
        guard let window else {
            if !pending {
                pending = true
                openWindow?(id: Self.id)
            }
            return
        }
        pending = false
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Hands the NSWindow that hosts a SwiftUI view to the caller.
private struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { onWindow(window) } }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { if let window = view.window { onWindow(window) } }
    }
}

/// Keeps the main window exactly as tall as its content: at launch it takes the
/// content's height (so the margin under the footer matches the one above the
/// logo), when the content gets taller (a long error message appears) it grows
/// downward to fit, and it goes back when the extra content is gone. A window
/// the user resized by hand is left alone, and every launch starts the same.
@MainActor
final class MainWindowFitter: ObservableObject {
    weak var window: NSWindow?
    private var baseHeight: CGFloat = 0      // content height the window settled at on launch
    private var fittedHeight: CGFloat = 0    // content height we set when growing (0 = not grown)
    private var latestNeeded: CGFloat = 0
    private var launchFitDone = false

    func setBase(contentHeight: CGFloat) {
        baseHeight = contentHeight
        fittedHeight = 0
        launchFitDone = false
        fit(toContent: latestNeeded, animated: false)
    }

    func fit(toContent needed: CGFloat, animated: Bool = true) {
        latestNeeded = needed
        guard let window, baseHeight > 0, needed > 0, !launchFitDone || window.isVisible else { return }
        let current = window.contentLayoutRect.height
        let chrome = window.frame.height - current
        let visibleHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height

        func clamped(_ height: CGFloat) -> CGFloat {
            guard let visibleHeight else { return height }
            return min(height, visibleHeight - chrome - 10)
        }

        if !launchFitDone {
            // First fit after launch: exactly the content's height, up or down.
            launchFitDone = true
            let target = clamped(needed)
            baseHeight = target
            if abs(target - current) > 1 { resize(window, to: target, chrome: chrome, animated: false) }
            window.centerExactlyOnScreen()
            return
        }

        var target: CGFloat
        if needed > current + 1 {
            target = needed
        } else if fittedHeight > 0, abs(current - fittedHeight) < 2, needed < current - 1 {
            target = max(needed, baseHeight)
        } else {
            return
        }
        target = clamped(target)
        guard abs(target - current) > 1, !(needed > current + 1 && target < current) else { return }
        resize(window, to: target, chrome: chrome, animated: animated)
        fittedHeight = target > baseHeight + 1 ? target : 0
    }

    /// Changes the height keeping the window's top edge where it is.
    private func resize(_ window: NSWindow, to contentHeight: CGFloat, chrome: CGFloat, animated: Bool) {
        var frame = window.frame
        let top = frame.maxY
        frame.size.height = contentHeight + chrome
        frame.origin.y = top - frame.size.height
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame, frame.minY < visible.minY {
            frame.origin.y = visible.minY
        }
        window.setFrame(frame, display: true, animate: animated)
    }
}

/// A small segmented control (title + options). Only the group that holds the
/// current download choice shows its selection.
struct FormatSegments: View {
    let title: String
    let options: [(id: String, label: String)]
    let selected: String
    let active: Bool
    let disabled: Bool
    let onPick: (String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 0) {
                ForEach(options, id: \.id) { option in
                    let isOn = active && option.id == selected
                    Text(option.label)
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .foregroundStyle(isOn ? Color.primary : Color.secondary)
                        .background(RoundedRectangle(cornerRadius: 6).fill(isOn ? Color(nsColor: .textBackgroundColor) : Color.clear))
                        .contentShape(Rectangle())
                        .onTapGesture { if !disabled { onPick(option.id) } }
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.08)))
        }
        .opacity(disabled ? 0.45 : 1)
    }
}

// MARK: - Dock icon progress bar

/// Redraws the app icon with a thin progress bar along the bottom, the way
/// Finder/Safari show ongoing downloads in the Dock.
private final class DockProgressView: NSView {
    private let progress: Double

    init(progress: Double) {
        self.progress = progress
        super.init(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)

        let barHeight: CGFloat = 14
        let inset: CGFloat = 10
        let barRect = NSRect(x: inset, y: inset, width: bounds.width - inset * 2, height: barHeight)

        NSColor.black.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: barRect, xRadius: barHeight / 2, yRadius: barHeight / 2).fill()

        let fillWidth = max(0, min(1, progress)) * barRect.width
        if fillWidth > 1 {
            let fillRect = NSRect(x: barRect.minX, y: barRect.minY, width: fillWidth, height: barHeight)
            NSColor.systemGreen.setFill()
            NSBezierPath(roundedRect: fillRect, xRadius: barHeight / 2, yRadius: barHeight / 2).fill()
        }
    }
}

// MARK: - Info windows (О программе / Правовая информация)

extension NSWindow {
    /// `NSWindow.center()` deliberately sits a bit above true screen centre
    /// (Apple's HIG placement for dialogs) — this pins it to the exact
    /// geometric centre of the screen instead, matching the main window.
    func centerExactlyOnScreen() {
        guard let screen = self.screen ?? NSScreen.main else {
            center()
            return
        }
        let screenFrame = screen.visibleFrame
        let x = screenFrame.midX - frame.width / 2
        let y = screenFrame.midY - frame.height / 2
        setFrameOrigin(NSPoint(x: x, y: y))
    }
}

/// A reusable window shown centred on the screen.
final class InfoPanel {
    static let about = InfoPanel(title: "О программе", size: NSSize(width: 480, height: 600)) {
        AnyView(AboutView(onClose: $0))
    }
    static let legal = InfoPanel(title: "Правовая информация", size: NSSize(width: 520, height: 640)) {
        AnyView(LegalView(onClose: $0))
    }
    static let feedback = InfoPanel(title: "Обратная связь", size: NSSize(width: 480, height: 400)) {
        AnyView(FeedbackView(onClose: $0))
    }

    private let title: String
    private let size: NSSize
    private let makeContent: (@escaping () -> Void) -> AnyView
    private var window: NSWindow?

    private init(title: String, size: NSSize,
                 makeContent: @escaping (@escaping () -> Void) -> AnyView) {
        self.title = title
        self.size = size
        self.makeContent = makeContent
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let window {
            window.setLocalizedTitle(title)
            window.centerExactlyOnScreen()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(
            rootView: makeContent { [weak self] in self?.window?.close() }
        )
        let win = NSWindow(contentViewController: hosting)
        win.styleMask = [.titled, .closable]
        win.setLocalizedTitle(title)
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        win.setContentSize(size)
        win.centerExactlyOnScreen()
        win.makeKeyAndOrderFront(nil)
        window = win
    }
}

/// «Дополнительно» — its own window (not an inline expand/collapse) so the
/// main window never needs to resize itself. An inline DisclosureGroup was
/// tried first; macOS doesn't propagate PreferenceKey values out of its
/// disclosed content reliably, so any auto-sizing approach undermeasures,
/// and a hand-tuned constant needed re-tuning by hand on every content
/// change. A separate fixed-size window sidesteps both problems entirely.
final class AdvancedSettingsPanel {
    static let shared = AdvancedSettingsPanel()
    private var window: NSWindow?
    /// Set by the main window, so other windows («О программе») can open this one too.
    weak var manager: DownloadManager?
    /// Set by the main window too: the settings show the app's update state.
    weak var updateChecker: UpdateChecker?

    func show() {
        if let manager { show(manager: manager) }
    }

    func show(manager: DownloadManager) {
        self.manager = manager
        NSApp.activate(ignoringOtherApps: true)
        if let window {
            window.setLocalizedTitle("Дополнительно")
            window.centerExactlyOnScreen()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(
            rootView: AdvancedSettingsView(manager: manager, updateChecker: updateChecker, onClose: { [weak self] in self?.window?.close() })
        )
        let win = NSWindow(contentViewController: hosting)
        win.styleMask = [.titled, .closable]
        win.setLocalizedTitle("Дополнительно")
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        hosting.view.layoutSubtreeIfNeeded()
        win.setContentSize(hosting.view.fittingSize)
        win.centerExactlyOnScreen()
        win.makeKeyAndOrderFront(nil)
        window = win
    }
}

struct AdvancedSettingsView: View {
    @ObservedObject var manager: DownloadManager
    var updateChecker: UpdateChecker?
    var onClose: () -> Void

    @AppStorage("muteChime") private var muteChime = false
    @AppStorage(ChimeVoice.key) private var chimeVoice = ChimeVoice.female.rawValue
    @State private var voicePreview: AVAudioPlayer?
    @AppStorage(DiagnosticReporter.enabledKey) private var sendDiagnostics = true
    @AppStorage("muteLaunchSound") private var muteLaunchSound = false
    @AppStorage(SpeedLimit.key) private var speedStep = SpeedLimit.defaultStep
    @AppStorage(DownloadQueue.openFolderKey) private var openFolderWhenDone = false
    @AppStorage(Cleanup.Reminder.key) private var cleanupReminder = Cleanup.Reminder.weekly.rawValue
    @State private var cleanupNote: String?
    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        VStack(spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 10) {
                    compactCard {
                        VStack(alignment: .leading, spacing: 12) {
                            speedBlock
                            Divider()
                            openFolderBlock
                        }
                    }
                    compactCard {
                        updatesBlock.frame(maxHeight: .infinity, alignment: .topLeading)
                    }
                }.frame(width: 380)
                VStack(spacing: 10) {
                    compactCard { cleanupBlock }
                    compactCard {
                        notificationsBlock.frame(maxHeight: .infinity, alignment: .topLeading)
                    }
                    compactCard { languageBlock }
                    compactCard { diagnosticsBlock }
                }.frame(width: 380)
            }.fixedSize(horizontal: false, vertical: true)
            Button(tr("Закрыть")) { onClose() }
                .buttonStyle(PrimaryPillStyle())
                .keyboardShortcut(.defaultAction)
        }
        .padding(18)
        .fixedSize(horizontal: true, vertical: true)
    }

    private func compactCard<V: View>(@ViewBuilder content: () -> V) -> some View {
        content().padding(.horizontal, 4).card(padding: 11)
    }

    private var notificationsBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading(tr("Уведомления"))
            // ticked = the sound plays (the stored flags say "muted", so they are inverted here)
            switchRow(tr("Звук уведомления о скачивании"), isOn: Binding(get: { !muteChime }, set: { muteChime = !$0 }))
            HStack(spacing: 10) {
                Text(tr("Голос")).font(.callout)
                PillSegments(options: ChimeVoice.allCases.map { ($0.rawValue, $0.title) }, selected: chimeVoice) { picked in
                    chimeVoice = picked
                    if let url = ChimeVoice(rawValue: picked)?.soundURL, let player = try? AVAudioPlayer(contentsOf: url) {
                        player.play()
                        voicePreview = player   // keep a strong ref while it plays
                    }
                }
            }
            .disabled(muteChime)
            .padding(.leading, 20)
            switchRow(tr("Звук запуска приложения"), isOn: Binding(get: { !muteLaunchSound }, set: { muteLaunchSound = !$0 }))
        }
    }

    /// A checkbox with its label.
    private func switchRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.checkbox)
            .font(.callout)
    }

    private var openFolderBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(tr("Открывать папку после загрузки"), isOn: $openFolderWhenDone)
                .toggleStyle(.checkbox)
            Text(tr("Сразу, если одно видео. Когда скачается всё, если плейлист или очередь."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 20)
        }
    }

    private var speedBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeading(tr("Скорость скачивания"))
            HStack(spacing: 12) {
                Slider(value: Binding(get: { Double(speedStep) },
                                      set: { speedStep = Int($0.rounded()) }),
                       in: 0...Double(SpeedLimit.steps.count - 1), step: 1)
                    .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 0) {
                    Text(SpeedLimit.title(step: speedStep))
                        .font(.callout.monospacedDigit())
                    if let note = SpeedLimit.megabytesNote(step: speedStep) {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 125, alignment: .leading)
            }
            .onChange(of: speedStep) { _ in
                for engine in DownloadQueue.shared.managers { engine.speedLimitChanged() }
            }
        }
    }

    private var cleanupBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeading(tr("Напоминание об очистке"))
            HStack(spacing: 0) {
                PillSegments(options: Cleanup.Reminder.allCases.map { ($0.rawValue, $0.title) }, selected: cleanupReminder) {
                    cleanupReminder = $0
                }
                .fixedSize()
                Spacer(minLength: 8)
                Button(tr("Очистить сейчас")) {
                    cleanupNote = nil
                    Cleanup.cleanNow(queue: DownloadQueue.shared) { found in
                        if !found { cleanupNote = DownloadQueue.shared.canRemovePartials ? tr("Чистить пока нечего.") : tr("Проверить недокачанные файлы можно после завершения загрузок") }
                    }
                }
                .buttonStyle(SoftPillStyle(compact: true))
                .fixedSize()
            }
            if let cleanupNote {
                Text(retranslated(cleanupNote) ?? cleanupNote).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// One block for everything that updates: the app itself, and the downloader inside it.
    private var updatesBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading(tr("Обновления"))
            if let updateChecker {
                Text(tr("Обновление программы")).font(.subheadline.weight(.medium))
                AppUpdateBlock(checker: updateChecker)
                Divider()
            }
            Text(tr("Обновление внутренних инструментов")).font(.subheadline.weight(.medium))
            toolsBlock
        }
    }

    private var toolsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("Программа скачивает видео с помощью внутренних инструментов и сама их обновляет. Если видео перестало скачиваться, нажми «Проверить сейчас»."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    manager.checkAndUpdateTools()
                } label: {
                    if manager.isCheckingToolUpdate {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(tr("Проверяю…"))
                        }
                    } else {
                        Text(tr("Проверить сейчас"))
                    }
                }
                .buttonStyle(SoftPillStyle(compact: true))
                .disabled(manager.isRunning || manager.isCheckingToolUpdate)

                if let version = manager.ytDlpVersion {
                    Text(trf("yt-dlp %@", version))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let status = manager.toolUpdateCheckStatus {
                Text(retranslated(status) ?? status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var diagnosticsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeading(tr("Отчёты о сбоях"))
            switchRow(tr("Отправлять разработчику отчёты о сбоях"), isOn: $sendDiagnostics)
                .onChange(of: sendDiagnostics) { _ in DiagnosticReporter.resumeDelivery() }
        }
    }

    private var languageBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeading(tr("Язык"))
            PillSegments(options: AppLanguage.allCases.map { ($0.rawValue, $0.flag + " " + $0.displayName) },
                         selected: languageSettings.language.rawValue) { picked in
                if let language = AppLanguage(rawValue: picked) { languageSettings.language = language }
            }
        }
    }
}

/// Opens the native macOS share sheet with a ready-made "tell a friend"
/// message pointing at the latest GitHub release — the link works no matter
/// which version is current, so it never needs updating per-release.
final class ShareHelper: NSObject, NSSharingServicePickerDelegate {
    static let shared = ShareHelper()
    private var picker: NSSharingServicePicker?

    /// The message goes out in the language of the app (the link is the same for everyone).
    private static var message: String {
        tr("Нашёл удобную программу для Mac: SCORPENA – video downloader. Она скачивает видео и аудио с YouTube, VK, Instagram, TikTok и ещё кучи сайтов в один клик. Вот ссылка на актуальную версию:")
            + " https://github.com/erickkey/Scorpena/releases/latest/download/Scorpena.dmg"
    }

    /// Titles of default services that don't make sense for a short "tell a
    /// friend" message. An allow-list (matching by `isEqual` against
    /// `NSSharingService(named:)` reference instances) was tried first and
    /// silently dropped AirDrop and Messages too — that comparison isn't
    /// reliable across service types — and it can never include Telegram,
    /// WhatsApp, MAX or any other third-party messenger, since those show up
    /// as extension-based services with no `NSSharingService.Name` case to
    /// build a reference from. A deny-list leaves every such app alone.
    private static let deniedTitles: Set<String> = [
        "Заметки", "Напоминания", "Добавить в Заметки", "Добавить в Напоминания",
        "Список для чтения", "Добавить в список для чтения", "Быстрые команды",
        "Notes", "Reminders", "Add to Notes", "Add to Reminders",
        "Reading List", "Add to Reading List", "Freeform", "Shortcuts",
    ]

    /// `anchor` should be the exact view of the "Поделиться" button — the
    /// picker attaches right to it, rather than to a whole-window rect
    /// (which made it pop up wherever AppKit felt like, not over the button).
    func share(from anchor: NSView?) {
        let picker = NSSharingServicePicker(items: [Self.message])
        picker.delegate = self
        self.picker = picker
        if let anchor, anchor.window != nil {
            picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        } else if let window = NSApp.keyWindow, let content = window.contentView {
            // The button's own view is gone (SwiftUI rebuilt it) — open the list where the click was.
            let point = content.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            picker.show(relativeTo: NSRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2),
                        of: content, preferredEdge: .maxY)
        }
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker,
                               sharingServicesForItems items: [Any],
                               proposedSharingServices proposedServices: [NSSharingService]) -> [NSSharingService] {
        let kept = proposedServices.filter { !Self.deniedTitles.contains($0.title) }
        let copyIcon = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil) ?? NSImage()
        let copyService = NSSharingService(title: tr("Скопировать"), image: copyIcon, alternateImage: copyIcon) {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(Self.message, forType: .string)
        }
        return kept + [copyService]
    }
}

/// Exposes the plain NSView backing a SwiftUI view (via `.background(...)`)
/// so AppKit APIs like `NSSharingServicePicker` can anchor to it precisely.
private struct ViewAnchor: NSViewRepresentable {
    let onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onResolve(view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Shown once, the very first time the app ever launches (before "Что
/// нового" or anything else) — bilingual by necessity, since we don't know
/// the user's language preference yet.
final class LanguagePickerPanel {
    static let shared = LanguagePickerPanel()
    private var window: NSWindow?

    /// True only if the language was never explicitly set — `@AppStorage`'s
    /// own default doesn't persist a value, so this stays true until a pick
    /// is made (unlike checking the resolved language against "ru").
    static var shouldShowOnLaunch: Bool {
        UserDefaults.standard.object(forKey: "appLanguage") == nil
    }

    func show(onDismiss: @escaping () -> Void = {}) {
        NSApp.activate(ignoringOtherApps: true)
        let hosting = NSHostingController(
            rootView: LanguagePickerView(onClose: { [weak self] in
                self?.window?.close()
                onDismiss()
            })
        )
        let win = NSWindow(contentViewController: hosting)
        win.styleMask = [.titled]
        win.title = "Scorpena – video downloader"
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        hosting.view.layoutSubtreeIfNeeded()
        win.setContentSize(hosting.view.fittingSize)
        win.centerExactlyOnScreen()
        win.makeKeyAndOrderFront(nil)
        win.centerExactlyOnScreen()
        window = win
    }
}

struct LanguagePickerView: View {
    var onClose: () -> Void

    /// Opens in the language of the Mac (see `AppLanguage.system`); picking another one changes
    /// the window itself at once, so the person sees what they are about to get.
    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        VStack(spacing: 22) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
            Text(tr("Выбери язык"))
                .font(.title3.bold())
            Picker("", selection: $languageSettings.language) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.flag + "  " + language.displayName).tag(language)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 220)
            Button {
                // Even if the offered language is kept as it is, it is now a choice that is remembered.
                UserDefaults.standard.set(languageSettings.language.rawValue, forKey: languageDefaultsKey)
                onClose()
            } label: {
                Text(languageSettings.pickerContinueTitle).frame(width: 150)
            }
            .buttonStyle(PrimaryPillStyle())
            .keyboardShortcut(.defaultAction)
        }
        .padding(30)
        .frame(width: 340)
    }
}

/// «Что нового» — shown once per version, right after an update.
final class WhatsNewPanel {
    static let shared = WhatsNewPanel()
    private var window: NSWindow?

    /// Opens the changelog for `version`. `onAcknowledge` runs only when the
    /// button under the list is pressed (closing with the window's own ✕
    /// doesn't count).
    func show(version: String, closeTitle: String, onAcknowledge: @escaping () -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        window?.close()
        let hosting = NSHostingController(
            rootView: WhatsNewView(version: version, closeTitle: closeTitle, onClose: { [weak self] in
                onAcknowledge()
                self?.window?.close()
            })
        )
        let win = NSWindow(contentViewController: hosting)
        win.styleMask = [.titled, .closable]
        win.title = trf("Список изменений (v.%@)", version)
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        win.setContentSize(NSSize(width: WhatsNewView.windowWidth, height: WhatsNewView.windowHeight(version: version)))
        win.centerExactlyOnScreen()
        win.makeKeyAndOrderFront(nil)
        window = win
    }
}

/// Shared by the update confirmation and the manually opened release notes.
struct ReleaseNotesBody: View {
    @ObservedObject private var languageSettings = LanguageSettings.shared
    let version: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let items = ContentView.changelogItems(for: version)
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if item.hasPrefix("## ") {
                    infoHeading(tr(String(item.dropFirst(3))))
                        .padding(.top, index == 0 ? 0 : 4)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary)
                        Text(plainInfoItem(item)).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if ContentView.changelogDividerAfter[version] == index + 1 {
                    Divider()
                }
            }
            if let footer = ContentView.changelogFooter(for: version) {
                Text(tr(footer))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
        }
    }
}

/// The manually opened list keeps its text left-aligned in a centered column.
private struct WhatsNewList: View {
    @ObservedObject private var languageSettings = LanguageSettings.shared
    let version: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ReleaseNotesBody(version: version)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .center)

            if let callout = ContentView.changelogCallouts[version] {
                HStack(spacing: 12) {
                    Image(systemName: "dock.rectangle")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    Text(tr(callout))
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.13)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.45)))
            }
        }
    }
}

struct WhatsNewView: View {
    let version: String

    /// Logo + the festive heading (three lines) when the version has one, else the plain title.
    static func headerView(_ version: String) -> AnyView {
        if let special = ContentView.changelogHeadlines[version] {
            return AnyView(VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                Text(tr(special.intro))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                // The name stays black; "video downloader" is the quieter half.
                (Text("Scorpena").bold().foregroundColor(.primary)
                    + Text(" – video downloader").foregroundColor(.secondary))
                    .font(.title2)
                Text(tr(special.subtitle))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.top, 2)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity))
        }
        return AnyView(WindowTitleRow(title: trf("Список изменений (v.%@)", version), centered: true))
    }

    static let windowWidth: CGFloat = 540

    /// Exactly as tall as the text needs; past 700 pt it stops growing and scrolls.
    static func windowHeight(version: String) -> CGFloat {
        let probe = NSHostingView(rootView: VStack(alignment: .leading, spacing: 14) {
            Self.headerView(version)
            WhatsNewList(version: version)
        }
        .padding(EdgeInsets(top: 22, leading: 24, bottom: 14, trailing: 24))
        .frame(width: windowWidth))
        let buttonArea: CGFloat = 68
        return min(ceil(probe.fittingSize.height) + buttonArea, 700)
    }
    let closeTitle: String
    var onClose: () -> Void

    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        InfoScaffold(width: Self.windowWidth, height: Self.windowHeight(version: version),
                     header: Self.headerView(version),
                     closeTitle: closeTitle, onClose: onClose) {
            WhatsNewList(version: version)
        }
    }
}

/// Scrollable body (optionally under the logo + title) and one closing button at the bottom.
struct InfoScaffold<Content: View>: View {
    let width: CGFloat
    let height: CGFloat
    var title: String? = nil
    var subtitle: String? = nil
    var header: AnyView? = nil
    let closeTitle: String
    let onClose: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let header { header } else if let title { WindowTitleRow(title: title, subtitle: subtitle) }
                    content()
                }
                .padding(EdgeInsets(top: 22, leading: 24, bottom: 14, trailing: 24))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AlwaysVisibleScroller())
            }
            Button(closeTitle) { onClose() }
                .buttonStyle(PrimaryPillStyle())
                .keyboardShortcut(.defaultAction)
                .padding(.vertical, 16)
        }
        .frame(width: width, height: height)
    }
}

private func sectionHeading(_ title: String) -> some View {
    Text(title).font(.system(size: 15, weight: .bold))
}

private func infoHeading(_ title: String) -> some View {
    sectionHeading(title.uppercased())
}

/// Bulleted "heading + items" block, shared by both windows.
private func infoSection(_ title: String, _ items: [String]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
        infoHeading(title)
        ForEach(items, id: \.self) { item in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•").foregroundStyle(.secondary)
                if item.contains("⚙") {
                    TextWithGear(text: item, action: { AdvancedSettingsPanel.shared.show() })
                } else {
                    Text(item).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Где можно поддержать автора (tips.tips). Открывается в браузере, программа ничего не передаёт.
enum DonateLink {
    static let url = URL(string: "https://tips.tips/000490838")!
    static func open() { NSWorkspace.shared.open(url) }
}

enum AboutContent {
    static let introduction = "Scorpena — бесплатная программа для Mac. Скачивание видео и звука с YouTube, VK Видео, Instagram, TikTok, Vimeo и более 1000 других сайтов. Обрезка видео по ссылке и с компьютера."
    static let sections: [(title: String, items: [String])] = [
        ("Скачивание", [
            "**Скачивание видео** в MP4, MOV, WebM и MKV.",
            "**Извлечение звука** в MP3, WAV и M4A.",
            "**Выбор качества** перед скачиванием.",
            "**Оценка размера файла** до начала скачивания.",
            "**Скачивание плейлистов** в отдельную папку.",
            "**Автоматическая проверка звука** при скачивании видео.",
        ]),
        ("Обрезка видео", [
            "**Обрезка видео** по ссылке и с компьютера.",
            "**Работа без интернета** с видео на Mac.",
            "**Точная обрезка** с масштабированием шкалы времени и покадровой навигацией.",
            "**Предпросмотр фрагментов** с зацикленным воспроизведением.",
            "**Сохранение нескольких фрагментов** за один раз.",
            "**Горячие клавиши** для управления воспроизведением и обрезкой.",
        ]),
        ("Управление загрузками", [
            "**Очередь загрузок.** Одновременно скачиваются до трёх видео. Остальные начинают скачиваться автоматически по мере завершения предыдущих загрузок.",
            "**Пауза и изменение порядка** загрузок.",
            "**Ограничение скорости** скачивания.",
            "**История загрузок** с поиском и повторным открытием видео для обрезки.",
            "**Очистка** истории, предпросмотров и недокачанных файлов.",
        ]),
        ("Программа", [
            "**Оформление** в светлой и тёмной темах.",
            "**Пять языков** интерфейса.",
            "**Обновление программы** одной кнопкой.",
            "**Совместимость** с Mac на Intel и Apple Silicon, macOS 13 и новее.",
        ]),
        ("Ограничения", [
            "**Защищённый контент.** Скачивание видео с защитой от копирования (DRM) невозможно.",
            "**Прямые трансляции.** Скачивание доступно после публикации записи эфира.",
        ]),
    ]
}

struct AboutView: View {
    var onClose: () -> Void
    @State private var hoveringVersion = false

    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        InfoScaffold(width: 480, height: 600, closeTitle: tr("Благодарю"), onClose: onClose) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 60, height: 60)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text("SCORPENA").font(.title2.bold())
                            if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                                Button {
                                    WhatsNewPanel.shared.show(version: version, closeTitle: tr("Закрыть"), onAcknowledge: {})
                                } label: {
                                    Text("(v.\(version))")
                                        .font(.caption)
                                        .underline(hoveringVersion)
                                        .foregroundStyle(hoveringVersion ? Color.accentColor : Color.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(tr("Список изменений"))
                                .onHover { inside in
                                    hoveringVersion = inside
                                    if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                                }
                            }
                        }
                        Text("video downloader").font(.callout).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("by Yaroslav Lukyanov")
                    Text(tr("При поддержке Александра Семенова (opragopa)"))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(tr(AboutContent.introduction))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(AboutContent.sections, id: \.title) { section in
                    infoSection(tr(section.title), section.items.map(plainInfoItem))
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text(tr("Программа бесплатная. Если она тебе пригодилась, можно поддержать её развитие."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button(tr("Поддержать")) { DonateLink.open() }
                        .buttonStyle(SoftPillStyle())
                }
                .padding(.top, 4)
            }
        }
    }
}

/// Sends whatever the user types straight to the developer's Telegram via
/// the same bot the error reports use — no Telegram needed on their side.
struct FeedbackView: View {
    var onClose: () -> Void

    /// Keep the draft until delivery is confirmed.
    @AppStorage("feedbackDraft") private var message = ""
    @AppStorage("feedbackName") private var name = ""
    @AppStorage("feedbackContact") private var contact = ""
    @AppStorage("lastFeedbackSendTime") private var lastSendTime: Double = 0
    @State private var cooldownNotice: String?
    @State private var cooldownUntil: Date?
    @State private var sendingFeedback = false
    @State private var sentNotice = false
    @ObservedObject private var languageSettings = LanguageSettings.shared

    private static let cooldown: TimeInterval = 60

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    WindowTitleRow(title: tr("Обратная связь"),
                                   subtitle: tr("Вопросы, предложения, ошибки: что угодно. Уходит прямо разработчику."))

                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("Обращение")).font(.caption).foregroundStyle(.secondary)
                        TextField(tr("Напиши сюда…"), text: $message, axis: .vertical)
                            .lineLimit(3...6)
                            .font(.callout)
                            .fieldStyle()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("Имя (необязательно)")).font(.caption).foregroundStyle(.secondary)
                        TextField(tr("Как тебя зовут"), text: $name)
                            .font(.callout)
                            .fieldStyle()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("Как связаться (необязательно)")).font(.caption).foregroundStyle(.secondary)
                        TextField(tr("Например, ссылка на Telegram"), text: $contact)
                            .font(.callout)
                            .fieldStyle()
                    }

                }
                .padding(EdgeInsets(top: 22, leading: 24, bottom: 14, trailing: 24))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AlwaysVisibleScroller())
            }
            // The notices have their own place above the button, always there: they can never end up
            // below the edge of the window.
            Group {
                if let deadline = cooldownUntil, deadline > Date() {
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        let left = Int(ceil(deadline.timeIntervalSince(tick.date)))
                        if left > 0 { Text(trf("Подожди ещё %d с перед следующим сообщением.", left)).foregroundStyle(.secondary) }
                    }
                } else if let cooldownNotice {
                    Text(retranslated(cooldownNotice) ?? cooldownNotice).foregroundStyle(.secondary)
                } else if sentNotice {
                    Text(tr("Обращение отправлено")).foregroundStyle(.green)
                } else {
                    Text(" ")
                }
            }
            .font(.caption)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .center)
            .padding(.horizontal, 24)
            Button(tr("Отправить")) { send() }
                .buttonStyle(PrimaryPillStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(sendingFeedback || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .padding(.bottom, 16)
        }
        .frame(width: 480, height: 400)
        .onAppear { cooldownNotice = nil; sentNotice = false }
    }

    private func send() {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sendingFeedback, !text.isEmpty else { return }

        let elapsed = Date().timeIntervalSince1970 - lastSendTime
        guard elapsed >= Self.cooldown else {
            cooldownUntil = Date(timeIntervalSince1970: lastSendTime + Self.cooldown)
            return
        }
        cooldownNotice = nil

        cooldownUntil = nil
        let nameLine = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let contactLine = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        var infoLines: [String] = []
        if !nameLine.isEmpty { infoLines.append("Имя: \(nameLine)") }
        if !contactLine.isEmpty { infoLines.append("Связь: \(contactLine)") }
        let header = infoLines.isEmpty ? "Обратная связь:" : "Обратная связь (\(infoLines.joined(separator: ", "))):"
        let fullText = "\(header)\n\n\(text)"

        sendingFeedback = true
        DiagnosticReporter.sendFeedback(fullText) { result in
            DispatchQueue.main.async {
                sendingFeedback = false
                if let notice = result.notice {
                    cooldownNotice = notice
                    return
                }
                lastSendTime = Date().timeIntervalSince1970
                if message.trimmingCharacters(in: .whitespacesAndNewlines) == text { message = "" }
                sentNotice = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    sentNotice = false
                    if message.isEmpty { onClose() }
                }
            }
        }
    }
}

struct LegalView: View {
    var onClose: () -> Void

    @ObservedObject private var languageSettings = LanguageSettings.shared

    var body: some View {
        InfoScaffold(width: 520, height: 640, title: tr("Правовая информация"), closeTitle: tr("Понятно"), onClose: onClose) {
            VStack(alignment: .leading, spacing: 14) {
                Text(tr("Это не юридическая консультация, а общие ориентиры. Законы отличаются в разных странах, поэтому перед использованием программы проверь, что допускает закон в твоей стране. Если сомневаешься, консультируйся с юристом."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 10) {
                    para("Сама программа легальна.", "Внутри открытый движок yt-dlp. Scorpena – video downloader просто удобная оболочка над ним. Она не взламывает сайты: берёт те же потоки, что сайт и так отдаёт браузеру.")

                    Text(tr("Scorpena – video downloader позволяет сохранять видео и аудио локально. Убедись, что твоё использование соответствует законодательству твоей страны и условиям сервиса, с которого ты скачиваешь контент."))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)

                    para("Нельзя:", "обходить платную подписку и DRM (Netflix, Disney+, Prime Video, Apple TV+, Кинопоиск и т.д.): программа этого и не умеет.")
                }
                infoSection(tr("Ответственность"), [
                    "Автор не отвечает за то, какие видео и с каких сайтов ты скачиваешь, и за соблюдение тобой законов, авторских прав и правил этих сайтов.",
                    "Автор не отвечает за любой вред: потерю или повреждение файлов, сбои в работе, блокировку твоих аккаунтов, претензии правообладателей или сайтов.",
                    "Автор не гарантирует, что программа работает, работает правильно или продолжит работать в будущем.",
                ].map(tr))

                VStack(alignment: .leading, spacing: 8) {
                    infoHeading(tr("Отчёты о сбоях"))
                    Text(tr("При сбое Scorpena может отправить разработчику отчёт. Отчёты можно отключить в разделе «Дополнительно»."))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(tr("Программа распространяется бесплатно, в текущем виде, без каких-либо гарантий. Скачивая что-либо через программу, ты действуешь на свой страх и риск и полностью принимаешь ответственность на себя."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func para(_ lead: String, _ rest: String) -> some View {
        Text(tr(lead) + " " + tr(rest))
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A delivery confirmation belongs to the failure that created the report.
/// Other failed submissions remain available for an explicit retry, even after relaunch.
@MainActor
final class ManualReports: ObservableObject {
    enum Status: Equatable { case idle, sending, failed, sent(Int) }

    private let defaults: UserDefaults
    private let deliver: (String, @escaping (Bool) -> Void) -> Void
    private let pendingKey = "unsentDownloadReports"
    @Published private var pending: [String]
    @Published private var sending = Set<String>()
    @Published private var current: (number: Int, report: String)?

    init(defaults: UserDefaults = .standard,
         deliver: @escaping (String, @escaping (Bool) -> Void) -> Void = DiagnosticReporter.sendMessage) {
        self.defaults = defaults
        self.deliver = deliver
        var saved = defaults.stringArray(forKey: pendingKey) ?? []
        if let legacy = defaults.string(forKey: "unsentDownloadReport") {
            if !saved.contains(legacy) { saved.append(legacy) }
            defaults.set(saved, forKey: pendingKey)
            defaults.removeObject(forKey: "unsentDownloadReport")
        }
        pending = saved
    }

    var status: Status {
        guard let current else { return .idle }
        if sending.contains(current.report) { return .sending }
        return pending.contains(current.report) ? .failed : .sent(current.number)
    }

    var retryable: String? {
        if let current, status == .failed { return current.report }
        return pending.first { !sending.contains($0) }
    }

    func beginDownload() {
        if current != nil { current = nil }
    }

    func submit(message: String, version: String, link: String?, log: String) {
        guard current == nil else { return }
        let number = defaults.integer(forKey: "errorReportCounter") + 1
        defaults.set(number, forKey: "errorReportCounter")
        let tail = link == nil ? "" : String(log.suffix(3000))
        let report = Self.fit("""
        Обращение №\(number) — Scorpena \(version), ошибка при скачивании

        Ссылка: \(link ?? "—")
        Сообщение: \(message)

        Журнал:
        \(tail.isEmpty ? "(пусто)" : tail)
        """)
        current = (number, report)
        pending.append(report)
        defaults.set(pending, forKey: pendingKey)
        retry(report)
    }

    func retry(_ report: String) {
        guard pending.contains(report), sending.insert(report).inserted else { return }
        deliver(Self.fit(report)) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.pending.removeAll { $0 == report }
                    self.defaults.set(self.pending, forKey: self.pendingKey)
                }
                self.sending.remove(report)
            }
        }
    }

    /// Keep the link and error, then the end of the log, within Telegram's limit.
    /// Older reports may already be oversized when loaded from disk.
    private static func fit(_ text: String) -> String {
        let limit = 4096
        guard text.utf16.count > limit else { return text }
        let header = text.range(of: "\nЖурнал:\n").map { text[..<$0.upperBound].utf16.count } ?? 0
        let reserved = min(max(header, 256), limit - 128)
        var prefix = "", suffix = ""
        for character in text {
            guard prefix.utf16.count + character.utf16.count <= reserved else { break }
            prefix.append(character)
        }
        let rest = limit - prefix.utf16.count - 1
        for character in text.reversed() {
            guard suffix.utf16.count + character.utf16.count <= rest else { break }
            suffix.append(character)
        }
        return prefix + "…" + String(suffix.reversed())
    }
}

// MARK: - Update checker

/// Only the most recently requested check can change the result on screen.
struct AppVersionCheck {
    enum Result: Equatable { case unknown, current, available(String), offline, failed }
    private(set) var result: Result = .unknown
    private var request: UUID?

    var newVersion: String? {
        if case .available(let version) = result { return version }
        return nil
    }

    mutating func begin() -> UUID {
        let id = UUID()
        request = id
        return id
    }

    mutating func finish(_ id: UUID, current: String, data: Data? = nil, status: Int? = nil, error: Error? = nil) {
        guard id == request else { return }
        request = nil
        guard error == nil, status == 200, let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["version"] as? String,
              version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ part in
                  !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber } && Int(part) != nil
              }) else {
            result = (error as? URLError)?.code == .notConnectedToInternet ? .offline : .failed
            return
        }
        result = UpdateChecker.isNewer(version, than: current) ? .available(version) : .current
    }

    func status(_ current: String) -> String {
        let version = trf("Версия %@.", current)
        switch result {
        case .current: return trf("Версия %@. У тебя последняя.", current)
        case .offline: return version + " " + tr("Нет подключения к интернету.")
        case .failed: return version + " " + tr("Не получилось проверить обновление")
        default: return version
        }
    }
}

/// Fetches a tiny JSON file from GitHub on launch and compares its "version"
/// to this build's own version. No auto-download — just points at the
/// GitHub Release's stable "latest" URL for the user to grab themselves.
@MainActor
final class UpdateChecker: ObservableObject {
    enum InstallState: Equatable { case idle, installing }

    @Published private(set) var versionCheck = AppVersionCheck()
    var latestVersion: String? { versionCheck.newVersion }
    var updateAvailable: Bool { latestVersion != nil }
    @Published private(set) var installState: InstallState = .idle

    /// Set at launch when this run is the result of an in-app update: shown
    /// once, in the same window that asked the question.
    private(set) var launchResult: UpdatePanel.Phase?
    func takeLaunchResult() -> UpdatePanel.Phase? {
        defer { launchResult = nil }
        return launchResult
    }

    private(set) static var quittingForUpdate = false
    private static let pendingUpdateKey = "pendingAppUpdateVersion"

    // Keep the marker until probation succeeds. A crash here must leave even
    // a 3.3 installer enough information to tell the user about a rollback.
    static func resolvePending(_ target: String, defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: pendingUpdateKey) == target else { return }
        defaults.removeObject(forKey: pendingUpdateKey)
        defaults.synchronize()
    }

    static func pendingTarget(current: String, defaults: UserDefaults = .standard) -> String? {
        guard let target = defaults.string(forKey: pendingUpdateKey) else { return nil }
        if current != target { resolvePending(target, defaults: defaults) }
        return target
    }

    init() {
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(12), clock: .suspending)
            AppInstaller.recoverInterruptedInstall(of: AppInstaller.currentAppURL)
        }
        let current = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        guard let target = Self.pendingTarget(current: current) else { return }
        guard current == target else {
            launchResult = .rolledBack
            DiagnosticReporter.report(.appUpdateRolledBack,
                                      details: "Ставили версию \(target), запущена \(current).")
            return
        }
        // Protect the relaunched app even before SwiftUI presents its first window.
        installState = .installing
        launchResult = .finishing
        UpdatePanel.shared.update(.finishing)
        Task {
            let ready = await AppInstaller.waitForReplacement(of: AppInstaller.currentAppURL)
            if ready { Self.resolvePending(target) }
            let result: UpdatePanel.Phase = ready ? .finished(current) : .failed(AppInstaller.failureTitle)
            installState = .idle
            // A background launch may not have presented the panel yet.
            if launchResult != nil { launchResult = result }
            UpdatePanel.shared.update(result)
            if !ready {
                DiagnosticReporter.report(.appUpdateFailed, details: "Подтверждение запуска \(current) · тайм-аут")
            }
            check()
        }
    }

    private let versionURL = URL(string:
        "https://raw.githubusercontent.com/erickkey/Scorpena/main/version.json")!
    private let downloadURL = AppInstaller.downloadURL

    // All windows share the same installer files. Start cleanup once, and
    // finish it before an installation can create new files in that folder.
    private static let startupCleanup = Task.detached(priority: .utility) {
        AppInstaller.cleanupLeftovers()
    }

    func check() {
        guard installState == .idle else { return }
        let checkID = versionCheck.begin()
        _ = Self.startupCleanup
        let currentVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
        Task {
            // raw.githubusercontent.com caches responses on its own CDN for a
            // few minutes regardless of client cache headers, so a plain
            // reloadIgnoringLocalCacheData isn't enough right after a
            // release — bust it with a per-request query param instead.
            var comps = URLComponents(url: versionURL, resolvingAgainstBaseURL: false)!
            comps.queryItems = [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
            var request = URLRequest(url: comps.url!)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                versionCheck.finish(checkID, current: currentVersion, data: data, status: (response as? HTTPURLResponse)?.statusCode)
            } catch {
                versionCheck.finish(checkID, current: currentVersion, error: error)
            }
        }
    }

    func openDownload() {
        NSWorkspace.shared.open(downloadURL)
    }

    /// The red "update available" button: asks first (in the update window),
    /// then downloads the new version and swaps the app in place — see
    /// AppInstaller. Falls back to opening the download page whenever the app
    /// can't replace itself.
    func startUpdate() {
        guard installState == .idle, let version = latestVersion else { return }
        if AppInstaller.cannotReplaceSelfReason() != nil {
            openDownload()
            return
        }
        let panel = UpdatePanel.shared
        if DownloadQueue.shared.hasRunningDownloads {
            panel.show(.downloadRunning)
            return
        }
        panel.onConfirm = { [weak self] in self?.beginInstall(version: version) }
        panel.show(.confirm(version))
    }

    private func beginInstall(version: String) {
        guard installState == .idle else { return }
        let panel = UpdatePanel.shared
        guard version == latestVersion else {
            panel.close()
            if updateAvailable { startUpdate() }
            return
        }
        guard !DownloadQueue.shared.hasRunningDownloads else {
            panel.show(.downloadRunning)
            return
        }
        let currentVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"

        installState = .installing
        panel.show(.downloading(0))
        Task {
            await Self.startupCleanup.value
            var stage = "Подготовка обновления"
            do {
                let staged = try await AppInstaller.withDownloadRecovery { @MainActor in
                    panel.update(.downloading(0))
                    let dmg = try await AppInstaller.download(from: AppInstaller.downloadURL) { fraction in
                        Task { @MainActor in
                            if case .downloading = panel.phase { panel.update(.downloading(fraction)) }
                        }
                    }
                    panel.update(.verifying)
                    return try await Task.detached(priority: .userInitiated) {
                        try AppInstaller.prepare(dmg: dmg, currentVersion: currentVersion)
                    }.value
                }
                guard !DownloadQueue.shared.hasRunningDownloads else {
                    installState = .idle
                    panel.show(.downloadRunning)
                    return
                }
                stage = "Сохранение очереди"
                try DownloadQueue.shared.persistQueue()
                panel.update(.installing)
                let stagedVersion = Bundle(url: staged.file)?.infoDictionary?["CFBundleShortVersionString"] as? String
                UserDefaults.standard.set(stagedVersion ?? version, forKey: Self.pendingUpdateKey)
                UserDefaults.standard.synchronize()
                stage = "Запуск установщика"
                try AppInstaller.launchInstaller(staged: staged)
                Self.quittingForUpdate = true
                NSApp.terminate(nil)
            } catch {
                self.installState = .idle
                UserDefaults.standard.removeObject(forKey: Self.pendingUpdateKey)
                panel.update(.failed(AppInstaller.friendlyMessage(for: error)))
                DiagnosticReporter.report(.appUpdateFailed, details:
                    "Обновление \(currentVersion) → \(version)\n\(stage)\n\(AppInstaller.diagnostic(for: error))")
            }
        }
    }

    /// Simple dotted-version compare ("1.10" > "1.9").
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}


extension Notification.Name {
    static let scorpenaOpenQueue = Notification.Name("scorpenaOpenQueue")
    static let scorpenaOpenHistory = Notification.Name("scorpenaOpenHistory")
    static let scorpenaOpenTrim = Notification.Name("scorpenaOpenTrim")
}

/// The same windows the toolbar buttons open, now also from the menu bar and its keys.
struct MenuWindowOpeners: ViewModifier {
    let manager: DownloadManager
    @Binding var urlString: String

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .scorpenaOpenQueue)) { _ in
                DownloadsPanel.shared.show(manager: manager, tab: .queue) { picked in urlString = picked }
            }
            .onReceive(NotificationCenter.default.publisher(for: .scorpenaOpenHistory)) { _ in
                DownloadsPanel.shared.show(manager: manager, tab: .history) { picked in urlString = picked }
            }
            .onReceive(NotificationCenter.default.publisher(for: .scorpenaOpenTrim)) { _ in
                TrimPanel.shared.show()
            }
    }
}


/// The app's own update state, the first row of the «Обновления» block in the settings
/// (the second row is the downloader inside the app).
struct AppUpdateBlock: View {
    @ObservedObject var checker: UpdateChecker
    /// The language can be changed with this window open: this row has to be redrawn in the new language too.
    @ObservedObject private var language = LanguageSettings.shared

    private var current: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if checker.updateAvailable {
                    // Laid out like the downloader's row below: the button first, the text to its right.
                    Button(tr("Обновить")) { checker.startUpdate() }
                        .buttonStyle(SoftPillStyle(compact: true))
                        .disabled(checker.installState != .idle)
                    Text(trf("Версия %@. Доступна новая: %@.", current, checker.latestVersion ?? ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(checker.versionCheck.status(current))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
