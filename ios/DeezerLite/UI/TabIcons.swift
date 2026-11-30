import UIKit

/// Icônes de la barre d'onglets, dessinées par l'app (carré de 24 x 24, mis à l'échelle). En mode modèle : la barre leur
/// donne elle-même sa couleur, sélectionnée ou non.
enum TabIcons {
    /// Maison au toit arrondi, porte découpée dans le bas.
    static let home = draw { c in
        c.addPath(outline([
            (12, 1.6, 2.2), (21.4, 10.2, 2.4), (21.4, 22.4, 2.8),
            (14.8, 22.4, 0.9), (14.8, 14.6, 1), (9.2, 14.6, 1), (9.2, 22.4, 0.9),
            (2.6, 22.4, 2.8), (2.6, 10.2, 2.4),
        ]))
        c.fillPath()
    }

    /// Carré à la note de musique découpée, deux barres empilées au-dessus : le haut arrondi, le bas plat, comme le bord de
    /// pochettes rangées derrière. Avant, deux petites capsules arrondies des deux côtés, plus étroites.
    /// Mesures prises sur l'icône voulue : carré de 17,8 (avant 18 x 17, coins de 4,4), barres de 9 et 13,2 de large.
    static let library = draw { c in
        ledge(c, CGRect(x: 7.5, y: 0.05, width: 9, height: 1.47))
        ledge(c, CGRect(x: 5.4, y: 2.99, width: 13.2, height: 1.47))
        c.addPath(CGPath(roundedRect: CGRect(x: 3.1, y: 6.21, width: 17.8, height: 17.8), cornerWidth: 2.95, cornerHeight: 2.95, transform: nil))
        c.fillPath()
        // Note : ce qui est dessiné ici devient transparent.
        c.setBlendMode(.clear)
        // Centrée à l'œil dans le carré : un peu à gauche du centre exact, le côté droit de la note étant plus lourd.
        c.addEllipse(in: CGRect(x: 6.65, y: 16.75, width: 4.2, height: 3.5))
        c.addEllipse(in: CGRect(x: 12.35, y: 15.65, width: 4.2, height: 3.5))
        c.addRect(CGRect(x: 9.45, y: 11.15, width: 1.4, height: 7.4))
        c.addRect(CGRect(x: 15.15, y: 10.05, width: 1.4, height: 7.4))
        c.move(to: CGPoint(x: 9.45, y: 11.15))
        c.addLine(to: CGPoint(x: 16.55, y: 9.75))
        c.addLine(to: CGPoint(x: 16.55, y: 11.75))
        c.addLine(to: CGPoint(x: 9.45, y: 13.15))
        c.closePath()
        c.fillPath()
    }

    /// Barre au-dessus du carré : coins du haut arrondis, plus larges que hauts (le bord d'une pochette rangée derrière),
    /// bas plat. Un carré arrondi qui dépasse sous la barre, coupé à sa hauteur.
    private static func ledge(_ c: CGContext, _ rect: CGRect) {
        c.saveGState()
        c.clip(to: rect)
        c.addPath(CGPath(roundedRect: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 1),
                         cornerWidth: 2, cornerHeight: 1.2, transform: nil))
        c.fillPath()
        c.restoreGState()
    }

    private static func draw(_ body: (CGContext) -> Void) -> UIImage {
        let side: CGFloat = 27
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { renderer in
            let c = renderer.cgContext
            c.scaleBy(x: side / 24, y: side / 24)
            c.setFillColor(UIColor.black.cgColor)
            body(c)
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    /// Contour fermé passant par ces points (x, y, rayon de l'arrondi).
    private static func outline(_ points: [(CGFloat, CGFloat, CGFloat)]) -> CGPath {
        let path = CGMutablePath()
        let first = points[0], last = points[points.count - 1]
        path.move(to: CGPoint(x: (first.0 + last.0) / 2, y: (first.1 + last.1) / 2))
        for (i, p) in points.enumerated() {
            let next = points[(i + 1) % points.count]
            path.addArc(tangent1End: CGPoint(x: p.0, y: p.1), tangent2End: CGPoint(x: next.0, y: next.1), radius: p.2)
        }
        path.closeSubpath()
        return path
    }
}
