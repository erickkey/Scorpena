import Foundation

// The tests never touch the real queue, history and caches: Scripts/test.sh gives each its own folder.
if AppSupport.isReal { print("FAIL  run the tests with Scripts/test.sh (they need their own data folder)"); exit(1) }

// Every language answers, placeholders survive, a shown text can be put into another language.
var fails = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "ok   " : "FAIL ", what); if !ok { fails += 1 } }

let updateFixSummary = "Исправлен критический баг с обновлением."
check(ContentView.updateSummaries["3.2.8"] == updateFixSummary && ContentView.changelog["3.2.8"] == nil,
      "3.2.8 uses only the existing update dialog")
check(ContentView.changelogItems(for: "3.2.8") == [updateFixSummary], "3.2.8 summary in Help matches the update dialog")
var translatedUpdateFixSummaries = Set<String>()

let summary = "Повышена стабильность работы и исправлены ошибки."
let highlights40 = [
    "**Обрезка видео** с компьютера без интернета.",
    "**Сохранение нескольких фрагментов** за один раз.",
    "**Извлечение звука** из видео на Mac в MP3, WAV и M4A.",
    "**Автоматическая проверка звука** при скачивании видео.",
    "**Новая иконка** Scorpena.",
    "И ещё множество полезных улучшений.",
]
check(ContentView.changelogItems(for: "4.0") == highlights40, "4.0 shows all six highlights in order")
check(ContentView.changelogFooter(for: "4.0") == summary, "4.0 shows the stability line outside the list")
check(!ContentView.opensChangelogOnLaunch("4.0"), "4.0 has no second automatic window")
var localizedHighlights40 = Set<[String]>()
let highlights = [
    "Масштабирование шкалы времени для точной обрезки видео.",
    "Изменение порядка загрузок перетаскиванием.",
    "И ещё множество полезных улучшений.",
]
check(ContentView.changelogItems(for: "3.3") == highlights, "3.3 shows all three highlights in order")
check(ContentView.changelogFooter(for: "3.3") == summary, "3.3 closes with the stability line outside the list")
check(!ContentView.opensChangelogOnLaunch("3.3"), "3.3 has no second automatic window")
check(ContentView.opensChangelogOnLaunch("3.2.6") && ContentView.changelogFooter(for: "3.2.8") == nil,
      "older lists still open and short summaries do not repeat")
var localizedHighlights = Set<[String]>()
check(ContentView.updateSummaries["3.2.7"] == summary && ContentView.changelog["3.2.7"] == nil,
      "3.2.7 uses the update dialog without a second automatic window")
check(ContentView.changelogItems(for: "3.2.7") == [summary], "manually opened release notes show the same summary")
check(ContentView.updateSummaries["3.2.6"] == nil && ContentView.changelogItems(for: "3.2.6") == ContentView.changelog["3.2.6"],
      "previous release notes are unchanged")
var translatedSummaries = Set<String>()
let aboutSections = AboutContent.sections
check(aboutSections.map(\.title) == ["Скачивание", "Обрезка видео", "Управление загрузками", "Программа", "Ограничения"],
      "About groups downloads, editing, queue and app features before limitations")
let queueDescription = "**Очередь загрузок.** Одновременно скачиваются до трёх видео. Остальные начинают скачиваться автоматически по мере завершения предыдущих загрузок."
check(aboutSections.first { $0.title == "Управление загрузками" }?.items.contains(queueDescription) == true
      && DownloadQueue.maxParallel == 3, "About explains the three simultaneous downloads and automatic handoff")
let aboutStrings = [AboutContent.introduction] + aboutSections.flatMap { [$0.title] + $0.items }
for language in AppLanguage.allCases {
    LanguageSettings.shared.language = language
    let next = LanguageSettings.shared.pickerContinueTitle
    check(language == .en ? (next == "Continue" && tr("Продолжить") == "Resume") : next == tr("Продолжить"),
          "\(language.rawValue): first launch and paused downloads use the appropriate actions")
    if language == .es {
        check(tr("Скачать вручную") == "Descargar manualmente", "Spanish manual update action")
    }
    if language == .hi {
        let trashLabels = [tr("Извлечь и переместить в Корзину"), tr("В Корзину"),
                           tr("Программа установлена. Извлечь образ «%@» и убрать файл в Корзину?"),
                           tr("На этом Mac осталась прежняя версия %@ в папке «%@». Из-за неё иногда открывается старая версия. Убрать её в Корзину?")]
        check(trashLabels.allSatisfy { $0.contains("ट्रैश") && !$0.contains("Trash") }, "Consistent Hindi Trash labels")
    }
    let aboutLocalized = aboutStrings.map(tr)
    check(zip(aboutStrings, aboutLocalized).allSatisfy { source, result in
        !result.isEmpty && (language == .ru || result != source)
        && result.components(separatedBy: "**").count == source.components(separatedBy: "**").count
    }, "\(language.rawValue): About translation keys and values match")
    check(aboutSections.flatMap(\.items).allSatisfy { key in
        let text = plainInfoItem(key)
        return !text.contains("**") && text == tr(key).replacingOccurrences(of: "**", with: "")
    }, "\(language.rawValue): About items display plain localized text")
    if language != .ru && language != .en {
        check(zip(aboutStrings, aboutLocalized).allSatisfy { Translations.en[$0.0] != $0.1 },
              "\(language.rawValue): no English fallback in About")
    }
    let lines40 = ContentView.changelogItems(for: "4.0").map(tr)
    check(lines40.count == 6 && lines40.allSatisfy { !$0.isEmpty }
          && (language == .ru || lines40.allSatisfy { !highlights40.contains($0) })
          && localizedHighlights40.insert(lines40).inserted, "\(language.rawValue): localized 4.0 highlights")
    check(lines40.prefix(5).allSatisfy { $0.components(separatedBy: "**").count == 3 }
          && lines40.last?.contains("**") == false, "\(language.rawValue): original 4.0 translation keys")
    let displayed40 = ContentView.changelogItems(for: "4.0").map(plainInfoItem)
    check(displayed40 == lines40.map { $0.replacingOccurrences(of: "**", with: "") }
          && displayed40.allSatisfy { !$0.contains("**") && !$0.isEmpty },
          "\(language.rawValue): both 4.0 release notes views use plain translated text")
    let lines = ContentView.changelogItems(for: "3.3").map(tr)
    check(lines.count == 3 && lines.allSatisfy { !$0.isEmpty }
          && (language == .ru || lines.allSatisfy { !highlights.contains($0) })
          && localizedHighlights.insert(lines).inserted, "\(language.rawValue): localized 3.3 highlights")
    let updateFix = tr(updateFixSummary)
    check(!updateFix.isEmpty && translatedUpdateFixSummaries.insert(updateFix).inserted,
          "\(language.rawValue): localized 3.2.8 summary")
    let localized = tr(summary)
    check(!localized.isEmpty && translatedSummaries.insert(localized).inserted, "\(language.rawValue): localized update summary")
    check(tr("Закрыть") != "" && trf("Новая версия %@ не прошла проверку, оставил %@.", "3.2", "3.1").contains("3.2"),
          "\(language.rawValue): translated text keeps its placeholders")
}
LanguageSettings.shared.language = .zh
let shown = tr("Ошибка")
LanguageSettings.shared.language = .es
check(retranslated(shown) == "Error", "a text on screen goes from Chinese to Spanish")
LanguageSettings.shared.language = .ru
check(retranslated("Готово ✅ · 4 с · 636 КБ") == nil, "a text with numbers is left alone")
check(ContentView.progressAmounts(done: 10_000_000, total: 558_000_000) == "10 из 558 МБ", "10 из 558 МБ in Russian")
LanguageSettings.shared.language = .es
check(ContentView.formatBytes(1_500_000) == "1,5 МБ".replacingOccurrences(of: "МБ", with: "MB"), "Spanish: decimal comma, MB")
for (language, voice) in [(AppLanguage.ru, ""), (.en, "EN"), (.zh, "CN"), (.hi, "HI"), (.es, "ES")] {
    check(language.voiceSuffix == voice, "\(language.rawValue): voice file suffix «\(voice)»")
}

// the message for a link that is not a video: translated everywhere, and an error already on screen follows a language change
let notVideoRu = "Здесь нет видео или аудио. Нужна другая ссылка."
var notVideoShown: [String: String] = [:]
for language in AppLanguage.allCases {
    LanguageSettings.shared.language = language
    notVideoShown[language.rawValue] = tr(notVideoRu)
    check(language == .ru || tr(notVideoRu) != notVideoRu, "\(language.rawValue): «not a video» message is translated")
}
LanguageSettings.shared.language = .es
check(retranslated(notVideoShown["en"]!) == notVideoShown["es"], "«not a video» message on screen goes from English to Spanish")
LanguageSettings.shared.language = .zh
check(retranslated(notVideoShown["hi"]!) == notVideoShown["zh"], "«not a video» message on screen goes from Hindi to Chinese")
LanguageSettings.shared.language = .ru
check(retranslated(notVideoShown["es"]!) == notVideoRu, "«not a video» message on screen goes from Spanish back to Russian")

print(fails == 0 ? "ALL OK" : "FAILURES: \(fails)")
// the message for a video closed in the viewer's country: translated everywhere, follows a language change on screen
let geoRu = "Это видео недоступно в твоей стране. Включи VPN или поменяй в нём страну и попробуй ещё раз."
var geoShown: [String: String] = [:]
for language in AppLanguage.allCases {
    LanguageSettings.shared.language = language
    geoShown[language.rawValue] = tr(geoRu)
    check(language == .ru || tr(geoRu) != geoRu, "\(language.rawValue): «geo block» message is translated")
}
for from in AppLanguage.allCases {
    for to in AppLanguage.allCases where from != to {
        LanguageSettings.shared.language = to
        check(retranslated(geoShown[from.rawValue]!) == geoShown[to.rawValue], "«geo block» on screen: \(from.rawValue) → \(to.rawValue)")
    }
}

exit(fails == 0 ? 0 : 1)
