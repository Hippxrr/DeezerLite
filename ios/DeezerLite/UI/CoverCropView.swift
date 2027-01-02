import ImageIO
import SwiftUI

/// Photo choisie pour une pochette perso, en attente de cadrage.
struct CoverCrop: Identifiable {
    let id = UUID()
    let card: Card
    let image: UIImage
}

/// Cadrage d'une pochette perso : on pince pour zoomer, on glisse pour placer l'image dans le carré ;
/// l'aperçu montre exactement ce qui sera enregistré.
struct CoverCropView: View {
    let image: UIImage
    /// Image carrée finale (JPEG).
    let onDone: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var cropper = Cropper()

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let side = max(1, min(geo.size.width - 32, geo.size.height - 120))
                let base = fill(side)
                VStack(spacing: 18) {
                    Spacer(minLength: 0)
                    CropScroll(image: image, side: side, base: base, cropper: cropper)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(.white.opacity(0.35), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                    Text(tr("Pince pour zoomer, glisse pour cadrer."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button(tr("Annuler")) { dismiss() } }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(tr("Choisir")) {
                            if let data = render(side: side, base: base) { onDone(data) }
                            dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(tr("Cadrer la pochette"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accentText)
    }

    /// Taille de l'image qui remplit tout juste le carré (zoom 1).
    private func fill(_ side: CGFloat) -> CGSize {
        let w = max(image.size.width, 1), h = max(image.size.height, 1)
        let k = side / min(w, h)
        return CGSize(width: w * k, height: h * k)
    }

    /// Ce qui est visible dans le carré, en 1000 x 1000. Validé en plein rebond : ramené dans l'image, pas de bord vide.
    private func render(side: CGFloat, base: CGSize) -> Data? {
        guard let scroll = cropper.scroll else { return nil }
        let out: CGFloat = 1000
        let k = out / side
        let zoom = min(max(scroll.zoomScale, 1), scroll.maximumZoomScale)
        let shown = CGSize(width: base.width * zoom, height: base.height * zoom)
        let at = CGPoint(x: min(max(scroll.contentOffset.x, 0), max(0, shown.width - side)),
                         y: min(max(scroll.contentOffset.y, 0), max(0, shown.height - side)))
        let drawn = CGSize(width: shown.width * k, height: shown.height * k)
        let origin = CGPoint(x: -at.x * k, y: -at.y * k)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: out, height: out), format: format).jpegData(withCompressionQuality: 0.9) { _ in
            image.draw(in: CGRect(origin: origin, size: drawn))
        }
    }

    /// Photo lue à 2000 px au plus (une photo de 48 Mpx décodée en entier prendrait des centaines de Mo).
    nonisolated static func load(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2000,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Vue de défilement affichée, lue au moment de valider.
private final class Cropper {
    weak var scroll: UIScrollView?
}

/// Image dans une vue de défilement d'iOS : zoom sous les doigts, élan et rebond, comme dans Photos. Avant, gestes calculés à
/// la main : le zoom partait du centre de l'image, sans élan.
private struct CropScroll: UIViewRepresentable {
    let image: UIImage
    let side: CGFloat
    /// Taille de l'image au zoom 1.
    let base: CGSize
    let cropper: Cropper

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.maximumZoomScale = 5
        scroll.alwaysBounceHorizontal = true
        scroll.alwaysBounceVertical = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.scrollsToTop = false
        scroll.addSubview(context.coordinator.picture)
        cropper.scroll = scroll
        return scroll
    }

    /// Image posée au centre, au zoom 1 (à l'ouverture, ou si le carré change de taille).
    func updateUIView(_ scroll: UIScrollView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.side != side else { return }
        coordinator.side = side
        scroll.zoomScale = 1
        scroll.frame.size = CGSize(width: side, height: side)
        coordinator.picture.image = image
        coordinator.picture.frame = CGRect(origin: .zero, size: base)
        scroll.contentSize = base
        scroll.contentOffset = CGPoint(x: (base.width - side) / 2, y: (base.height - side) / 2)
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        let picture = UIImageView()
        var side: CGFloat = 0

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    }
}
