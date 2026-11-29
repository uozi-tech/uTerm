import XCTest
@testable import uTerm

@MainActor
final class AppLanguageTests: XCTestCase {
    func test_allCases_order() {
        XCTAssertEqual(AppLanguage.allCases, [.system, .zhHans, .zhHant, .en, .ja, .ko, .ar, .de, .fr, .es, .ptBR, .it, .ru, .uk, .pl, .nl, .sv, .tr, .vi])
    }

    func test_rawValues() {
        XCTAssertEqual(AppLanguage.system.rawValue, "system")
        XCTAssertEqual(AppLanguage.zhHans.rawValue, "zh-Hans")
        XCTAssertEqual(AppLanguage.zhHant.rawValue, "zh-Hant")
        XCTAssertEqual(AppLanguage.en.rawValue,     "en")
        XCTAssertEqual(AppLanguage.ja.rawValue,     "ja")
        XCTAssertEqual(AppLanguage.ko.rawValue,     "ko")
        XCTAssertEqual(AppLanguage.ar.rawValue,     "ar")
        XCTAssertEqual(AppLanguage.de.rawValue,     "de")
        XCTAssertEqual(AppLanguage.fr.rawValue,     "fr")
        XCTAssertEqual(AppLanguage.es.rawValue,     "es")
        XCTAssertEqual(AppLanguage.ptBR.rawValue,   "pt-BR")
        XCTAssertEqual(AppLanguage.it.rawValue,     "it")
        XCTAssertEqual(AppLanguage.ru.rawValue,     "ru")
        XCTAssertEqual(AppLanguage.uk.rawValue,     "uk")
        XCTAssertEqual(AppLanguage.pl.rawValue,     "pl")
        XCTAssertEqual(AppLanguage.nl.rawValue,     "nl")
        XCTAssertEqual(AppLanguage.sv.rawValue,     "sv")
        XCTAssertEqual(AppLanguage.tr.rawValue,     "tr")
        XCTAssertEqual(AppLanguage.vi.rawValue,     "vi")
    }

    func test_init_unknown_returns_nil() {
        XCTAssertNil(AppLanguage(rawValue: "garbage"))
        XCTAssertNil(AppLanguage(rawValue: ""))
    }

    /// 语言名用各自的写法，不随界面语言变。
    func test_endonymLabels() {
        XCTAssertEqual(AppLanguage.zhHans.localizedLabel, "简体中文")
        XCTAssertEqual(AppLanguage.zhHant.localizedLabel, "繁體中文")
        XCTAssertEqual(AppLanguage.en.localizedLabel,     "English")
        XCTAssertEqual(AppLanguage.ja.localizedLabel,     "日本語")
        XCTAssertEqual(AppLanguage.ko.localizedLabel,     "한국어")
        XCTAssertEqual(AppLanguage.ar.localizedLabel,     "العربية")
        XCTAssertEqual(AppLanguage.de.localizedLabel,     "Deutsch")
        XCTAssertEqual(AppLanguage.fr.localizedLabel,     "Français")
        XCTAssertEqual(AppLanguage.es.localizedLabel,     "Español")
        XCTAssertEqual(AppLanguage.ptBR.localizedLabel,   "Português (Brasil)")
        XCTAssertEqual(AppLanguage.it.localizedLabel,     "Italiano")
        XCTAssertEqual(AppLanguage.ru.localizedLabel,     "Русский")
        XCTAssertEqual(AppLanguage.uk.localizedLabel,     "Українська")
        XCTAssertEqual(AppLanguage.pl.localizedLabel,     "Polski")
        XCTAssertEqual(AppLanguage.nl.localizedLabel,     "Nederlands")
        XCTAssertEqual(AppLanguage.sv.localizedLabel,     "Svenska")
        XCTAssertEqual(AppLanguage.tr.localizedLabel,     "Türkçe")
        XCTAssertEqual(AppLanguage.vi.localizedLabel,     "Tiếng Việt")
        XCTAssertFalse(AppLanguage.system.localizedLabel.isEmpty)
    }

    func test_locale_mapping() {
        XCTAssertNil(AppLanguage.system.locale)
        XCTAssertEqual(AppLanguage.zhHans.locale, Locale(identifier: "zh-Hans"))
        XCTAssertEqual(AppLanguage.ja.locale,     Locale(identifier: "ja"))
    }

    func test_id_equals_rawValue() {
        XCTAssertEqual(AppLanguage.system.id, "system")
        XCTAssertEqual(AppLanguage.zhHans.id, "zh-Hans")
    }

    func test_applyToBundleLocalization_writesAndClearsAppleLanguages() throws {
        let suite = "AppLanguageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        AppLanguage.ja.applyToBundleLocalization(defaults: defaults)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)?[DefaultsKey.appleLanguages] as? [String], ["ja"])

        AppLanguage.system.applyToBundleLocalization(defaults: defaults)
        XCTAssertNil(defaults.persistentDomain(forName: suite)?[DefaultsKey.appleLanguages])
    }

    func test_applyStoredPreference_followsStoredChoice() throws {
        let suite = "AppLanguageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("ko", forKey: DefaultsKey.appLanguage)
        AppLanguage.applyStoredPreference(defaults: defaults)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)?[DefaultsKey.appleLanguages] as? [String], ["ko"])

        defaults.set("garbage", forKey: DefaultsKey.appLanguage)
        AppLanguage.applyStoredPreference(defaults: defaults)
        XCTAssertNil(defaults.persistentDomain(forName: suite)?[DefaultsKey.appleLanguages])
    }
}
