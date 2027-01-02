import Foundation

/// Checks the declarations in WinLift's own font INF against the persisted Wine registry.
struct WineFontRegistration {
    private static let fontKey = #"Software\Microsoft\Windows NT\CurrentVersion\Fonts"#
    private let aliases: Set<String>
    private let links: [String: [String]]
    private let fonts: [(name: String, file: String)]

    init(rules: String, fontFiles: [URL]) {
        var strings: [String: String] = [:]
        var aliases: Set<String> = []
        var links: [String: [String]] = [:]
        for line in rules.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\"", omittingEmptySubsequences: false)
            if line.hasPrefix("HKCU,") && fields.count >= 6 && fields[1] == "%Replacements%" {
                aliases.insert(Self.registryName(fields[3]))
            } else if line.hasPrefix("HKLM,") && fields.count >= 6 && fields[1] == "%SystemLink%" {
                let names = fields.indices.filter { $0 >= 5 && !$0.isMultiple(of: 2) }
                links[Self.registryName(fields[3])] = names.map { String(fields[$0]) }
            } else if let equals = line.firstIndex(of: "="), fields.count == 3 {
                strings["%\(line[..<equals])%"] = String(fields[1])
            }
        }
        self.aliases = aliases
        self.links = links.mapValues { $0.map { (strings[$0] ?? $0).lowercased() } }
        fonts = fontFiles.map { file in
            let format = file.pathExtension.lowercased() == "otf" ? "OpenType" : "TrueType"
            return ("WinLift \(file.deletingPathExtension().lastPathComponent) (\(format))", file.lastPathComponent)
        }.sorted { $0.name < $1.name }
    }

    var fontFileRules: String {
        // DirectWrite enumerates the Windows font registry, including files staged before Wine initialized.
        let entries = fonts.map { "HKLM,\"\(Self.fontKey)\",\"\($0.name)\",0x1000,\"\($0.file)\"" }
        return "\n[FontFiles]\n" + entries.joined(separator: "\n") + "\n"
    }

    func isIntact(in prefix: URL, revision: String) -> Bool {
        let user = prefix.appendingPathComponent("user.reg")
        let system = prefix.appendingPathComponent("system.reg")
        guard !aliases.isEmpty, !links.isEmpty, !fonts.isEmpty,
              let userData = try? Data(contentsOf: user, options: .mappedIfSafe),
              Self.values(in: userData, key: #"Software\\WinLift\\Fonts"#)["compatibility-\(revision.lowercased())"] == "\"1\"",
              aliases.isSubset(of: Set(Self.values(in: userData, key: #"Software\\Wine\\Fonts\\Replacements"#).keys)),
              let systemData = try? Data(contentsOf: system, options: .mappedIfSafe) else { return false }
        let registeredFonts = Self.values(in: systemData, key: Self.fontKey.replacingOccurrences(of: "\\", with: "\\\\"))
        guard fonts.allSatisfy({ registeredFonts[$0.name.lowercased()] == "\"\($0.file.lowercased())\"" }) else { return false }
        let registeredLinks = Self.values(in: systemData, key: #"Software\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink"#)
        return links.allSatisfy { family, expected in
            guard let value = registeredLinks[family], value.hasPrefix("str(7):\"") else { return false }
            let entries = Set(value.dropFirst("str(7):\"".count).dropLast().components(separatedBy: "\\0"))
            return expected.allSatisfy(entries.contains)
        }
    }

    static func values(in data: Data, key: String) -> [String: String] {
        let header = Data("\n[\(key)]".utf8)
        guard let section = data.range(of: header) else { return [:] }
        let lines = section.upperBound..<data.endIndex
        let end = data.range(of: Data("\n[".utf8), in: lines)?.lowerBound ?? data.endIndex
        let body = String(decoding: data[section.upperBound..<end], as: UTF8.self)
        var values: [String: String] = [:]
        for line in body.split(whereSeparator: \.isNewline) {
            guard line.first == "\"", let separator = line.range(of: "\"=") else { continue }
            values[line[line.index(after: line.startIndex)..<separator.lowerBound].lowercased()] =
                line[separator.upperBound...].lowercased()
        }
        return values
    }

    private static func registryName(_ name: Substring) -> String {
        // Wine's registry files escape non-ASCII names as UTF-16 code units.
        name.utf16.map { code in
            code < 128 ? String(UnicodeScalar(UInt32(code))!) : String(format: "\\x%04x", code)
        }.joined().lowercased()
    }
}
