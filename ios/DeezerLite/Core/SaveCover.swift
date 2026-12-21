import Photos
import UIKit

extension Player {
    /// Réglages › « Appui long : enregistrer la pochette » (désactivé par défaut) : la pochette du titre en cours, en
    /// grand (1500 px), ajoutée à Photos. Accès demandé une fois, en ajout seulement : l'app ne voit pas la photothèque.
    func saveCurrentCoverToPhotos() {
        guard let track = current, track.id != 0, let url = cover(track) else {
            showToast(tr("Pas de pochette pour ce titre"), seconds: 3)
            return
        }
        Task {
            // En général déjà en mémoire : c'est celle affichée dans le grand lecteur.
            guard let image = await CoverLoader.shared.image(url: url, pixels: CoverLoader.large) else {
                showToast(tr("Pochette indisponible pour le moment"), seconds: 3)
                return
            }
            await saveToPhotos(image, done: tr("Pochette enregistrée dans Photos"))
        }
    }

    /// Image ajoutée à Photos, avec un message dans tous les cas. `true` : elle y est.
    @discardableResult
    func saveToPhotos(_ image: UIImage, done: String) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            askPhotosAccess()
            return false
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            showToast(done)
            return true
        } catch {
            showToast(tr("Enregistrement impossible"), seconds: 3)
            return false
        }
    }

    /// Ajout de photos refusé : alerte d'iOS avec un bouton vers la page de l'app dans Réglages. Avant, un message décrivait
    /// le chemin, avec un nom d'app qui n'y est plus (« Deezer Lite »).
    private func askPhotosAccess() {
        let alert = UIAlertController(title: tr("Accès à Photos refusé"),
                                      message: tr("Autorise l'ajout de photos pour Deezer dans les réglages de l'iPhone."), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: tr("Annuler"), style: .cancel))
        alert.addAction(UIAlertAction(title: tr("Ouvrir les réglages"), style: .default) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        })
        UIApplication.shared.topController?.present(alert, animated: true)
    }
}

extension UIApplication {
    /// Écran affiché devant les autres (page, grand lecteur, feuille) : celui qui peut en présenter un de plus.
    var topController: UIViewController? {
        var top = connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        while let shown = top?.presentedViewController { top = shown }
        return top
    }
}
