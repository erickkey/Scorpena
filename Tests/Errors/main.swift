import Foundation

guard !AppSupport.isReal else { fatalError("Use Scripts/test.sh") }
LanguageSettings.shared.language = .ru
func check(_ condition: Bool, _ label: String) {
    guard condition else { print("FAIL ", label); exit(1) }
    print("ok   ", label)
}

let missingVideo = DownloadIssue("Видео сейчас недоступно.")
check(DownloadIssue.classify("ERROR: [vimeo] test: Unable to download webpage: HTTP Error 404: Not Found", link: "") == missingVideo &&
      DownloadIssue.classify("ERROR: fragment 4: HTTP Error 404: Not Found", link: "") != missingVideo,
      "distinguish a missing page from a missing fragment")
check(DownloadManager.siteGaveNoVideo("unable to download webpage: http error 412: precondition failed"),
      "a rejected page request is not a failed save")
check(DownloadIssue.classify("ERROR: [dailymotion] test: Not found.\n", link: "https://dai.ly/test") == missingVideo,
      "Dailymotion missing video")
check(DownloadIssue.classify("ERROR: [youtube] test: This video is unavailable", link: "https://youtu.be/test") == missingVideo,
      "YouTube unavailable video")
check(DownloadIssue.classify("ERROR: [generic] ffmpeg: Not found.", link: "") == nil,
      "a missing tool isn't an unavailable video")
check(DownloadManager.isExplicitSignIn("[reddit] account authentication is required.") &&
      !DownloadManager.authWallMessage(fdaBlocked: false, link: "https://reddit.com/").contains("Vimeo"),
      "Reddit requests authentication, without unrelated instructions")

// Technical details should never appear in the update window.
let damaged = AppInstaller.Failure("hdiutil verify · код 1", retryDownload: true)
let wrong = AppInstaller.Failure("Подходящих приложений в DMG: 0")
for failure in [damaged, wrong, AppInstaller.Failure("HTTP 404")] {
    check(AppInstaller.friendlyMessage(for: failure) == "Не удалось установить обновление." &&
          AppInstaller.diagnostic(for: failure) == failure.diagnostic, "installer diagnostics stay out of the panel")
}
let path = NSError(domain: NSCocoaErrorDomain, code: 4, userInfo: [NSLocalizedDescriptionKey: "/private/path"])
check(!AppInstaller.diagnostic(for: path).contains("path"), "no local path in the update report")
let missingPartial = DiagnosticReporter.downloadFailureReport(category: "возобновление загрузки",
    source: "https://example.invalid/test", log: "ERROR: No such file or directory: /Users/Example/My Movie.mp4.part")
check(!missingPartial.details.contains("Example") && !missingPartial.details.contains("Movie") &&
      missingPartial.details.contains("No such file"), "the resume report omits private file names")
check(AppInstaller.friendlyMessage(for: URLError(.notConnectedToInternet)) == "Нет подключения к интернету.",
      "actionable offline update error")

for (first, again, expected) in [(damaged, false, 2), (damaged, true, 2), (wrong, false, 1)] {
    var calls = 0
    do {
        let value = try await AppInstaller.withDownloadRecovery { () -> String in
            calls += 1
            if calls == 1 { throw first }
            if again { throw damaged }
            return "verified"
        }
        check(value == "verified" && !again && first.retryDownload, "second download recovers the update")
    } catch {
        check((!first.retryDownload || again) && AppInstaller.diagnostic(for: error).contains(first.diagnostic) &&
              AppInstaller.friendlyMessage(for: error) == AppInstaller.failureTitle, "one update failure with diagnostic context")
    }
    check(calls == expected, "one fresh DMG after damage, no retry after an incompatible package")
}

typealias Delivery = DiagnosticReporter.MessageResult
check(Delivery.classify(status: 200, body: ["ok": true], error: nil).notice == nil, "only confirmed feedback clears the draft")
check(Delivery.classify(status: 200, body: nil, error: nil) == .unconfirmed, "missing response is not a confirmation")
check(Delivery.classify(status: nil, body: nil, error: URLError(.notConnectedToInternet)).notice == "Нет подключения к интернету.",
      "offline feedback only mentions the missing connection")
check(Delivery.classify(status: nil, body: nil, error: URLError(.timedOut)) == .unconfirmed, "timeout does not prove offline")
check(Delivery.classify(status: 400, body: ["description": "Bad Request: message is too long"], error: nil) == .tooLong,
      "confirmed message length limit")
check(Delivery.classify(status: 400, body: nil, error: nil) == .unconfirmed &&
      Delivery.classify(status: 503, body: nil, error: nil) == .unavailable, "unknown rejection and unavailable service differ")
check(PlaylistLink.playlistIssue("ERROR: This playlist has been removed") == "Плейлист удалён." &&
      PlaylistLink.playlistIssue("ERROR: The playlist is private") == "Доступ к этому плейлисту ограничен." &&
      PlaylistLink.playlistIssue("ERROR: The playlist does not exist") == nil, "only confirmed playlist restrictions or deletions")
check(DownloadIssue.resumeIssue("ERROR: HTTP Error 416", resuming: true) == .resumeFailed &&
      DownloadIssue.resumeIssue("ERROR: HTTP Error 416", resuming: false) == nil,
      "416 alone cannot prove a changed video or lack of range support")
check(DownloadIssue.resumeIssue("ERROR: remote file has changed", resuming: true)?.restartFromBeginning == true &&
      DownloadIssue.resumeIssue("ERROR: No such file or directory: movie.mp4.part", resuming: true)?.text == "Недокачанный файл не найден.",
      "changed and missing files have separate resume reasons")
check(DownloadIssue.classify("ERROR: HTTP Error 503: Service Unavailable", link: "")?.text == "Сайт временно недоступен. Попробуй позже." &&
      DownloadIssue.classify("ERROR: Connection reset by peer", link: "")?.text == "Во время скачивания прервалось соединение с сайтом.",
      "service outage differs from a dropped connection")
for lang in AppLanguage.allCases where lang != .ru {
    LanguageSettings.shared.language = lang
    let keys = ["Не удалось установить обновление.", "Скачать заново", DownloadIssue.resumeUnsupported.key,
                DownloadIssue.resumeFailed.key, "Не получилось открыть плейлист.", "Нет подключения к интернету.",
                "Не удалось подтвердить отправку.", "Не получилось скачать файл.", "Видео сохранено. Часть видео без звука"]
    check(keys.allSatisfy { tr($0) != $0 }, "translated error messages in \(lang.rawValue)")
}
print("ALL OK")
