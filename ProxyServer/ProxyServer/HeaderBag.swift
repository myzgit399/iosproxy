import Foundation

/// Mirrors the Android proxy's `readHeaders` behaviour: first value wins,
/// except Cookie / Set-Cookie, which are joined with "; ".
struct HeaderBag {
    private(set) var all: [(name: String, value: String)] = []

    subscript(name: String) -> String? {
        let lower = name.lowercased()
        return all.first { $0.name.lowercased() == lower }?.value
    }

    mutating func add(name: String, value: String) {
        let lower = name.lowercased()
        if let index = all.firstIndex(where: { $0.name.lowercased() == lower }) {
            if lower == "cookie" || lower == "set-cookie" {
                all[index].value += "; " + value
            }
            return
        }
        all.append((name, value))
    }

    var isEmpty: Bool { all.isEmpty }
}
