import Foundation
import MacPerfMonitorCore

/// A resolved "what is this process?" explanation for the UI — either a curated
/// glossary entry or a best-effort derived line.
struct ResolvedDescription: Equatable {
    var title: String
    var detail: String
    var category: String
    var vendor: String?
    var url: String?
    var expectedHigh: Bool
    /// false when derived generically (no curated entry yet).
    var curated: Bool
}

/// Answers "what is this process?" from the glossary shipped in the app. Every
/// lookup happens on-device, and the glossary changes only with an app update.
@MainActor
final class ProcessGlossaryStore {
    static let shared = ProcessGlossaryStore()

    let glossary: ProcessGlossary

    init() {
        glossary = Self.bundled() ?? ProcessGlossary(version: 0, entries: [])
    }

    /// The explanation for a process — a curated entry if we have one, else a derived
    /// generic line so the UI always shows something.
    func describe(name: String, bundleID: String?, path: String?) -> ResolvedDescription {
        if let e = glossary.lookup(name: name, bundleID: bundleID, path: path) {
            return ResolvedDescription(
                title: e.title, detail: e.description, category: e.category, vendor: e.vendor,
                url: e.url, expectedHigh: e.expectedHigh ?? false, curated: true)
        }
        let g = ProcessGlossary.generic(name: name, bundleID: bundleID, path: path)
        return ResolvedDescription(
            title: g.title, detail: g.detail, category: g.category, vendor: nil, url: nil,
            expectedHigh: false, curated: false)
    }

    private static func bundled() -> ProcessGlossary? {
        guard let url = Bundle.main.url(forResource: "glossary", withExtension: "json"),
            let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder().decode(ProcessGlossary.self, from: data)
    }
}
