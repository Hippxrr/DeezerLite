import Foundation
import Observation

/// Langue de l'app, choisie dans Réglages > Général. Les vues lisent leurs textes avec `tr`, qui passe par ce magasin
/// observé par SwiftUI : changer de langue met à jour ce qui est affiché, sans relancer l'app.
enum AppLanguage: String, CaseIterable, Identifiable {
    case fr, en, es

    var id: String { rawValue }

    /// Nom de la langue, toujours dans cette langue.
    var title: String {
        switch self {
        case .fr: "Français"
        case .en: "English"
        case .es: "Español"
        }
    }
}

@Observable
final class LanguageStore {
    static let shared = LanguageStore()

    private(set) var current: AppLanguage
    /// Page de connexion affichée (voir `Player.loggedIn`) : ses textes et ses messages sont toujours en anglais.
    var loginOpen = false
    /// Langue des textes affichés.
    var shown: AppLanguage { loginOpen ? .en : current }

    /// Dates et mois dans la langue choisie.
    var locale: Locale { Locale(identifier: current.rawValue) }

    private init() {
        let saved = UserDefaults.standard.string(forKey: "language").flatMap(AppLanguage.init(rawValue:))
        // Premier lancement : celle de l'iPhone si l'app la connaît, sinon le français.
        let system = Locale.preferredLanguages.first.flatMap { AppLanguage(rawValue: String($0.prefix(2))) }
        current = saved ?? system ?? .fr
    }

    func select(_ language: AppLanguage) {
        current = language
        UserDefaults.standard.set(language.rawValue, forKey: "language")
    }
}

/// Texte dans la langue choisie ; `french` en est la clé (voir `Translations`).
func tr(_ french: String) -> String {
    let language = LanguageStore.shared.shown
    guard language != .fr, let text = Translations.table[french] else { return french }
    return language == .en ? text.en : text.es
}

/// Message du cœur, en français : traduit s'il est connu, sinon morceau par morceau autour de « : » (« Deezer a refusé ce
/// titre : … » garde la réponse de Deezer telle quelle).
func trCore(_ message: String) -> String {
    guard LanguageStore.shared.shown != .fr, Translations.table[message] == nil,
          let sep = message.range(of: " : ") ?? message.range(of: ": ") else { return tr(message) }
    return tr(String(message[..<sep.lowerBound])) + ": " + trCore(String(message[sep.upperBound...]))
}

/// Sous-titre d'une carte ou d'une page, assemblé en français par le cœur (« Artiste · 1 234 fans », « 12 titres ») :
/// traduit à l'affichage, morceau par morceau. Un nom (artiste, créateur d'une playlist) reste tel quel.
func trCard(_ subtitle: String) -> String {
    // En français, seulement « 1 titres » à corriger.
    guard LanguageStore.shared.current != .fr || subtitle.hasSuffix("1 titres") else { return subtitle }
    return subtitle.components(separatedBy: " · ").map { part in
        if ["Artiste", "Album", "Single", "Compilation", "Genre", "Podcast"].contains(part) { return tr(part) }
        if let mid = part.range(of: " titres chargés sur ") {
            return tr("%@ titres chargés sur %@", String(part[..<mid.lowerBound]), String(part[mid.upperBound...]))
        }
        let count = part.dropLast(" titres".count)
        guard part.hasSuffix(" titres"), !count.isEmpty, count.allSatisfy(\.isNumber) else { return part }
        return count == "1" ? tr("1 titre") : tr("%@ titres", String(count))
    }.joined(separator: " · ")
}

/// Texte à variables : `%@` y marque leur place, dans chaque langue.
func tr(_ french: String, _ values: String...) -> String {
    String(format: tr(french), arguments: values.map { $0 as NSString })
}
