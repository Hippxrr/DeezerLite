import AVFoundation

enum AudioSession {
    /// Catégorie lecture : le son continue écran verrouillé et ignore le bouton silencieux.
    static func configure() {
        let session = AVAudioSession.sharedInstance()
        do {
            // TEMPORAIRE (test AirPods) : essai C, sinon toujours `.longFormAudio`.
            try session.setCategory(.playback, mode: .default, policy: AirPodsTest.plain ? .default : .longFormAudio)
            // Tampon plus long = moins de réveils du CPU. Écran verrouillé, iOS passe de lui-même à 4096 trames.
            try session.setPreferredIOBufferDuration(0.046)
        } catch {
            print("AVAudioSession : \(error)")
        }
    }

    /// Session déjà active : `activate()` ne refait pas l'appel système (il peut prendre plusieurs millisecondes
    /// sur le thread principal, au moment même d'une animation de changement de titre).
    private static var active = false

    /// Activée seulement au moment de jouer : ouvrir l'app ne coupe pas la musique d'une autre app. L'appel système se fait sur
    /// la file du moteur audio, donc toujours avant son démarrage (avant, sur le fil principal, au moment de l'appui).
    static func activate() {
        Microphone.stop() // lecture lancée pendant une reconnaissance : elle passe avant
        guard !active else { return }
        active = true
        AudioOutput.activateSession()
    }

    /// Déconnexion : on rend la main aux autres apps audio.
    static func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        active = false
    }

    /// iOS a coupé la session (appel, redémarrage du service audio) : la prochaine lecture la réactive.
    static func invalidate() {
        active = false
    }
}
