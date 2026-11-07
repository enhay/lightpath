import Foundation

// Generate data for the platform-independent Rust matchers using macOS ICU.
// Run from the repository root; no runtime Foundation dependency is added to Rust.
let destination = URL(fileURLWithPath: "core/lightpath-core/data", isDirectory: true)
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
let locale = Locale(identifier: "en_US_POSIX")
func asciiLetters(_ text: String) -> String? {
    let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: locale)
        .replacingOccurrences(of: " ", with: "")
    guard !folded.isEmpty, folded.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
    return folded
}
var pinyin = ""
for range in [0x3400...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF] {
    for codepoint in range {
        guard let scalar = Unicode.Scalar(codepoint),
              let latin = String(scalar).applyingTransform(.mandarinToLatin, reverse: false),
              let plain = asciiLetters(latin) else { continue }
        pinyin += String(format: "%X\t%@\n", codepoint, plain)
    }
}
try pinyin.write(to: destination.appendingPathComponent("pinyin.tsv"), atomically: true, encoding: .utf8)
var normalization = ""
for range in [0x00C0...0x02FF, 0x1E00...0x1EFF] {
    for codepoint in range {
        guard let scalar = Unicode.Scalar(codepoint), let plain = asciiLetters(String(scalar)) else { continue }
        normalization += String(format: "%X\t%@\n", codepoint, plain)
    }
}
try normalization.write(to: destination.appendingPathComponent("latin.tsv"), atomically: true, encoding: .utf8)
print("Generated pinyin entries:", pinyin.split(separator: "\n").count,
      "Latin normalization entries:", normalization.split(separator: "\n").count)
