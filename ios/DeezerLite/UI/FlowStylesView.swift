import SwiftUI

/// « Je n'aime pas » du grand lecteur, en Flow : passe au titre suivant, et Deezer ne recommande plus celui-ci. Revenu sur le
/// titre, un second appui l'annule.
struct DislikeButton: View {
    @Environment(Player.self) private var player

    var body: some View {
        let track = player.current
        let on = track.map { player.disliked.contains($0.id) } ?? false
        Button { if let track { player.toggleDislike(track) } } label: {
            Image(systemName: on ? "hand.thumbsdown.fill" : "hand.thumbsdown").font(.system(size: 17, weight: .semibold))
                .foregroundStyle(on ? Theme.accent : Color.white.opacity(0.5))
                .frame(width: 44, height: 44)
        }
        .disabled((track?.id ?? 0) <= 0) // Flow en chargement, MP3 importé
        .accessibilityLabel(tr("Je n'aime pas"))
        .sensoryFeedback(.impact(weight: .light), trigger: player.disliked)
    }
}

/// Ouvre « Personnaliser Flow » depuis le grand lecteur.
struct FlowStylesButton: View {
    @Environment(Player.self) private var player
    /// Redonnée à la fenêtre : iOS ne la transmet pas à ce qu'il présente, et les photos en dépendent (voir `PlayerCover`).
    @Environment(\.scenePhase) private var phase
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            // Pas les curseurs : c'est déjà le bouton des réglages du son, juste en dessous.
            Image(systemName: "wand.and.stars").font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.5))
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(tr("Personnaliser Flow"))
        .sheet(isPresented: $open) { FlowStylesSheet().modifier(ClosesForShortcut()).environment(player).environment(\.scenePhase, phase).presentationDetents([.large]) }
    }
}

/// « Personnaliser Flow », comme dans l'app Deezer : styles inclus (à activer ou couper) et styles proposés. Rien n'est
/// enregistré avant la coche ; les choix sont sur le compte, donc valables aussi dans l'app officielle.
private struct FlowStylesSheet: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var included: [FlowStyle] = []
    @State private var others: [FlowStyle] = []
    @State private var more = false
    /// Styles inclus à l'ouverture, activés ou non : dit ce qui a changé.
    @State private var start: [String: Bool] = [:]
    @State private var loaded = false
    @State private var failure: String?
    /// Enregistrement, remise à zéro ou « Tout voir » en cours.
    @State private var busy = false
    @State private var resetting = false

    var body: some View {
        NavigationStack {
            ScrollView {
                if loaded {
                    content
                } else if let failure {
                    VStack(spacing: 12) {
                        Text(failure).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button(tr("Réessayer")) { Task { await load() } }.fontWeight(.semibold)
                    }
                    .padding(40)
                } else {
                    ProgressView().padding(.top, 60).frame(maxWidth: .infinity)
                }
            }
            .sheetBackground(Theme.accent, strength: 0.3)
            .navigationTitle(tr("Personnaliser Flow"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel(tr("Fermer"))
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { save() } label: { Image(systemName: "checkmark") }
                        .accessibilityLabel(tr("Enregistrer"))
                        // Au moins un style activé : sans aucun, Flow n'aurait plus rien à jouer.
                        .disabled(busy || !included.contains { changed($0) } || !included.contains { $0.enabled })
                }
            }
            .alert(tr("Revenir aux styles choisis par Deezer ?"), isPresented: $resetting) {
                Button(tr("Réinitialiser"), role: .destructive) { reset() }
                Button(tr("Annuler"), role: .cancel) {}
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .sensoryFeedback(.selection, trigger: included.map(\.enabled))
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            if included.isEmpty, others.isEmpty {
                Text(tr("Deezer n'a pas encore de styles à proposer. Écoute un peu Flow, puis reviens."))
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(24)
            }
            if !included.isEmpty {
                let playing = player.currentFlowStyles
                header(tr("Inclus"), button: tr("Réinitialiser")) { resetting = true }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
                    ForEach($included, id: \.id) { $style in card($style, playing: playing.contains($style.wrappedValue.id)) }
                }
            }
            if !others.isEmpty {
                header(tr("Tu pourrais aimer"), button: more ? tr("Tout voir") : nil) { showAll() }
                    .padding(.top, 14)
                LazyVStack(spacing: 10) {
                    ForEach(others, id: \.id) { row($0) }
                }
            }
            if let failure { Text(failure).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(16)
        .disabled(busy)
    }

    private func header(_ title: String, button: String?, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.title3.weight(.bold))
            Spacer()
            if let button { Button(button, action: action).font(.subheadline.weight(.semibold)).buttonStyle(.pressable) }
        }
    }

    private func card(_ style: Binding<FlowStyle>, playing: Bool) -> some View {
        let s = style.wrappedValue
        return VStack(spacing: 8) {
            HStack(spacing: -14) { photos(s, side: 46) }
            // Style du titre en cours : son nom en couleur, avec une onde.
            HStack(spacing: 5) {
                if playing { Image(systemName: "waveform").font(.caption.weight(.bold)) }
                Text(s.title).font(.subheadline.weight(.bold)).lineLimit(1)
            }
            .foregroundStyle(playing ? Theme.accent : Color.primary)
            Text(s.artists.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).lineLimit(2, reservesSpace: true)
            Toggle(s.title, isOn: style.enabled).labelsHidden()
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func row(_ s: FlowStyle) -> some View {
        Button { add(s) } label: {
            HStack(spacing: 12) {
                HStack(spacing: -16) { photos(s, side: 36) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.title).font(.body.weight(.semibold)).lineLimit(1)
                    Text(s.artists.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "plus.circle").font(.title2).foregroundStyle(Theme.accent)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    private func photos(_ s: FlowStyle, side: CGFloat) -> some View {
        ForEach(s.pictures.prefix(3), id: \.self) { CoverView(url: $0, side: side, round: true) }
    }

    private func changed(_ s: FlowStyle) -> Bool { (start[s.id] ?? false) != s.enabled }

    private func add(_ s: FlowStyle) {
        var s = s
        s.enabled = true
        withAnimation(.snappy) {
            others.removeAll { $0.id == s.id }
            included.append(s)
        }
    }

    private func load() async {
        failure = nil
        do {
            let found = try await player.flowStyles(all: false)
            included = found.included
            others = found.others
            more = found.more
            start = Dictionary(found.included.map { ($0.id, $0.enabled) }, uniquingKeysWith: { a, _ in a })
            loaded = true
        } catch {
            // Fenêtre fermée pendant la demande : rien à dire.
            if !Task.isCancelled { failure = player.describe(error) }
        }
    }

    private func showAll() {
        run {
            let all = try await player.flowStyles(all: true).others
            // Styles ajoutés depuis l'ouverture, pas encore enregistrés : déjà dans « Inclus ».
            others = all.filter { s in !included.contains { $0.id == s.id } }
            more = false
        }
    }

    private func save() {
        // Tous les styles inclus sont renvoyés, pas seulement ceux changés ; ajoutés puis coupés : rien à enregistrer.
        let list = included.filter { start[$0.id] != nil || $0.enabled }.map { s in
            var s = s
            s.edited = s.edited || changed(s)
            return s
        }
        run {
            try await player.setFlowStyles(list)
            dismiss()
        }
    }

    private func reset() {
        run {
            try await player.setFlowStyles(nil)
            await load()
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        failure = nil
        Task {
            do { try await work() } catch { failure = player.describe(error) }
            busy = false
        }
    }
}
