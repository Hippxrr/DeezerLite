import PhotosUI
import SwiftUI

/// Pose le mode choisi sur la fenêtre dès qu'elle existe, avant le premier affichage.
private struct WindowStyle: UIViewRepresentable {
    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            window?.overrideUserInterfaceStyle = ThemeStore.shared.appearance.style
        }
    }

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ uiView: Probe, context: Context) {}
}

/// Au lancement : le logo de l'écran de démarrage d'iOS, repris exactement au même endroit, pendant que les copies du
/// téléphone sont lues. Puis ses lignes s'écartent et filent vers la droite en se raccourcissant, pendant que le
/// fond disparaît sur l'app déjà remplie et immobile. Moins d'une seconde, jamais bloqué.
/// « Réduire les animations » : simple fondu.
private struct LaunchCover: View {
    @Environment(Player.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let done: () -> Void
    /// 0 : le logo tel quel ; 1 : lignes écartées ; 2 : lignes parties vers la droite.
    @State private var phase = 0
    @State private var logoOpacity: Double = 1
    @State private var backgroundOpacity: Double = 1
    @State private var coverOpacity: Double = 1
    @State private var leaving = false

    var body: some View {
        ZStack {
            Color("LaunchBackground").opacity(backgroundOpacity)
            LaunchLines(phase: phase).opacity(logoOpacity)
        }
        .ignoresSafeArea()
        .opacity(coverOpacity)
        .allowsHitTesting(!leaving)
        .accessibilityHidden(true)
        .task {
            let start = Date()
            // Copies lues, et au moins un court instant pour que l'animation ne paraisse pas saccadée. Au plus 1 s.
            while Date().timeIntervalSince(start) < 1, !player.launchReady || Date().timeIntervalSince(start) < 0.15 {
                // Annulée : l'écran de lancement est retiré tout de suite (jamais laissé par-dessus l'app). Avant, l'erreur
                // était ignorée et la boucle tournait à vide jusqu'à 1 s.
                guard (try? await Task.sleep(for: .milliseconds(30))) != nil else { done(); return }
            }
            leaving = true
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.3)) { coverOpacity = 0 } completion: { done() }
                return
            }
            // Étapes enchaînées à la vraie fin de chaque animation. Avant, des attentes fixes : l'écran était retiré 80 ms avant
            // la fin du fondu.
            // 1. Les lignes s'écartent.
            withAnimation(.easeOut(duration: 0.18)) { phase = 1 } completion: {
                // 2. Elles filent vers la droite ; l'app apparaît derrière.
                withAnimation(.easeIn(duration: 0.2)) { phase = 2 }
                withAnimation(.easeOut(duration: 0.15).delay(0.2)) { logoOpacity = 0 }
                withAnimation(.easeOut(duration: 0.35).delay(0.1)) { backgroundOpacity = 0 } completion: { done() }
            }
        }
    }
}

/// Le logo (120 points, comme l'écran de démarrage d'iOS) redessiné en ses trois lignes, qui bougent chacune seule. Au repos, la
/// vraie image est posée par-dessus : le départ est identique au logo d'iOS. Avant, un cœur fait de neuf barres.
private struct LaunchLines: View {
    let phase: Int
    private static let color = Color(red: 148 / 255, green: 74 / 255, blue: 240 / 255)

    var body: some View {
        ZStack {
            line(top: 34, bottom: 22, radius: 34, tip: 0.459).offset(x: phase == 0 ? 0 : 5)
            line(top: 12, bottom: 34, radius: 17, tip: 0.606).offset(x: phase == 0 ? 0 : -5)
            LaunchBar().fill(Self.color)
                .scaleEffect(x: phase == 2 ? 0 : 1, anchor: UnitPoint(x: 0.53125, y: 0.5)) // bout droit de la barre
            // Image d'iOS au repos, retirée d'un coup au départ (les lignes dessous ont la même forme).
            Image("LaunchLogo").resizable()
                .opacity(phase == 0 ? 1 : 0)
                .transaction { $0.animation = nil }
        }
        .frame(width: 120, height: 120)
    }

    /// À la fin, la ligne se raccourcit par ses deux bouts, vers la pointe droite du D. `tip` : où est cette pointe sur la
    /// ligne (pas au milieu : les deux bouts n'ont pas la même longueur).
    private func line(top: CGFloat, bottom: CGFloat, radius: CGFloat, tip: CGFloat) -> some View {
        LaunchArc(top: top, bottom: bottom, radius: radius)
            .trim(from: phase == 2 ? tip : 0, to: phase == 2 ? tip : 1)
            .stroke(Self.color, lineWidth: 8.5 * 1.2)
    }
}

/// Mesures du logo dans un carré de 100 (voir tools/make_icon.py de la version PC), décalées de 0,875 pour le centrer.
private func launchPoint(_ x: CGFloat, _ y: CGFloat, in rect: CGRect) -> CGPoint {
    CGPoint(x: rect.minX + (x + 0.875) * rect.width / 100, y: rect.minY + y * rect.height / 100)
}

/// Une ligne en D : du bout gauche du haut, autour de la pointe droite, au bout gauche du bas.
private struct LaunchArc: Shape {
    let top: CGFloat
    let bottom: CGFloat
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: launchPoint(top, 50 - radius, in: rect))
        path.addLine(to: launchPoint(48, 50 - radius, in: rect))
        path.addArc(center: launchPoint(48, 50, in: rect), radius: radius * rect.width / 100,
                    startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: launchPoint(bottom, 50 + radius, in: rect))
        return path
    }
}

/// La barre du milieu, arrondie à droite.
private struct LaunchBar: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: launchPoint(24, 45.75, in: rect))
        path.addLine(to: launchPoint(48, 45.75, in: rect))
        path.addArc(center: launchPoint(48, 50, in: rect), radius: 4.25 * rect.width / 100,
                    startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: launchPoint(24, 54.25, in: rect))
        path.closeSubpath()
        return path
    }
}

/// Petit message de confirmation (ajouté à la file, à une playlist…) : disparaît seul. Posé sur l'app et aussi sur la
/// feuille des Réglages : posé seulement sur l'app, il restait caché sous elle.
private struct ToastOverlay: ViewModifier {
    @Environment(Player.self) private var player

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                ZStack {
                    if let text = player.toast {
                        Text(text)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .surface(Capsule(), interactive: false, material: true)
                            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
                            .padding(.top, 40)
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .id(text)
                    }
                }
                // Sur le message seul : posée sur toute l'app, ce qui changeait en même temps qu'un message (playlist
                // supprimée, erreur de lecture…) s'animait aussi en ressort.
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: player.toast)
            }
    }
}

extension View {
    func toastOverlay() -> some View { modifier(ToastOverlay()) }
}

struct RootView: View {
    @Environment(Player.self) private var player
    @Environment(\.scenePhase) private var phase
    /// Animation de lancement : seulement quand l'app s'ouvre à l'écran (pas lancée en arrière-plan par CarPlay ou l'audio).
    @State private var launchCover = UIApplication.shared.applicationState != .background

    var body: some View {
        Group {
            switch player.loggedIn {
            case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case false?: LoginView()
            case true?: MainTabs()
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .background(WindowStyle())
        .onChange(of: phase) { _, now in
            if now == .active { ThemeStore.applyStyle(ThemeStore.shared.appearance.style) } else { QuickAction.publish(player) }
        }
        .modifier(UpdateNotice()) // nouvelle version sur GitHub, sous l'animation de lancement
        .tint(Theme.accentText)
        .toastOverlay()
        .overlay {
            if launchCover {
                LaunchCover { launchCover = false }
            }
        }
        // Grand lecteur présenté par iOS : le message s'affiche sur lui (voir `PlayerCover`). Réglages ouverts : à leur fermeture.
        .alert("Deezer Lite", isPresented: Binding(get: { player.message != nil && !player.covered }, set: { if !$0 { player.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(player.message ?? "")
        }
    }
}

/// Connexion, toujours en anglais (voir `LanguageStore.loginOpen`). Alignée à gauche, comme les pages de l'app. Avant : le logo, le
/// nom de l'app en gros, et tout au centre.
struct LoginView: View {
    @Environment(Player.self) private var player
    @State private var arl = ""
    @State private var busy = false
    @State private var web = false
    @State private var showArl = false

    var body: some View {
        // Défilable : sur un petit iPhone (SE), le champ arl passait sous le clavier. Toute la hauteur quand il y a la place.
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(tr("Se connecter")).font(.largeTitle.bold())
                    Text(tr("Deezer s'ouvre dans sa propre page. L'app ne voit jamais ton mot de passe."))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .padding(.top, 8)
                    Button { web = true } label: {
                        HStack {
                            if busy { ProgressView().tint(Theme.onAccent) }
                            Text(busy ? tr("Connexion…") : tr("Continuer avec Deezer")).font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .foregroundStyle(Theme.onAccent)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                    }
                    .buttonStyle(.pressable)
                    .disabled(busy)
                    .padding(.top, 28)

                    // Autre moyen : coller le cookie « arl » (comme sur la version bureau).
                    Divider().padding(.top, 28)
                    Button { withAnimation(.snappy) { showArl.toggle() } } label: {
                        HStack {
                            Text(tr("Utiliser un cookie arl"))
                            Spacer()
                            Image(systemName: "chevron.down").font(.caption.weight(.semibold)).rotationEffect(.degrees(showArl ? 180 : 0))
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showArl {
                        HStack(spacing: 10) {
                            SecureField("arl", text: $arl)
                                .textContentType(.password)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.go)
                                .onSubmit(loginWithArl)
                            Button(action: loginWithArl) { Image(systemName: "arrow.right.circle.fill").font(.title2) }
                                .disabled(arl.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                                .accessibilityLabel(tr("Se connecter"))
                        }
                        .padding(14)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: 420) // iPad et iPhone couché : pas étiré sur toute la largeur
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Theme.background.ignoresSafeArea())
        .sheet(isPresented: $web) {
            WebLoginSheet { cookie in login(cookie) }
        }
    }

    private func loginWithArl() { login(arl) }

    private func login(_ value: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !busy else { return }
        busy = true
        Task {
            await player.login(arl: value)
            busy = false
            arl = "" // l'arl ne reste pas dans un champ de l'interface
        }
    }
}

/// Les trois onglets ; chacun a sa propre pile de navigation et le mini-lecteur au-dessus de la barre d'onglets.
struct MainTabs: View {
    /// Onglet ouvert au lancement (Réglages › Barre d'onglets) : Accueil, Recherche, Bibliothèque, ou le dernier ouvert.
    static var launchTab: Int {
        let d = UserDefaults.standard
        switch d.string(forKey: "startTab") ?? "home" {
        case "search": return 1
        case "library": return 2
        case "last": return min(max(d.integer(forKey: "lastTab"), 0), 2)
        default: return 0
        }
    }

    @Environment(Player.self) private var player
    @State private var tab = MainTabs.launchTab
    @State private var picked: PhotosPickerItem?
    @State private var lovedName = ""
    /// Photo choisie, à cadrer avant de devenir la pochette.
    @State private var crop: CoverCrop?
    /// MP3 choisi (copie pour l'app), lu une fois le sélecteur fermé.
    @State private var pickedMp3: URL?
    @State private var mp3Name = ""
    /// Réglages > Apparence : onglets sans leur nom, icônes seules.
    @AppStorage("tabLabelsHidden") private var tabLabelsHidden = false
    /// Réglages › Apparence, option : la recherche à part, à droite de la barre d'iOS (voir `searchRole`).
    @AppStorage("tabBarSearchApart") private var tabBarSearchApart = false
    /// Nouvel appui sur l'onglet Recherche déjà ouvert : ouvre le clavier.
    @State private var searchFocus = 0

    /// Onglet choisi. iOS passe aussi par ici quand on rappuie sur l'onglet déjà ouvert.
    private var selection: Binding<Int> {
        Binding(get: { tab }, set: { new in
            if new == 1 && tab == 1 { searchFocus += 1 }
            tab = new
            UserDefaults.standard.set(new, forKey: "lastTab") // pour « Dernier ouvert » au prochain lancement
        })
    }

    private static var tabTitles: [String?] { [tr("Accueil"), tr("Recherche"), tr("Bibliothèque")] }

    /// Change le nom des onglets directement sur la barre d'iOS : SwiftUI ne relit pas le contenu de `tabItem` une fois
    /// la barre affichée, et il fallait relancer l'app.
    private static func applyTabTitles(_ titles: [String?]) {
        func tabBar(in controller: UIViewController?) -> UITabBarController? {
            guard let controller else { return nil }
            if let found = controller as? UITabBarController { return found }
            return controller.children.lazy.compactMap { tabBar(in: $0) }.first
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for window in scenes.flatMap(\.windows) {
            guard let items = tabBar(in: window.rootViewController)?.tabBar.items else { continue }
            for (item, title) in zip(items, titles) { item.title = title }
        }
    }

    /// Contenu d'un onglet : l'icône, et son nom sauf si l'option le masque (VoiceOver le lit toujours).
    @ViewBuilder
    private func tabLabel(_ title: String, _ icon: Image) -> some View {
        icon.accessibilityLabel(title)
        if !tabLabelsHidden { Text(title) }
    }

    /// Jusqu'à iOS 26.0 : onglets classiques, le mini-lecteur est posé par-dessus (voir `body`).
    private var classicTabs: some View {
        TabView(selection: selection) {
            TabStack(active: tab == 0) { HomeView() }
                .tabItem { tabLabel(tr("Accueil"), Image(uiImage: TabIcons.home)) }
                .tag(0)
            TabStack(active: tab == 1, popRequest: searchFocus) { SearchView(focusRequest: searchFocus) }
                .tabItem { tabLabel(tr("Recherche"), Image(systemName: "magnifyingglass")) }
                .tag(1)
            TabStack(active: tab == 2) { LibraryView() }
                .tabItem { tabLabel(tr("Bibliothèque"), Image(uiImage: TabIcons.library)) }
                .tag(2)
        }
        .onChange(of: tabLabelsHidden) { _, hidden in Self.applyTabTitles(hidden ? [nil, nil, nil] : Self.tabTitles) }
        // Autre langue : le nom des onglets suit tout de suite.
        .onChange(of: LanguageStore.shared.current) { if !tabLabelsHidden { Self.applyTabTitles(Self.tabTitles) } }
    }

    #if compiler(>=6.2.1)
    /// iOS 26.1 et plus : le mini-lecteur fait partie de la barre. En descendant dans une page, elle se réduit : l'onglet
    /// ouvert à gauche, le mini-lecteur au milieu, la recherche à droite.
    @available(iOS 26.1, *)
    private var barTabs: some View {
        TabView(selection: selection) {
            Tab(value: 0) {
                TabStack(active: tab == 0) { HomeView() }
            } label: {
                tabLabel(tr("Accueil"), Image(uiImage: TabIcons.home))
            }
            Tab(value: 2) {
                TabStack(active: tab == 2) { LibraryView() }
            } label: {
                tabLabel(tr("Bibliothèque"), Image(uiImage: TabIcons.library))
            }
            Tab(value: 1, role: searchRole) {
                TabStack(active: tab == 1, popRequest: searchFocus) { SearchView(focusRequest: searchFocus) }
            } label: {
                tabLabel(tr("Recherche"), Image(systemName: "magnifyingglass"))
            }
        }
        // Réduite en défilant seulement quand le mini-lecteur est là (elle lui fait de la place) : sans titre en cours,
        // la barre restait sinon réduite à l'onglet ouvert, bibliothèque cachée, pour rien.
        .tabBarMinimizeBehavior(player.miniShown ? .onScrollDown : .never)
        .tabViewBottomAccessory(isEnabled: player.miniShown) {
            BarMiniPlayer().environment(player)
        }
    }

    /// Rôle de l'onglet Recherche. Par défaut, sur iOS 27 : simple onglet de recherche, qu'iOS 27 range dans le bloc des
    /// onglets et sort en rond à droite quand la barre se réduit, comme Apple Music. Option « Recherche à part » : Accueil et
    /// Bibliothèque à gauche, la recherche à droite, comme sur iOS 26 ; sur iOS 27, c'est le rôle « mis en avant » qui la
    /// donne. Sur iOS 26, la recherche est toujours à part.
    @available(iOS 26.1, *)
    private var searchRole: TabRole {
        if player.tabBarSearchApartHeld ?? tabBarSearchApart, #available(iOS 27.0, *) { return .prominent }
        return .search
    }
    #endif

    /// Réglages › Téléchargements : la Bibliothèque, puis cette page une fois la feuille des Réglages fermée (`settingsOpen`).
    private func showLibraryPage() {
        guard let section = player.openLibrarySection else { return }
        tab = 2
        UserDefaults.standard.set(2, forKey: "lastTab")
        guard !player.settingsOpen else { return }
        player.openLibrarySection = nil
        player.requestedSection = section
    }

    /// Barre d'iOS (l'ancienne barre de l'app, « Barre d'onglets complète », a été retirée).
    @ViewBuilder
    private var tabs: some View {
        #if compiler(>=6.2.1)
        if #available(iOS 26.1, *) {
            barTabs
        } else {
            classicTabs
        }
        #else
        classicTabs
        #endif
    }

    /// Photo à cadrer, une fois le lecteur et les Réglages fermés.
    private var shownCrop: Binding<CoverCrop?> {
        Binding(get: { player.covered ? nil : crop }, set: { crop = $0 })
    }

    var body: some View {
        ZStack {
            tabs.modifier(UnderPlayer(pages: true))
                .modifier(PlaylistRename())
                // Ici plutôt qu'avec les autres réactions plus bas : ajoutée à cette longue chaîne, elle dépassait ce que le
                // compilateur sait vérifier.
                .onChange(of: player.openLibrarySection) { showLibraryPage() }
                .onChange(of: player.settingsOpen) { showLibraryPage() }
                .modifier(QuickActionRunner(tab: $tab, searchFocus: $searchFocus))
                .modifier(RecognizeSheet())
            // Mini-lecteur posé au-dessus de la barre d'onglets, sous le grand lecteur. Il ignore le clavier :
            // celui-ci le recouvre simplement, sans rien déplacer ni retirer (le baisser en faisant défiler reste fluide).
            if !MiniPlayerMetrics.inTabBar {
                VStack {
                    Spacer()
                    if player.miniShown {
                        MiniPlayer()
                            .padding(.bottom, MiniPlayerMetrics.tabBar)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .ignoresSafeArea(.keyboard)
                .modifier(UnderPlayer(pages: false))
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: !player.miniShown)
            }
        }
        // Grand lecteur : présenté par iOS, il monte du bas de l'écran (voir `PlayerCover`).
        .modifier(PlayerCover())
        // Pochette perso : la photo choisie est lue en mémoire, cadrée à la main, puis enregistrée (rien d'autre ne reste).
        .photosPicker(isPresented: Binding(get: { player.pickingCover }, set: { player.pickingCover = $0 }), selection: $picked, matching: .images)
        .onChange(of: picked) { _, item in
            guard let item, let card = player.coverTarget else { return }
            picked = nil
            player.coverTarget = nil
            Task {
                // Photo introuvable (iCloud sans réseau…) : dit. Avant, il ne se passait rien.
                let data = try? await item.loadTransferable(type: Data.self)
                let image = await Task.detached(priority: .userInitiated) { data.flatMap { CoverCropView.load($0) } }.value
                guard let image else { player.showToast(tr("Image illisible : choisis une autre photo."), seconds: 4); return }
                crop = CoverCrop(card: card, image: image)
            }
        }
        // Photo lente à arriver (iCloud) : cadrée une fois le lecteur ou les Réglages fermés. Avant, sa fenêtre ne s'ouvrait pas.
        .fullScreenCover(item: shownCrop) { c in
            CoverCropView(image: c.image) { data in
                Task { await player.setCustomCover(c.card, data: data) }
            }
        }
        .alert(tr("Renommer"), isPresented: Binding(get: { player.renamingLoved }, set: { player.renamingLoved = $0 })) {
            TextField(tr(Player.defaultLovedTitle), text: $lovedName)
            Button(tr("Annuler"), role: .cancel) {}
            Button("OK") { player.setLovedTitle(lovedName) }
        } message: {
            Text(tr("Seulement sur ce téléphone. Laisse vide pour revenir à « %@ ».", tr(Player.defaultLovedTitle)))
        }
        .onChange(of: player.renamingLoved) { _, open in if open { lovedName = player.lovedTitle } }
        // Page MP3 renommée sur ce téléphone, comme les titres aimés.
        .alert(tr("Renommer"), isPresented: Binding(get: { player.renamingMp3 }, set: { player.renamingMp3 = $0 })) {
            TextField("MP3", text: $mp3Name)
            Button(tr("Annuler"), role: .cancel) {}
            Button("OK") { player.setMp3Title(mp3Name) }
        } message: {
            Text(tr("Seulement sur ce téléphone. Laisse vide pour revenir à « %@ ».", "MP3"))
        }
        .onChange(of: player.renamingMp3) { _, open in if open { mp3Name = player.mp3Title } }
        // Compte Famille : « Qui écoute ? » à la première connexion (fermée sans choisir : le profil ouvert est gardé).
        .sheet(isPresented: Binding(get: { player.choosingProfile && !player.settingsOpen }, set: { player.choosingProfile = $0 }), onDismiss: { player.keepCurrentProfile() }) {
            ProfilePicker().modifier(ClosesForShortcut()).environment(player).presentationDetents([.medium, .large])
        }
        // Grand lecteur présenté par iOS : les crédits demandés depuis lui s'ouvrent sur lui (voir `PlayerCover`). Son ouverture
        // n'est lue que s'il y en a : sinon, toutes ces fenêtres étaient refaites à chaque ouverture et fermeture du lecteur.
        .sheet(item: Binding(get: { player.creditsTrack.flatMap { player.coverShown ? nil : $0 } }, set: { player.creditsTrack = $0 })) { track in
            CreditsView(track: track).environment(player).presentationDetents([.large])
        }
        .sheet(item: Binding(get: { player.playlistTracks }, set: { player.playlistTracks = $0 })) { adding in
            PlaylistChooser(adding: adding).environment(player).presentationDetents([.medium, .large])
        }
        // MP3 importés : choix du fichier, fenêtre nom / artiste / pochette, confirmation avant suppression.
        // Lu une fois le sélecteur fermé : la fenêtre nom / artiste / pochette s'ouvre ensuite sans conflit d'affichage.
        .sheet(isPresented: Binding(get: { player.importingMp3 }, set: { player.importingMp3 = $0 }), onDismiss: {
            guard let url = pickedMp3 else { return }
            pickedMp3 = nil
            // La copie faite pour l'app est gardée par la fenêtre d'import (lue à l'envoi), qui la supprime en se fermant.
            Task { await player.importMp3(from: url) }
        }) {
            // Le sélecteur se ferme tout seul et peut annoncer le fichier choisi APRÈS sa fermeture : la fenêtre d'import ne
            // s'ouvrait alors pas (rien de choisi au moment de la fermeture), et le fichier était pris à l'essai suivant.
            // Choisi avant la fermeture : importé à la fermeture ; après : importé tout de suite.
            Mp3FilePicker { url in
                if player.importingMp3 {
                    pickedMp3 = url
                } else {
                    Task { await player.importMp3(from: url) }
                }
            }
            .ignoresSafeArea()
        }
        .sheet(item: Binding(get: { player.mp3Editor }, set: { player.mp3Editor = $0 })) { edit in
            Mp3EditView(edit: edit).environment(player)
        }
        .modifier(Confirmations())
    }
}

/// Questions avant de supprimer ou de télécharger. À part de `MainTabs` : dans sa longue chaîne, elles dépassaient ce que le
/// compilateur sait vérifier.
private struct Confirmations: ViewModifier {
    @Environment(Player.self) private var player

    private var downloadTitle: String {
        player.downloadAsk?.remove == true ? tr("Supprimer le téléchargement ?") : tr("Télécharger « %@ » ?", player.downloadAsk?.title ?? "")
    }

    func body(content: Content) -> some View {
        content
        // Questions posées par un menu d'une liste : alertes, au centre. Avant, des bulles accrochées à toute la page : leur flèche
        // montrait un titre au hasard au milieu de l'écran.
        .alert(tr("Supprimer la playlist ?"),
               isPresented: Binding(get: { player.deletingPlaylist != nil }, set: { if !$0 { player.deletingPlaylist = nil } }),
               presenting: player.deletingPlaylist) { card in
            Button(tr("Supprimer"), role: .destructive) { Task { await player.deletePlaylist(card) } }
            Button(tr("Annuler"), role: .cancel) {}
        } message: { card in
            Text(tr("« %@ » sera supprimée de ton compte Deezer. Cette action est définitive.", card.title))
        }
        // Télécharger ou supprimer une collection depuis le menu d'une carte (voir `Player.downloadAsk`).
        .alert(downloadTitle,
               isPresented: Binding(get: { player.downloadAsk != nil && !player.covered }, set: { if !$0 { player.downloadAsk = nil } }),
               presenting: player.downloadAsk) { ask in
            Button(ask.remove ? tr("Supprimer") : tr("Télécharger"), role: ask.remove ? .destructive : nil) { ask.run() }
            Button(tr("Annuler"), role: .cancel) {}
        } message: { ask in
            Text(ask.remove
                 ? tr("Les titres de « %@ » seront supprimés de ce téléphone, sauf ceux qui font aussi partie d'une autre playlist ou d'un autre album téléchargé.", ask.title)
                 : ask.estimate)
        }
        // Avant, le téléchargement d'un titre était supprimé dès l'appui dans son menu.
        .alert(tr("Supprimer le téléchargement ?"),
               isPresented: Binding(get: { player.removingDownload != nil }, set: { if !$0 { player.removingDownload = nil } }),
               presenting: player.removingDownload) { track in
            Button(tr("Supprimer"), role: .destructive) { player.removeDownload(track.id) }
            Button(tr("Annuler"), role: .cancel) {}
        } message: { track in
            Text(tr("« %@ » ne sera plus disponible sans réseau.", track.title))
        }
        .alert(tr("Supprimer ce MP3 ?"),
               isPresented: Binding(get: { player.deletingMp3 != nil }, set: { if !$0 { player.deletingMp3 = nil } }),
               presenting: player.deletingMp3) { track in
            Button(tr("Supprimer"), role: .destructive) { Task { await player.deleteMp3(track) } }
            Button(tr("Annuler"), role: .cancel) {}
        } message: { track in
            Text(tr("« %@ » sera supprimé de ton compte Deezer (téléphone, ordinateur, site), et retiré de tes titres aimés et de tes playlists. Cette action est définitive.", track.title))
        }
    }
}

enum MiniPlayerMetrics {
    /// Mini-lecteur placé dans la barre d'onglets par iOS (26.1 et plus), et non posé par-dessus par l'app.
    static var inTabBar: Bool {
        #if compiler(>=6.2.1)
        if #available(iOS 26.1, *) { return true }
        #endif
        return false
    }
    /// Hauteur de la barre d'onglets du système : flottante et plus haute depuis iOS 26.
    static var tabBar: CGFloat {
        if #available(iOS 26.0, *) { return 62 }
        return 49
    }
    /// Place laissée sous le contenu des pages pour que la fin des listes ne passe pas sous le mini-lecteur
    /// (sa hauteur, 62, plus une marge : le dernier titre s'arrête au-dessus de lui).
    static let mini: CGFloat = 84
}

struct TabStack<Content: View>: View {
    @Environment(Player.self) private var player
    @State private var path = NavigationPath()
    let active: Bool
    /// Change : retour à la première page de l'onglet.
    var popRequest = 0
    @ViewBuilder let content: () -> Content
    /// Largeur à l'écran de la première page de la pile, et de la pile elle-même (voir la reconstruction plus bas).
    @State private var rootWidth: CGFloat = 0
    @State private var stackWidth: CGFloat = 0
    /// Change : la pile est reconstruite.
    @State private var rebuilds = 0

    var body: some View {
        NavigationStack(path: $path) {
            content()
                .miniPlayerSpace()
                .background(EdgeOnlyBack())
                .pageBackground()
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).width } action: { rootWidth = $0 }
                .navigationDestination(for: Route.self) { route in
                    Group {
                        // Podcast : sa propre page (épisodes, suivre).
                        if case .detail("podcast", let id, let title) = route { PodcastView(id: id, title: title) } else { DetailView(route: route) }
                    }
                    .miniPlayerSpace().pageBackground()
                }
                .navigationDestination(for: LibrarySection.self) { LibrarySectionView(section: $0).miniPlayerSpace().pageBackground() }
                .navigationDestination(for: GenrePage.self) { GenreView(page: $0).miniPlayerSpace().pageBackground() }
                .navigationDestination(for: DiscographyPage.self) { DiscographyView(page: $0).miniPlayerSpace().pageBackground() }
        }
        .id(rebuilds)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).width } action: { stackWidth = $0 }
        // iOS 27.0.1, barre de l'app, lancement déjà connecté : la pile posait sa première page à une largeur fausse
        // (174 points au lieu de 402) et ne la recalculait jamais. L'accueil restait tout noir, seule la barre d'onglets
        // visible. iOS 27.2 la corrige seul en un instant : la pile n'est reconstruite que si l'écart dure (0,6 s), deux
        // fois au plus. Rien d'autre à faire quand les largeurs sont égales. Relancé aussi après chaque reconstruction :
        // avant, la page retombée sur la même largeur fausse n'avait jamais son second essai.
        .task(id: "\(rootWidth - stackWidth)|\(rebuilds)") {
            guard abs(rootWidth - stackWidth) > 1, rootWidth > 0, stackWidth > 0, path.isEmpty, rebuilds < 2 else { return }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            rebuilds += 1
        }
        .environment(\.openRoute) { path.append($0) }
        .environment(\.openGenre) { path.append($0) }
        // Page demandée depuis le lecteur plein écran ou un raccourci de l'icône : ouverte dans l'onglet affiché. Déjà devant :
        // rien à ouvrir. Avant, la même page s'ajoutait par-dessus, et il fallait deux retours pour revenir.
        .onChange(of: player.requestedRoute) { _, route in
            guard active, let route else { return }
            if !isOnTop(route) { path.append(route) }
            player.requestedRoute = nil
        }
        // L'onglet et la page changent ensemble : lue aussi quand l'onglet arrive devant. `initial` : Bibliothèque jamais
        // affichée, créée par cette demande.
        .onChange(of: player.requestedSection, initial: true) { openRequestedSection() }
        .onChange(of: active) { openRequestedSection() }
        // Autre profil : les pages ouvertes étaient celles du profil d'avant.
        .onChange(of: player.profileEpoch) { path = NavigationPath() }
        .onChange(of: popRequest) { path = NavigationPath() }
    }

    /// La Bibliothèque puis la page demandée, même si elle était déjà ouverte dans l'onglet (Réglages ouverts depuis un autre
    /// onglet). Avant, ajoutée par-dessus : la même page deux fois, et deux retours pour revenir.
    private func openRequestedSection() {
        guard active, let section = player.requestedSection else { return }
        path = NavigationPath()
        path.append(section)
        player.requestedSection = nil
    }

    /// `NavigationPath` ne montre pas son contenu : sa dernière page remplacée par `route`, il est resté le même.
    private func isOnTop(_ route: Route) -> Bool {
        guard !path.isEmpty else { return false }
        var same = path
        same.removeLast()
        same.append(route)
        return same == path
    }
}

/// Espace vide sous une page, à la hauteur du mini-lecteur (posé par-dessus dans MainTabs) : la fin des listes
/// reste accessible. Posé sur chaque page : depuis iOS 26, une page ouverte dans la pile (album, playlist)
/// n'hérite plus de celui posé sur la pile elle-même, et son dernier titre restait caché.
private struct MiniPlayerSpace: ViewModifier {
    @Environment(Player.self) private var player

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            // Mini-lecteur dans la barre d'iOS (26.1 et plus) : c'est elle qui laisse la place. Avant : posé par l'app.
            if !MiniPlayerMetrics.inTabBar, player.miniShown {
                Color.clear.frame(height: MiniPlayerMetrics.mini)
            }
        }
    }
}

extension View {
    func miniPlayerSpace() -> some View { modifier(MiniPlayerSpace()) }
}

/// Grand lecteur présenté par iOS : il monte du bas de l'écran et y redescend, verticalement, avec les coins de l'écran ;
/// tiré vers le bas, il suit le doigt (voir `PullState`). Les mouvements sont faits par iOS, hors de l'app : rien ne
/// saccade, même lentement. Avant, l'app le déplaçait elle-même, image par image.
private struct PlayerCover: ViewModifier {
    @Environment(Player.self) private var player
    /// Phase de l'app, redonnée au lecteur : iOS ne la transmet pas à ce qu'il présente (même solution que pour les lignes
    /// des listes, voir `RowEnvironment`). Avant, la pochette et le fond du lecteur ne voyaient pas le retour dans l'app :
    /// vidés de la mémoire en arrière-plan, ils restaient gris et noir.
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(get: { player.showFullPlayer }, set: { player.showFullPlayer = $0 })) {
            PlayerScreen().environment(player).environment(\.scenePhase, phase)
        }
    }
}

/// Le grand lecteur et ce qui s'affiche sur lui.
struct PlayerScreen: View {
    @Environment(Player.self) private var player

    var body: some View {
        PlayerSheet()
            // Posés sur le lecteur aussi : posés seulement sur l'app, ils restaient cachés dessous.
            .toastOverlay()
            .sheet(item: Binding(get: { player.creditsTrack }, set: { player.creditsTrack = $0 })) { track in
                CreditsView(track: track).environment(player).presentationDetents([.large])
            }
            .alert("Deezer Lite", isPresented: Binding(get: { player.message != nil }, set: { if !$0 { player.message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(player.message ?? "")
            }
    }
}

/// Pages et mini-lecteur sous le grand lecteur. Lu ici, pas dans `MainTabs` : avant, ouvrir ou fermer le lecteur
/// refaisait tout `MainTabs` (onglets compris), environ 15 ms au moment de l'appui (diagnostic du 5 décembre).
private struct UnderPlayer: ViewModifier {
    @Environment(Player.self) private var player
    /// Les pages (sinon le mini-lecteur flottant).
    let pages: Bool

    func body(content: Content) -> some View {
        let open = player.showFullPlayer
        // Grand lecteur ouvert par-dessus : VoiceOver ne lit plus les pages ni le mini-lecteur cachés dessous.
        if pages {
            content.accessibilityHidden(open)
                // Ni appui ni effet de verre sur les pages tant que le grand lecteur est ouvert (ou en train de se
                // fermer) : le verre « interactif » des cartes réagissait au doigt à travers le lecteur (iOS le fait
                // réagir même sous ce qui est posé dessus), et l'effet d'appui apparaissait sur la page quand il descendait.
                .allowsHitTesting(!open)
                .modifier(GlassCalm(open: open))
        } else {
            content.accessibilityHidden(open)
        }
    }
}

/// Verre des pages « au repos » (sans réaction au doigt) pendant que le grand lecteur est ouvert, mais seulement une fois
/// son animation d'ouverture finie. Avant, le verre de toutes les pages était reconfiguré dès la première image de
/// l'animation (à-coup à l'ouverture). Les appuis sur les pages sont déjà bloqués dès l'ouverture (`allowsHitTesting`).
private struct GlassCalm: ViewModifier {
    let open: Bool
    @State private var calm = false

    func body(content: Content) -> some View {
        content
            .environment(\.glassReactsToTouch, !calm)
            .task(id: open) {
                // Après la fin du ressort d'ouverture (~0,6 s) : à 450 ms, le lecteur bougeait encore et cette mise à jour de
                // toutes les pages freinait ses dernières images. Fermeture : après sa descente (~0,4 s) ; la mise à jour de
                // la fermeture coûtait environ 100 ms (vidéo du 4 décembre), elle aurait figé la descente. Les appuis, eux,
                // reviennent tout de suite.
                try? await Task.sleep(for: .milliseconds(open ? 700 : 500))
                // Lecteur tiré vers le bas : une fois immobile à sa place (voir `PullState.waitStill`).
                if open { await PullState.waitStill() }
                if !Task.isCancelled { calm = open }
            }
    }
}
