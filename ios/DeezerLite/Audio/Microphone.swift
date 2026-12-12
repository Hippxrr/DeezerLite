import AVFoundation

/// Micro, allumé seulement le temps de reconnaître une musique (voir `RecognizeView`). Moteur à part de celui de la lecture, mais
/// manipulé sur la même file : la session audio ne change jamais pendant que l'autre démarre.
enum Microphone {
    enum Failure: Error { case denied, unavailable }

    /// Écoute en cours et son numéro (fil principal).
    private static var current: AsyncStream<Data>.Continuation?
    private static var turn = 0
    /// Les deux suivants ne sont touchés que sur `AudioOutput.queue`. `allowed` : écoute encore voulue au moment d'ouvrir.
    private static var engine: AVAudioEngine?
    private static var allowed = 0

    /// Son du micro en mono 16 bits à 16 kHz, par petits morceaux, jusqu'à `stop`. Demande l'autorisation la première fois.
    /// La lecture doit déjà être en pause.
    @MainActor
    static func listen() async throws -> AsyncStream<Data> {
        guard await AVAudioApplication.requestRecordPermission() else { throw Failure.denied }
        try Task.checkCancellation() // fenêtre fermée pendant la question d'iOS
        stop()
        turn += 1
        let mine = turn
        let (sound, out) = AsyncStream<Data>.makeStream()
        current = out
        AudioSession.invalidate()
        AudioOutput.queue.async { allowed = mine }
        let opened = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            // 0,2 s : la musique mise en pause finit de descendre (voir `AudioOutput.request`).
            AudioOutput.queue.asyncAfter(deadline: .now() + 0.2) { done.resume(returning: allowed == mine && open(out)) }
        }
        guard opened else {
            if turn == mine { stop() }
            throw Failure.unavailable
        }
        // Il peut se taire sans prévenir (appel, autre app) : jamais allumé plus longtemps que prévu.
        Task {
            try? await Task.sleep(for: .seconds(15))
            if turn == mine { stop() }
        }
        return sound
    }

    /// Micro coupé et session rendue à la lecture. Sans effet s'il n'écoute pas. Aussi appelé par `AudioSession.activate` : une
    /// lecture lancée pendant l'écoute (écran verrouillé, écouteurs) passe avant.
    static func stop() {
        guard let out = current else { return }
        current = nil
        out.finish()
        AudioSession.invalidate()
        AudioOutput.queue.async {
            allowed = 0
            guard let e = engine else { return }
            e.inputNode.removeTap(onBus: 0)
            e.stop()
            engine = nil
            giveBack()
        }
    }

    private static func open(_ out: AsyncStream<Data>.Continuation) -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default, options: [])
            try session.setActive(true)
            let e = AVAudioEngine()
            let format = e.inputNode.outputFormat(forBus: 0)
            // Pas d'entrée (appel en cours) : poser l'écoute ferait planter l'app.
            guard format.sampleRate > 0, format.channelCount > 0,
                  let wanted = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
                  let converter = AVAudioConverter(from: format, to: wanted) else {
                giveBack()
                return false
            }
            e.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
                if let piece = convert(buffer, with: converter, to: wanted) { out.yield(piece) }
            }
            e.prepare()
            try e.start()
            engine = e
            return true
        } catch {
            print("Micro : \(error)")
            giveBack()
            return false
        }
    }

    /// Session rendue (le son des autres apps reprend), puis réglages de la lecture remis.
    private static func giveBack() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        AudioSession.configure()
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> Data? {
        let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return nil }
        var given = false
        _ = converter.convert(to: out, error: nil) { _, status in
            // Un seul morceau à la fois ; `noDataNow` (pas « fin ») : le convertisseur continue au suivant sans coupure.
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard out.frameLength > 0, let samples = out.int16ChannelData else { return nil }
        return Data(bytes: samples[0], count: Int(out.frameLength) * MemoryLayout<Int16>.size)
    }
}
