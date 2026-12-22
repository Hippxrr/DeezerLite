import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Choix d'un MP3 (ou de l'export Deezer, voir `HistoryExport`) en mode copie : le fichier est copié pour l'app au lieu
/// d'être ouvert sur place. Ouvert sur place (`fileImporter`), « Ouvrir » ne répondait pas dans une app installée hors
/// App Store (LiveContainer…).
struct Mp3FilePicker: UIViewControllerRepresentable {
    var types: [UTType] = [.mp3]
    let onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}

/// Import d'un MP3 (fichier choisi) ou modification d'un MP3 déjà envoyé sur le compte.
struct Mp3Edit: Identifiable {
    let id = UUID()
    /// MP3 déjà envoyé (modification) ; `nil` : nouvel import.
    let track: Track?
    /// Copie du fichier à envoyer, faite pour l'app (import seulement) : lue seulement à l'envoi, supprimée quand la
    /// fenêtre se ferme. Avant, tout le MP3 restait en mémoire plusieurs fois (gros mix : app fermée par iOS).
    let file: URL?
    let fileName: String
    let title: String
    let artist: String
    let album: String
    /// Pochette rangée dans le fichier (import) : montrée, et gardée par le cœur à l'envoi si aucune autre n'est choisie.
    var picture: UIImage?
}

/// Fenêtre nom (obligatoire), artiste et pochette d'un MP3. À l'import, nom, artiste et pochette sont écrits dans le
/// fichier avant l'envoi : Deezer les reprend, ils apparaissent partout. Un MP3 déjà envoyé : Deezer ne permet pas de
/// changer sa pochette, elle est gardée sur ce téléphone.
struct Mp3EditView: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    let edit: Mp3Edit
    @State private var title: String
    @State private var artist: String
    @State private var album: String
    /// Pochette choisie et cadrée (JPEG carré).
    @State private var cover: Data?
    @State private var preview: UIImage?
    @State private var photo: PhotosPickerItem?
    @State private var crop: CropRequest?
    @State private var sending = false
    /// « Pochette d'origine » choisie : la pochette mise sur ce téléphone est retirée à l'enregistrement.
    @State private var resetCover = false
    /// Import : partie gardée (secondes), coupée entre deux trames à l'envoi ; écoute pour placer le début et la fin.
    @State private var length: Double = 0
    @State private var from: Double = 0
    @State private var to: Double = 0
    @State private var listener: AVAudioPlayer?
    @State private var listening: Task<Void, Never>?
    /// Forme d'onde (une valeur de 0 à 1 par barre) et position de l'écoute en cours.
    @State private var peaks: [Float] = []
    /// Poignée de la découpe tenue (`true` : début, `false` : fin) : la fenêtre ne défile pas et ne se ferme pas en même
    /// temps, et le temps en grand est le sien.
    @State private var trimming: Bool?
    @State private var playhead: ListenRun?
    /// Trait de lecture tenu : moment sous le doigt (voir `TrimBar`).
    @State private var scrubbing: Double?

    private struct CropRequest: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    init(edit: Mp3Edit) {
        self.edit = edit
        _title = State(initialValue: edit.title)
        _artist = State(initialValue: edit.artist)
        _album = State(initialValue: edit.album)
        _preview = State(initialValue: edit.picture)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(tr("Nom")) {
                    TextField(tr("Nom du titre"), text: $title)
                }
                Section(tr("Artiste")) {
                    TextField(tr("Artiste"), text: $artist)
                }
                Section(tr("Album")) {
                    TextField(tr("Facultatif"), text: $album)
                }
                Section {
                    HStack(spacing: 14) {
                        Group {
                            if let preview {
                                Image(uiImage: preview).resizable().scaledToFill()
                            } else {
                                CoverView(url: resetCover ? edit.track?.coverUrl : edit.track.flatMap { player.cover($0) }, side: 64, radius: 10)
                            }
                        }
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        PhotosPicker(selection: $photo, matching: .images) {
                            Text(edit.track == nil ? tr("Choisir la pochette…") : tr("Pochette sur ce téléphone…"))
                        }
                    }
                    if let track = edit.track, cover != nil || (!resetCover && player.mp3Cover(track) != nil) {
                        Button(tr("Pochette d'origine")) {
                            cover = nil
                            preview = nil
                            resetCover = true
                        }
                    }
                } header: {
                    Text(tr("Pochette"))
                } footer: {
                    if edit.track != nil {
                        Text(tr("Pochette visible seulement sur ce téléphone : Deezer ne permet pas de changer celle d'un MP3 déjà envoyé (l'app Deezer, le site et l'ordinateur gardent l'ancienne). Pour la changer partout, réimporte le MP3 avec la nouvelle pochette."))
                    }
                }
                if edit.file != nil, length >= 2 {
                    Section {
                        // Où on en est, en grand : la position de l'écoute, la poignée tenue, sinon la durée gardée. Avant,
                        // seulement le début et la fin en petit sous la piste : on ne savait pas où en était l'écoute.
                        VStack(spacing: 2) {
                            Text(readoutCaption).font(.caption).foregroundStyle(.secondary)
                            readout.font(.system(.title, design: .rounded, weight: .semibold).monospacedDigit())
                        }
                        .frame(maxWidth: .infinity)
                        // Façon iPhone (découpe des vidéos de Photos) : forme d'onde, partie gardée encadrée et teintée entre
                        // deux poignées, trait de lecture pendant l'écoute ; repères de temps dessous.
                        VStack(spacing: 4) {
                            TrimBar(peaks: peaks, length: length, from: $from, to: $to, playhead: playhead, grabbed: $trimming,
                                    scrub: $scrubbing,
                                    onRelease: { start in listen(at: start ? from : max(from, to - 3)) },
                                    onTap: { t in if t >= from && t < to { listen(at: t) } })
                                // Trait tenu : l'écoute s'arrête le temps de le placer, elle reprend de là au lâcher.
                                .onChange(of: scrubbing != nil) { _, on in if on { stopListening() } }
                                .frame(height: 64)
                                .padding(.vertical, 12)
                            TrimScale(length: length).frame(height: 14)
                        }
                        .padding(.horizontal, 6)
                        // Réglage fin, au dixième de seconde (avant, seulement au doigt : sur un long fichier, une barre de la
                        // piste fait plusieurs secondes).
                        Stepper(value: $from, in: 0...max(0, to - 1), step: 0.1) {
                            LabeledContent(tr("Début"), value: Self.time(from))
                        }
                        Stepper(value: $to, in: min(length, from + 1)...length, step: 0.1) {
                            LabeledContent(tr("Fin"), value: Self.time(to))
                        }
                        Button {
                            if listening == nil { listen(at: from) } else { stopListening() }
                        } label: {
                            Label(listening == nil ? tr("Écouter") : tr("Pause"), systemImage: listening == nil ? "play.fill" : "pause.fill")
                        }
                    } header: {
                        Text(tr("Couper"))
                    } footer: {
                        Text(tr("Lâche une poignée pour écouter à cet endroit. Touche la piste ou glisse dessus pour placer le trait de lecture."))
                    }
                    // Au moins 1 s gardée.
                    .onChange(of: from) { _, v in if v > to - 1 { from = max(0, to - 1) } }
                    .onChange(of: to) { _, v in if v < from + 1 { to = min(length, from + 1) } }
                }
            }
            .navigationTitle(edit.track == nil ? tr("Importer un MP3") : tr("Modifier le MP3"))
            .task { await prepareCut() }
            // La copie du fichier est supprimée à la fermeture de la fenêtre (voir `Player.mp3Editor`), pas ici : cachée un
            // instant (choix d'une photo, cadrage de la pochette), la fenêtre disparaît aussi, et le fichier supprimé faisait
            // échouer l'envoi (« Fichier illisible »), alors qu'un nouvel essai marchait.
            .onDisappear { stopListening() }
            // Pendant l'envoi : pas de fermeture par glissement (le fichier serait supprimé).
            .interactiveDismissDisabled(sending || trimming != nil)
            .scrollDisabled(trimming != nil)
            .sensoryFeedback(.selection, trigger: trimming)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Pendant l'envoi : fermer supprimerait le fichier en cours de lecture (MP3 importé quand même, ou illisible).
                ToolbarItem(placement: .cancellationAction) { Button(tr("Annuler")) { dismiss() }.disabled(sending) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(edit.track == nil ? tr("Importer") : tr("Enregistrer")) {
                        sending = true
                        Task {
                            stopListening()
                            // Échec (réseau…) : la fenêtre reste ouverte avec le fichier, la découpe et ce qui a été saisi.
                            if await player.saveMp3(edit, title: title, artist: artist, album: album, cover: cover,
                                                    resetCover: resetCover, cut: cutRange) {
                                dismiss()
                            } else {
                                sending = false
                            }
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
                }
            }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self) else { return }
                let image = await Task.detached(priority: .userInitiated) { CoverCropView.load(data) }.value
                guard let image else { player.showToast(tr("Image illisible : choisis une autre photo."), seconds: 4); return }
                crop = CropRequest(image: image)
            }
        }
        .fullScreenCover(item: $crop) { c in
            CoverCropView(image: c.image) { data in
                cover = data
                preview = UIImage(data: data)
                resetCover = false
            }
        }
        // Messages (envoi en cours, erreur) par-dessus la fenêtre : avant, affichés dessous, on ne les voyait qu'en la fermant.
        .toastOverlay()
    }
}

/// Image de la page MP3 (Bibliothèque) : une note de musique sur un dégradé.
struct Mp3Art: View {
    var side: CGFloat
    var radius: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(LinearGradient(colors: [Color(red: 0.23, green: 0.62, blue: 1), Theme.accent], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: side, height: side)
            .overlay {
                Image(systemName: "music.note").font(.system(size: side * 0.4, weight: .semibold)).foregroundStyle(.white)
            }
    }
}

extension Mp3EditView {
    /// Partie gardée en ms (`end` 0 : jusqu'à la fin), `nil` : le fichier entier.
    fileprivate var cutRange: (start: UInt64, end: UInt64)? {
        guard edit.file != nil, length >= 2, from > 0.05 || to < length - 0.05 else { return nil }
        return (UInt64(from * 1000), to < length - 0.05 ? UInt64(to * 1000) : 0)
    }

    /// Temps en grand au-dessus de la piste. Pendant l'écoute, compté par iOS lui-même (rien n'est refait à chaque seconde).
    @ViewBuilder
    private var readout: some View {
        if let scrubbing {
            Text(Self.time(scrubbing))
        } else if trimming == nil, let run = playhead {
            let zero = run.start.addingTimeInterval(-run.from)
            Text(timerInterval: zero...zero.addingTimeInterval(run.to), countsDown: false)
        } else {
            Text(Self.time(trimming == true ? from : trimming == false ? to : to - from))
        }
    }

    private var readoutCaption: String {
        guard scrubbing == nil else { return tr("Position") }
        return switch trimming {
        case true?: tr("Début")
        case false?: tr("Fin")
        case nil: playhead == nil ? tr("Durée gardée") : tr("En écoute")
        }
    }

    static func time(_ seconds: Double) -> String {
        let s = max(seconds, 0)
        return String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
    }

    /// Durée et forme d'onde du fichier choisi (import seulement).
    fileprivate func prepareCut() async {
        // Relancé au retour du cadrage de la pochette : refait seulement si la forme d'onde n'était pas finie.
        guard let file = edit.file, peaks.isEmpty else { return }
        if listener == nil {
            // Hors du fil principal : AVAudioPlayer lit le fichier à sa création. Avant, un gros mix figeait un instant
            // l'ouverture de la fenêtre d'import.
            let opened = await Task.detached(priority: .userInitiated) { try? AVAudioPlayer(contentsOf: file) }.value
            guard let audio = opened, !Task.isCancelled else { return }
            listener = audio
            length = audio.duration
            to = audio.duration
        }
        // Débit variable sans en-tête de durée : celle d'AVAudioPlayer n'est qu'une estimation, la coupe tombait à côté.
        // Celle du son décodé est exacte (la même que pour la coupe).
        let (bars, seconds) = await waveform(of: file, bars: TrimBar.bars)
        guard !Task.isCancelled else { return }
        peaks = bars
        if seconds >= 2, abs(seconds - length) > 0.05 {
            let atEnd = to >= length - 0.05
            length = seconds
            to = atEnd ? seconds : min(to, seconds)
            from = min(from, max(0, to - 1))
        }
    }

    /// Écoute de `at` jusqu'à la fin choisie ; la musique en cours s'arrête.
    fileprivate func listen(at: Double) {
        guard let listener else { return }
        if player.status.playing { player.pause() }
        listening?.cancel()
        listener.currentTime = max(0, at)
        listener.play()
        // Trait de lecture : un seul déplacement animé jusqu'à la fin (voir `PlayLine`). Avant, sa position remise 10 fois
        // par seconde : il avançait par à-coups, et toute la fenêtre était refaite à chaque fois.
        playhead = ListenRun(from: max(0, at), to: max(to, at))
        listening = Task { @MainActor in
            // Arrêt à la fin choisie (suivie même si sa poignée bouge pendant l'écoute).
            while !Task.isCancelled, listener.isPlaying, listener.currentTime < to {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else { return }
            listener.pause()
            listening = nil
            playhead = nil
        }
    }

    fileprivate func stopListening() {
        listening?.cancel()
        listening = nil
        playhead = nil
        listener?.pause()
    }
}

/// Forme d'onde d'un MP3 (le plus fort échantillon de chaque barre, de 0,12 à 1 ; racine : les passages calmes restent
/// visibles) et sa durée exacte en secondes. Lu par morceaux, hors du fil principal ; arrêté si la fenêtre se ferme.
/// Vide (et 0) si le fichier est illisible.
private func waveform(of url: URL, bars: Int) async -> ([Float], Double) {
    guard let file = try? AVAudioFile(forReading: url),
          file.length > 0,
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else { return ([], 0) }
    let total = file.length
    let seconds = Double(total) / file.processingFormat.sampleRate
    var out = [Float](repeating: 0, count: bars)
    var position: AVAudioFramePosition = 0
    while position < total, !Task.isCancelled, (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 {
        let n = Int(buffer.frameLength)
        if let samples = buffer.floatChannelData?[0] {
            for i in stride(from: 0, to: n, by: 8) {
                let bar = min(bars - 1, Int((position + AVAudioFramePosition(i)) * AVAudioFramePosition(bars) / total))
                out[bar] = max(out[bar], abs(samples[i]))
            }
        }
        position += AVAudioFramePosition(n)
    }
    guard let top = out.max(), top > 0 else { return ([], seconds) }
    return (out.map { max(0.12, ($0 / top).squareRoot()) }, seconds)
}

/// Écoute en cours dans la découpe (secondes) : de son début jusqu'à la fin choisie.
struct ListenRun {
    let id = UUID()
    let start = Date()
    let from: Double
    let to: Double
}

/// Repères de temps sous la piste (0:00, 0:30, 1:00…), six au plus : on voit où tombe chaque passage du fichier.
private struct TrimScale: View {
    let length: Double

    var body: some View {
        GeometryReader { geo in
            let step = [5.0, 10, 15, 30, 60, 120, 300, 600].first { length / $0 <= 6 } ?? 900
            ForEach(Array(stride(from: 0, to: length, by: step)), id: \.self) { t in
                Text(String(format: "%d:%02d", Int(t) / 60, Int(t) % 60))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    // Centré sur son moment, sans sortir de la piste (0:00 au bord gauche).
                    .position(x: min(max(CGFloat(t / length) * geo.size.width, 14), geo.size.width - 14), y: geo.size.height / 2)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Trait de lecture : posé au début de l'écoute, puis glissé jusqu'à la fin à vitesse constante, en un seul déplacement
/// animé par SwiftUI (rien n'est refait pendant l'écoute).
private struct PlayLine: View {
    let from: CGFloat
    let to: CGFloat
    let duration: Double
    let h: CGFloat
    @State private var arrived = false

    var body: some View {
        Capsule().fill(.primary)
            .frame(width: 3, height: h + 16)
            .shadow(color: .black.opacity(0.6), radius: 2)
            .position(x: arrived ? to : from, y: h / 2)
            .allowsHitTesting(false)
            .onAppear { withAnimation(.linear(duration: duration)) { arrived = true } }
    }
}

/// Découpe façon iPhone : barres de la forme d'onde, partie gardée encadrée et teintée entre deux poignées (début et fin,
/// au moins 1 s d'écart), trait à la position de l'écoute. Un appui dans le cadre écoute à partir de là ; glissé sur la
/// piste, le trait suit le doigt et l'écoute reprend de là au lâcher.
struct TrimBar: View {
    static let bars = 60
    let peaks: [Float]
    let length: Double
    @Binding var from: Double
    @Binding var to: Double
    let playhead: ListenRun?
    /// Poignée tenue : `true` celle du début, `false` celle de la fin.
    @Binding var grabbed: Bool?
    /// Trait de lecture tenu : moment sous le doigt, toujours dans la partie gardée.
    @Binding var scrub: Double?
    /// Poignée lâchée (`true` : celle du début).
    let onRelease: (Bool) -> Void
    let onTap: (Double) -> Void
    /// Valeur de la poignée au début du glissement : elle suit le déplacement du doigt, sans sauter sous lui au toucher.
    @State private var dragStart: Double?
    /// Doigt posé sur une poignée : revient à `false` même si iOS interrompt le geste (sans `onEnded`).
    @GestureState private var holdingStart = false
    @GestureState private var holdingEnd = false
    @GestureState private var holdingLine = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let x = { (t: Double) in CGFloat(t / max(length, 0.001)) * w }
            let time = { (px: CGFloat) in Double(min(max(px / max(w, 1), 0), 1)) * length }
            // Dans la partie gardée, avant la fin : l'écoute a toujours un bout à jouer.
            let kept = { (px: CGFloat) in min(max(time(px), from), max(from, to - 0.1)) }
            ZStack(alignment: .topLeading) {
                // Partie gardée teintée : on la voit d'un coup d'œil.
                Rectangle().fill(Theme.accent.opacity(0.18))
                    .frame(width: max(x(to) - x(from), 0), height: h + 8)
                    .position(x: (x(from) + x(to)) / 2, y: h / 2)
                HStack(spacing: 2) {
                    ForEach(0..<Self.bars, id: \.self) { i in
                        let v = peaks.isEmpty ? 0.12 : CGFloat(peaks[min(i, peaks.count - 1)])
                        let mid = (Double(i) + 0.5) / Double(Self.bars) * length
                        Capsule()
                            .fill(.primary.opacity(mid < from || mid > to ? 0.3 : 0.9)) // noir en mode clair (blanc : invisible sur la carte)
                            .frame(maxWidth: 4)
                            .frame(height: max(4, v * h))
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(width: w, height: h)
                // Cadre : un trait en haut et un en bas, entre les deux poignées.
                ForEach([-4.0, h + 4], id: \.self) { y in
                    Rectangle().fill(Theme.accent)
                        .frame(width: max(x(to) - x(from), 0), height: 3)
                        .position(x: (x(from) + x(to)) / 2, y: y)
                }
                if let scrub {
                    PlayLine(from: x(scrub), to: x(scrub), duration: 0, h: h) // sous le doigt, sans animation
                } else if let playhead {
                    PlayLine(from: x(playhead.from), to: x(playhead.to), duration: playhead.to - playhead.from, h: h)
                        .id(playhead.id) // nouvelle écoute : repart du début
                }
                // Trait de lecture déplaçable : glissé sur la piste, il suit le doigt. Par-dessus la forme d'onde (sinon ses
                // barres prendraient le doigt), sous les poignées (qui restent attrapables). Un simple appui reste celui de la
                // piste, plus bas.
                Color.clear
                    .frame(width: w, height: h + 16)
                    .contentShape(Rectangle())
                    .position(x: w / 2, y: h / 2)
                    // Prioritaire, comme les poignées : le défilement de la fenêtre ne prend pas le geste.
                    .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("trim"))
                        .updating($holdingLine) { _, state, _ in state = true }
                        .onChanged { v in scrub = kept(v.location.x) }
                        .onEnded { v in
                            scrub = nil
                            onTap(kept(v.location.x))
                        })
                handle(start: true, h: h)
                    .position(x: x(from), y: h / 2)
                    // Prioritaire : le défilement de la fenêtre ne prend pas le geste.
                    .highPriorityGesture(DragGesture(minimumDistance: 0)
                        .updating($holdingStart) { _, state, _ in state = true }
                        .onChanged { v in
                            let start = begin(from)
                            from = min(max(0, start + Double(v.translation.width / max(w, 1)) * length), to - 1)
                        }
                        .onEnded { _ in onRelease(true) })
                handle(start: false, h: h)
                    .position(x: x(to), y: h / 2)
                    .highPriorityGesture(DragGesture(minimumDistance: 0)
                        .updating($holdingEnd) { _, state, _ in state = true }
                        .onChanged { v in
                            let start = begin(to)
                            to = max(min(length, start + Double(v.translation.width / max(w, 1)) * length), from + 1)
                        }
                        .onEnded { _ in onRelease(false) })
            }
            .coordinateSpace(.named("trim"))
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .named("trim")) { p in onTap(time(p.x)) }
            .onChange(of: holdingStart) { _, on in grab(on ? true : nil) }
            .onChange(of: holdingEnd) { _, on in grab(on ? false : nil) }
            // Geste interrompu par iOS (sans `onEnded`) : le trait n'y reste pas accroché.
            .onChange(of: holdingLine) { _, on in if !on { scrub = nil } }
        }
    }

    private func grab(_ handle: Bool?) {
        grabbed = handle
        if handle == nil { dragStart = nil }
    }

    /// Début d'un glissement : retient la valeur de départ (une seule fois par geste).
    private func begin(_ value: Double) -> Double {
        if let dragStart { return dragStart }
        dragStart = value
        return value
    }

    private func handle(start: Bool, h: CGFloat) -> some View {
        // Couleur du thème avec un chevron, comme les poignées de Photos ; grossie tant qu'elle est tenue.
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Theme.accent)
            .frame(width: 18, height: h + 12)
            .overlay {
                Image(systemName: start ? "chevron.compact.left" : "chevron.compact.right")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.onAccent)
            }
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            .scaleEffect(grabbed == start ? 1.12 : 1)
            .animation(.snappy(duration: 0.15), value: grabbed)
            // Zone d'appui élargie vers l'extérieur seulement (début vers la gauche, fin vers la droite) : poignées
            // l'une sur l'autre (long fichier, 1 s d'écart), chacune reste attrapable de son côté.
            .contentShape(Path(CGRect(x: start ? -24 : 0, y: -10, width: 42, height: h + 32)))
            .accessibilityElement()
            .accessibilityLabel(start ? tr("Début") : tr("Fin"))
            .accessibilityValue(Mp3EditView.time(start ? from : to))
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 0.5 : -0.5
                if start { from = min(max(0, from + step), to - 1) } else { to = max(min(length, to + step), from + 1) }
            }
    }
}
