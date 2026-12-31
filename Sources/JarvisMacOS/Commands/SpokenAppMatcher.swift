import AppKit
import Foundation

/// App names on this Mac, used to bias live recognition and to repair a
/// misheard name ("open groom" → "open Google Chrome").
struct SpokenAppMatcher {
    let names: [String]
    private let keys: [(name: String, key: String, isOpen: Bool)]

    init(names: [String]) {
        self.names = names
        keys = names.flatMap { name -> [(name: String, key: String, isOpen: Bool)] in
            let words = name.split(separator: " ").map(String.init)
            // People say "Chrome", not "Google Chrome".
            let spoken = words.count > 1 ? [name, words[words.count - 1]] : [name]
            return spoken.map { (name, Self.key($0), Self.startsOpen($0)) }.filter { $0.1.count >= 3 }
        }
    }

    static func installed() -> SpokenAppMatcher {
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                       NSHomeDirectory() + "/Applications"]
        var seen = Set<String>()
        let names = folders.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
            .filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
            .filter { seen.insert($0.lowercased()).inserted }
        return SpokenAppMatcher(names: names)
    }

    func contains(_ name: String) -> Bool { names.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }

    /// The one installed app that sounds like `spoken`, or nil when none or several do.
    func match(_ spoken: String) -> String? {
        let key = Self.key(spoken)
        guard key.count >= 3 else { return nil }
        // Vowels are left out of the keys, but nobody hears "account" for "Keynote".
        let keys = keys.filter { $0.isOpen == Self.startsOpen(spoken) }
        let exact = Set(keys.filter { $0.key == key }.map(\.name))
        if !exact.isEmpty { return exact.count == 1 ? exact.first : nil }
        guard key.count >= 4 else { return nil }
        let near = Set(keys.filter { $0.key.count >= 4 && Self.oneEditApart($0.key, key) }.map(\.name))
        return near.count == 1 ? near.first : nil
    }

    /// Consonants that speech engines confuse share a letter; vowels are dropped.
    static func key(_ text: String) -> String {
        var letters = text.lowercased().filter { $0.isLetter || $0.isNumber }
        for (sound, letter) in [("ch", "k"), ("ph", "f"), ("ck", "k")] {
            letters = letters.replacingOccurrences(of: sound, with: letter)
        }
        let groups: [Character: Character] = ["g": "k", "c": "k", "q": "k", "d": "t", "b": "p", "v": "f", "z": "s"]
        var key = ""
        for letter in letters where !"aeiouhy".contains(letter) {
            let mapped = groups[letter] ?? letter
            if key.last != mapped { key.append(mapped) }
        }
        return key
    }

    private static func startsOpen(_ text: String) -> Bool { text.lowercased().first { $0.isLetter }.map("aeiou".contains) ?? false }

    private static func oneEditApart(_ a: String, _ b: String) -> Bool {
        let (short, long) = a.count <= b.count ? (Array(a), Array(b)) : (Array(b), Array(a))
        guard long.count - short.count <= 1 else { return false }
        let prefix = zip(short, long).prefix { $0 == $1 }.count
        let skip = long.count == short.count ? 1 : 0
        return Array(short.dropFirst(prefix + skip)) == Array(long.dropFirst(prefix + 1))
    }

    /// Fixes tense and a misheard app name in a simple open/close command.
    /// Names that already mean something (an app, site or known target) are kept.
    func repair(_ command: String) -> String {
        var words = command.split(separator: " ").map(String.init)
        guard let first = words.first else { return command }
        let verbs = ["opened": "open", "closed": "close", "open": "open", "close": "close", "launch": "open", "quit": "close"]
        guard let verb = verbs[first.lowercased()], (2...4).contains(words.count) else { return command }
        if ["opened", "closed"].contains(first.lowercased()) { words[0] = verb }
        let repaired = words.joined(separator: " ")
        let target = words.dropFirst().joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)
        guard AppAliasResolver.knownAppName(target) == nil, !contains(target),
              OpenTargetResolver.siteURL(for: target.lowercased()) == nil else { return repaired }
        let simple: Bool
        switch corePrepareCommandPlan(raw: repaired).actions.map(RustPipeline.map) {
        case nil: simple = true
        case .some(let plan):
            guard plan.count == 1 else { return repaired }
            switch plan[0] {
            case .openApp(let name), .closeApp(let name): simple = !contains(name)
            default: simple = false
            }
        }
        guard simple, let app = match(target) else { return repaired }
        return "\(verb) \(app)"
    }

    /// Phrases live recognition should expect, most useful first. The engine
    /// weighs a short list better than a long one.
    @MainActor
    func vocabulary(routines: [String]) -> [String] {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        // Short words need their whole phrase: alone, "mute" is heard as "news".
        let commands = ["Jarvis", "Hey Jarvis", "Jarvis mute", "Jarvis unmute", "Jarvis pause", "Jarvis play", "Jarvis resume",
                        "Jarvis next song", "Jarvis previous song", "Jarvis open", "Jarvis close", "Jarvis set volume to",
                        "Jarvis volume up", "Jarvis volume down", "Jarvis increase brightness", "Jarvis decrease brightness",
                        "Jarvis take me to Downloads", "Jarvis what time is it", "Jarvis stop listening",
                        "Jarvis open Chrome", "Jarvis close Chrome", "Jarvis open Brave", "Jarvis close Brave",
                        "Jarvis open WhatsApp", "Jarvis close WhatsApp", "Jarvis open Spotify", "Jarvis open YouTube",
                        "ChatGPT", "GitHub"]
        var seen = Set<String>()
        return (commands + routines + running + names).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            .prefix(80).map { $0 }
    }
}
