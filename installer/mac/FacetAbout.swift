import AppKit
import Foundation

/// Fenêtre « À propos de Facet » de l'intégration macOS (WKWebView).
///
/// Toutes les valeurs affichées qui peuvent diverger du projet sont lues
/// dans `Info.plist`, où `installer/mac/build-facet-app.sh` les génère au
/// moment du build : version Facet depuis `pyproject.toml`, commit git
/// courant (embarqué, donc lisible sans le dépôt), version propre à
/// l'intégration macOS. Rien n'est codé en dur ici, hormis les textes et
/// les adresses vérifiées des liens.
///
/// Crédits (sources, sans attribution inventée) :
/// - Projet d'origine : Nicolas Coevoet — `LICENSE` (« Copyright (c) 2026
///   Nicolas Coevoet », projet https://github.com/ncoevoet/facet) et
///   `pyproject.toml` (`authors`). Les autres contributeurs sont ceux du
///   dépôt d'origine, non énumérés individuellement faute de liste
///   documentée dans le projet.
/// - Intégration macOS présente (coquille WKWebView / lanceur Dock,
///   identifiant `ca.bolet777.facet.viewer`) : fork
///   https://github.com/bolet777/facet (remote `origin`, auteur git
///   `bolet777` de `installer/mac/` et `rebuild-deploy-mac.sh`).
final class FacetAboutWindowController: NSWindowController {
    private var creditsField: NSTextField?
    private var creditsToggle: NSButton?

    private static func info(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return value
    }

    private static var facetVersion: String {
        info("FacetVersion") ?? info("CFBundleShortVersionString") ?? "inconnue"
    }

    private static var macIntegrationVersion: String {
        info("FacetMacIntegrationVersion") ?? "inconnue"
    }

    private static var buildCommit: String {
        info("FacetBuildCommit") ?? "inconnu"
    }

    private static let links: [(title: String, url: String)] = [
        ("Projet d’origine", "https://github.com/ncoevoet/facet"),
        ("Fork bolet777", "https://github.com/bolet777/facet"),
        ("Documentation", "https://github.com/ncoevoet/facet/blob/master/docs/README.md"),
        ("Licence MIT", "https://github.com/ncoevoet/facet/blob/master/LICENSE"),
    ]

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "À propos de Facet"
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)
        buildContent()
    }

    private func label(_ text: String, font: NSFont, color: NSColor = .labelColor,
                       alignment: NSTextAlignment = .center, selectable: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.stringValue = text
        field.font = font
        field.textColor = color
        field.alignment = alignment
        field.isEditable = false
        field.isSelectable = selectable
        field.isBordered = false
        field.drawsBackground = false
        field.maximumNumberOfLines = 0
        return field
    }

    private func buildContent() {
        guard let window, let content = window.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .centerX
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            root.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
        ])

        // Icône du bundle (Facet.icns via CFBundleIconFile) et nom.
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setContentHuggingPriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 72),
            icon.heightAnchor.constraint(equalToConstant: 72),
        ])
        icon.setAccessibilityLabel("Icône Facet")
        root.addArrangedSubview(icon)

        root.addArrangedSubview(label("Facet", font: .boldSystemFont(ofSize: 28)))
        // Description adaptée de README.fr.md (phrase d'ouverture).
        root.addArrangedSubview(label(
            "Moteur local d’analyse et de tri de photos. Facet évalue chaque image selon 9 dimensions — de la qualité esthétique à la netteté des visages — puis permet de parcourir, trier et organiser la bibliothèque via une galerie web. Tout fonctionne sur cette machine ; aucun cloud, compte ou clé d’API.",
            font: .systemFont(ofSize: 12), color: .secondaryLabelColor))

        var commitText = Self.buildCommit
        if let tree = Self.info("FacetBuildTree") {
            commitText += "  ·  arborescence \(tree)"
        }
        if let date = Self.info("FacetBuildDate") {
            commitText += "  ·  construit le \(date)"
        }
        let versions = label(
            "Facet \(Self.facetVersion)   ·   Intégration macOS \(Self.macIntegrationVersion)\nCommit : \(commitText)",
            font: .monospacedSystemFont(ofSize: 11, weight: .regular),
            color: .secondaryLabelColor, selectable: true)
        root.addArrangedSubview(versions)

        root.addArrangedSubview(label(
            "Copyright © 2026 Nicolas Coevoet — Licence MIT",
            font: .systemFont(ofSize: 11), color: .secondaryLabelColor))

        // Liens externes : navigateur par défaut (NSWorkspace).
        let linksRow = NSStackView()
        linksRow.orientation = .horizontal
        linksRow.spacing = 8
        for (index, link) in Self.links.enumerated() {
            let button = NSButton(title: link.title, target: self, action: #selector(openLink(_:)))
            button.bezelStyle = .rounded
            button.tag = index
            button.setAccessibilityLabel("Ouvrir : \(link.title)")
            linksRow.addArrangedSubview(button)
        }
        root.addArrangedSubview(linksRow)

        let toggle = NSButton(title: "Afficher les crédits", target: self, action: #selector(toggleCredits(_:)))
        toggle.bezelStyle = .rounded
        creditsToggle = toggle
        root.addArrangedSubview(toggle)

        let credits = label(Self.creditsText, font: .systemFont(ofSize: 11),
                            color: .secondaryLabelColor, alignment: .left, selectable: true)
        credits.isHidden = true
        creditsField = credits
        root.addArrangedSubview(credits)
    }

    private static let creditsText = """
    Crédits

    Projet d’origine — Facet, par Nicolas Coevoet (auteur documenté dans \
    LICENSE et pyproject.toml) et les contributeurs du dépôt \
    ncoevoet/facet. Code sous licence MIT.

    Intégration macOS (cette application) — coquille WKWebView et lanceur \
    Dock du fork bolet777/facet, distincte de l’application macOS autonome \
    du projet d’origine (macos/, io.github.ncoevoet.facet). Elle lance le \
    serveur Facet local sans en modifier le fonctionnement ni la bibliothèque.

    Modèles tiers — certains modèles téléchargés par Facet ont leurs \
    propres licences, parfois non commerciales (par ex. pyiqa et les poids \
    InsightFace). Voir « Third-party models » dans la documentation du \
    projet d’origine.
    """

    @objc private func openLink(_ sender: NSButton) {
        guard Self.links.indices.contains(sender.tag),
              let url = URL(string: Self.links[sender.tag].url) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleCredits(_ sender: NSButton) {
        guard let credits = creditsField else { return }
        credits.isHidden.toggle()
        sender.title = credits.isHidden ? "Afficher les crédits" : "Masquer les crédits"
        window?.layoutIfNeeded()
        if let window {
            // Garder le haut de la fenêtre en place quand elle grandit.
            var frame = window.frame
            let fitting = window.contentView?.fittingSize ?? frame.size
            let newHeight = min(max(fitting.height + 44, 420), 640)
            frame.origin.y += frame.height - newHeight
            frame.size.height = newHeight
            window.setFrame(frame, display: true, animate: true)
        }
    }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
