import Observation
import SwiftUI

/// Couleurs de l'app. Les dix thèmes de la version bureau, en couleurs unies : une couleur et le fond qui va avec. Avant, le fond
/// et la couleur se choisissaient à part, et peu de mélanges allaient bien ensemble.
/// Les vues lisent `Theme.accent` / `Theme.background` : la lecture passe par `ThemeStore`, observé par SwiftUI,
/// donc changer de thème recolore aussitôt tout ce qui est affiché, sans rien reconstruire.
/// Chaque couleur a sa version sombre et sa version claire : iOS prend la bonne selon le mode affiché
/// (Réglages > Apparence > Mode), sans que les vues aient à s'en occuper.
enum Theme {
    struct Palette: Identifiable, Equatable {
        let id: String
        let name: String
        /// Couleurs construites une seule fois (une couleur refaite à chaque lecture n'est jamais égale à la
        /// précédente : redessins en trop, animations qui repartent).
        let accent: Color
        /// L'accent en texte ou en icône : éclairci en mode sombre, comme sur la version bureau (l'indigo sur son fond gris ne se
        /// lisait presque pas).
        let accentText: Color
        /// Fond clair : blanc à peine teinté par l'accent.
        let background: Color
        /// Texte posé sur l'accent : noir sur les accents très clairs du mode sombre, blanc sinon.
        let onAccent: Color

        /// `light` : accent en mode clair, foncé pour rester lisible sur fond blanc.
        init(id: String, name: String, accent: UInt32, background: UInt32, light: UInt32? = nil, darkText: Bool = false) {
            self.id = id
            self.name = name
            let light = light ?? accent
            self.accent = Theme.dynamic(dark: accent, light: light)
            accentText = Theme.dynamic(dark: Theme.blend(accent, 0xFFFFFF, 0.38), light: light)
            self.background = Theme.dynamic(dark: background, light: Theme.blend(0xF7F7FA, light, 0.05))
            onAccent = Color(UIColor { $0.userInterfaceStyle == .dark && darkText ? .black : .white })
        }
    }

    static let palettes: [Palette] = [
        Palette(id: "violet", name: "Violet", accent: 0xA238FF, background: 0x111013),
        Palette(id: "vert", name: "Vert", accent: 0x1ED760, background: 0x121212, light: 0x137A3A, darkText: true),
        Palette(id: "rouge", name: "Rouge", accent: 0xFA2D48, background: 0x1E1E20, light: 0xD81E38),
        Palette(id: "rubis", name: "Rubis", accent: 0xFF0033, background: 0x030303, light: 0xD0002A),
        Palette(id: "cyan", name: "Cyan", accent: 0x28E0E6, background: 0x000000, light: 0x0A7A86, darkText: true),
        Palette(id: "orange", name: "Orange", accent: 0xFF5500, background: 0x121212, light: 0xC94400),
        Palette(id: "indigo", name: "Indigo", accent: 0x5865F2, background: 0x313338),
        Palette(id: "graphite", name: "Graphite", accent: 0xE9E9E7, background: 0x191919, light: 0x1C1C1E, darkText: true),
        Palette(id: "glacier", name: "Glacier", accent: 0x88C0D0, background: 0x2E3440, light: 0x3B7A8C, darkText: true),
        Palette(id: "ocean", name: "Océan", accent: 0x1D9BF0, background: 0x15202B, light: 0x0F74BD),
    ]
    /// Thème d'avant : le plus proche parmi les nouveaux, comme sur la version bureau. Sinon l'app repassait en violet.
    fileprivate static let old = ["rose": "rouge", "red": "rouge", "emerald": "vert", "lime": "vert", "amber": "orange"]

    static var accent: Color { ThemeStore.shared.palette.accent }
    static var accentText: Color { ThemeStore.shared.palette.accentText }
    static var background: Color { ThemeStore.shared.palette.background }
    /// Texte posé sur la couleur d'accent (noir sur les accents très clairs du mode sombre, comme Graphite ou Cyan).
    static var onAccent: Color { ThemeStore.shared.palette.onAccent }
    /// Vert de la coche des titres téléchargés (réglage « Coche verte »), celui de l'app Deezer : coche noire dessus.
    static let downloadGreen = Color(red: 78 / 255, green: 175 / 255, blue: 77 / 255)
    /// Cartes et emplacements vides : un voile blanc sur fond sombre, un voile gris sur fond clair.
    static let card = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.06) : UIColor(white: 0, alpha: 0.05) })
    /// Trois arrondis dans toute l'app : pochettes, cartes et boutons, fenêtres. Avant, plus de quinze valeurs, de 4 à 28.
    static let cover: CGFloat = 6
    static let radius: CGFloat = 8
    static let window: CGFloat = 16

    static func dynamic(dark: UInt32, light: UInt32) -> Color {
        let (d, l) = (uiColor(dark), uiColor(light))
        return Color(UIColor { $0.userInterfaceStyle == .dark ? d : l })
    }

    private static func uiColor(_ v: UInt32) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    /// `a` mélangé à `b` dans la proportion `t` (0 = tout `a`).
    fileprivate static func blend(_ a: UInt32, _ b: UInt32, _ t: Double) -> UInt32 {
        func mix(_ shift: UInt32) -> UInt32 {
            let x = Double((a >> shift) & 0xFF), y = Double((b >> shift) & 0xFF)
            return UInt32((x + (y - x) * t).rounded()) << shift
        }
        return mix(16) | mix(8) | mix(0)
    }
}

/// Mode d'affichage choisi dans Réglages > Apparence.
enum Appearance: String, CaseIterable {
    case dark, light, system

    var title: String {
        switch self {
        case .dark: tr("Sombre")
        case .light: tr("Clair")
        case .system: tr("Système")
        }
    }

    /// `.unspecified` : celui de l'iPhone (il suit le passage jour / nuit s'il est automatique).
    var style: UIUserInterfaceStyle {
        switch self {
        case .dark: .dark
        case .light: .light
        case .system: .unspecified
        }
    }
}

@Observable
final class ThemeStore {
    static let shared = ThemeStore()

    private(set) var palette: Theme.Palette
    /// Sombre (celui d'origine), clair, ou celui de l'iPhone.
    private(set) var appearance: Appearance

    private init() {
        let saved = UserDefaults.standard.string(forKey: "theme") ?? ""
        let id = Theme.old[saved] ?? saved
        palette = Theme.palettes.first { $0.id == id } ?? Theme.palettes[0]
        appearance = Appearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .dark
    }

    func setAppearance(_ a: Appearance) {
        appearance = a
        // Sombre (par défaut) : rien de gardé.
        if a == .dark { UserDefaults.standard.removeObject(forKey: "appearance") } else { UserDefaults.standard.set(a.rawValue, forKey: "appearance") }
        let style = a.style
        Task { @MainActor in Self.applyStyle(style, animated: true) }
    }

    /// Le mode est posé sur les fenêtres de l'app (pas CarPlay), jamais avec `preferredColorScheme` : son `nil` n'efface
    /// pas toujours le mode déjà imposé, et « Système » restait alors bloqué sur le dernier choix.
    @MainActor
    static func applyStyle(_ style: UIUserInterfaceStyle, animated: Bool = false) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows where window.overrideUserInterfaceStyle != style {
                if animated {
                    UIView.transition(with: window, duration: 0.3, options: .transitionCrossDissolve, animations: {
                        window.overrideUserInterfaceStyle = style
                    })
                } else {
                    window.overrideUserInterfaceStyle = style
                }
            }
        }
    }

    func select(_ id: String) {
        guard let p = Theme.palettes.first(where: { $0.id == id }) else { return }
        palette = p
        UserDefaults.standard.set(id, forKey: "theme")
    }
}

func formatTime(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded(.down)))
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// Créé une fois (avant, un par épisode affiché).
private let isoDay: DateFormatter = {
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.calendar = Calendar(identifier: .gregorian)
    parser.timeZone = .autoupdatingCurrent // gardé toute la session : le fuseau peut changer en voyage
    parser.dateFormat = "yyyy-MM-dd"
    return parser
}()

/// Date « AAAA-MM-JJ » de Deezer en toutes lettres : « 20 octobre 2026 », « Aujourd'hui » ou « Hier ».
/// Une date incomplète (« 2026 », « 2026-10 ») ou illisible est rendue telle quelle.
func formatDay(_ iso: String) -> String {
    guard let date = isoDay.date(from: String(iso.prefix(10))) else { return iso }
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return tr("Aujourd'hui") }
    if calendar.isDateInYesterday(date) { return tr("Hier") }
    return date.formatted(.dateTime.day().month(.wide).year().locale(LanguageStore.shared.locale))
}

/// Fond du thème, sous le contenu d'une page. Posé sur chaque page : la pile de navigation a son propre
/// fond, qui cachait celui posé derrière la barre d'onglets. À part pour suivre le réglage dès qu'il change.
private struct PageBackground: ViewModifier {
    func body(content: Content) -> some View {
        content.background(Theme.background.ignoresSafeArea())
    }
}

extension View {
    func pageBackground() -> some View { modifier(PageBackground()) }

    /// Surface de l'app : Liquid Glass qui réagit au toucher (iOS 26), carte sombre sur les iOS plus anciens.
    /// `tint` : verre teinté (bouton principal, choix sélectionné) ; `material` : repli flou plutôt qu'opaque
    /// pour ce qui flotte au-dessus du contenu (mini-lecteur, bulles).
    @ViewBuilder
    func surface<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = true, material: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if interactive {
                self.modifier(InteractiveGlass(shape: shape, tint: tint))
            } else {
                self.glassEffect(liquidGlass(tint: tint, interactive: false), in: shape)
            }
        } else {
            self.flatSurface(shape, tint: tint, material: material)
        }
        #else
        self.flatSurface(shape, tint: tint, material: material)
        #endif
    }

    @ViewBuilder
    private func flatSurface<S: Shape>(_ shape: S, tint: Color?, material: Bool) -> some View {
        if let tint {
            self.background(tint, in: shape)
        } else if material {
            self.background(.ultraThinMaterial, in: shape)
        } else {
            self.background(Theme.card, in: shape)
        }
    }
}

extension View {
    /// Fond d'une feuille (Réglages, Crédits) : celui de l'app. Avec Liquid Glass, pas de fond opaque : la feuille d'iOS 26
    /// reste en verre. Avant, un dégradé de la couleur du thème ou de la pochette en haut.
    @ViewBuilder
    func sheetBackground() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self
        } else {
            self.pageBackground()
        }
        #else
        self.pageBackground()
        #endif
    }
}

extension EnvironmentValues {
    /// `false` : le verre des surfaces ne réagit plus au doigt (pages cachées sous le grand lecteur).
    @Entry var glassReactsToTouch = true
}

#if compiler(>=6.2)
/// Verre qui réagit au toucher, sauf quand la page est cachée sous le grand lecteur : iOS fait réagir le verre au doigt
/// même à travers ce qui est posé par-dessus (le lecteur), et l'effet d'appui apparaissait sur la page quand il descendait.
@available(iOS 26.0, *)
private struct InteractiveGlass<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    @Environment(\.glassReactsToTouch) private var reacts

    func body(content: Content) -> some View {
        content.glassEffect(liquidGlass(tint: tint, interactive: reacts), in: shape)
    }
}

@available(iOS 26.0, *)
private func liquidGlass(tint: Color?, interactive: Bool) -> Glass {
    var glass = Glass.regular
    if let tint { glass = glass.tint(tint) }
    return interactive ? glass.interactive() : glass
}
#endif
