import XCTest
@testable import LightpathKit

final class LocalizationTests: XCTestCase {
    // Adding a language must not change the English default or Chinese script selection.
    func testSystemLanguageSelection() {
        for (preferences, expected) in [
            (["en-GB"], "en"), (["zh-CN"], "zh-Hans"), (["zh-SG"], "zh-Hans"),
            (["zh-TW"], "zh-Hant"), (["zh-HK"], "zh-Hant"), (["zh-MO"], "zh-Hant"),
            (["fr-FR"], "en"), (["ja-JP"], "en"), ([], "en"),
        ] {
            XCTAssertEqual(L10n.language(for: preferences), expected)
        }
    }

    // Future edits to default definitions must preserve user names and persisted values.
    func testDefaultNamesAreTranslatedOnlyForTheirOriginalIdentity() throws {
        let expected = ["en": "Copy", "zh-Hans": "复制", "zh-Hant": "複製"]
        let command = CommandDefinition(id: "action.copy", title: "复制", builtin: "copy")
        XCTAssertEqual(command.displayTitle, expected[L10n.language])
        let persisted = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(command)) as? [String: Any])
        XCTAssertEqual(persisted["title"] as? String, "复制")
        XCTAssertEqual(ConfigurationDefaults.commandTitle("我的复制", builtin: "copy"), "我的复制")
        XCTAssertEqual(ConfigurationDefaults.commandTitle("复制", builtin: nil), "复制")
        XCTAssertEqual(ConfigurationDefaults.filterTitle("我的文档", keyword: "doc"), "我的文档")
        XCTAssertEqual(ConfigurationDefaults.filterTitle("文档", keyword: "custom"), "文档")
        XCTAssertEqual(ConfigurationDefaults.favoriteTitle("工作目录", path: "~/Documents"), "工作目录")
        XCTAssertEqual(ConfigurationDefaults.favoriteTitle("下载", path: "/other"), "下载")
        XCTAssertEqual(ConfigurationDefaults.webTitle("我的百度", id: "web.b"), "我的百度")
        XCTAssertEqual(ConfigurationDefaults.webTitle("百度", id: "custom"), "百度")
    }
}
