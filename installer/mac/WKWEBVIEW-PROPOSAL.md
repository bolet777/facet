# Étape 3 — fenêtre native (WKWebView)

**Statut** : **3a livré** (`604aa785`) — fenêtre, attente, chargement, Cmd+Q, Dock, navigation locale/externe de base. Suite : [VALIDATION.md](VALIDATION.md) (checklist manuelle restante), [DISTRIBUTION.md](DISTRIBUTION.md).

Objectif : garder l’Angular servi par `viewer.py` (zéro fork UI), coquille Swift = cycle de vie serveur + conteneur web.

## Architecture cible

```
Facet.app (Swift)
├── MacOS/Facet          NSApplication + fenêtre
├── Resources/
│   ├── launch-facet.sh  inchangé (start/stop/status)
│   └── facet-env.sh …
└── Flux
    1. Swift lance `launch-facet.sh app` (ou mode `webview` sans `open` navigateur)
    2. Poll `status` jusqu’à prêt
    3. WKWebView → `http://127.0.0.1:<FACET_PORT>/`
```

Variable d’installation : `FACET_UI=browser|webview` (défaut `browser` jusqu’à livraison). Mises à jour : [UPDATING.md](UPDATING.md) prépare le commit dans un worktree, puis bascule le clone après avoir arrêté le viewer concerné. La coquille n’embarque pas les assets Angular.

## Points à valider / implémenter

| Sujet | Approche | Limite éventuelle |
|-------|-----------|-------------------|
| **Connexion** | Charger l’URL locale ; même origine que le viewer | Erreur claire si serveur mort (page d’attente ou alerte) |
| **Session / auth** | `WKWebsiteDataStore.default()` pour cookies HTTP ; JWT si stocké côté web | Effacer cache App efface la session ; pas de Keychain sans travail supplémentaire |
| **Édition (mot de passe)** | Identique au navigateur (formulaires existants) | Pas de Touch ID natif |
| **Téléchargements** | `WKNavigationDelegate` + `WKDownload` (macOS 11.3+) ; fallback `open` vers Fichiers | Très gros exports : même contraintes mémoire que Safari intégré |
| **Sélection de fichiers** | `WKUIDelegate` `runOpenPanelWith` → `NSOpenPanel` | Scan par dossier : reproduire les mêmes types MIME qu’en navigateur |
| **Liens externes** | Politique : hostname ≠ `127.0.0.1` → `NSWorkspace.shared.open` | Liens `target=_blank` : intercepter aussi |
| **WebSocket** (`/api/mcp/bridge`) | Même origine, normalement OK dans WKWebView | À tester après brancher MCP in-page |
| **Cmd+Q / Dock** | Conservé via délégué actuel ; fenêtre visible → `hasVisibleWindows` pour réouverture (focus fenêtre plutôt que nouvel onglet externe) |
| **Notarisation** | Entitlement réseau client suffit pour localhost | Pas d’ATS exception pour hors localhost si liens externes ouverts dans Safari |

## Phasage suggéré

1. **3a** — Fenêtre + WKWebView, pas d’`open` navigateur si `FACET_UI=webview` ; mode `browser` inchangé.
2. **3b** — Délégués navigation (externe, téléchargements, open panel).
3. **3c** — Réouverture Dock : activer/focus fenêtre si serveur prêt ; un clic = une surface.
4. **3d** — Tests manuels checklist (login, export, upload scan, lien doc externe).

## Hors scope initial

- App Store sandbox stricte avec accès disque arbitraire (chemins photos restent validés côté API).
- Remplacement d’ExifTool / CLI par des APIs natives.
- Offline sans serveur local.

## Prérequis avant codage

- Valider le mode par défaut (`browser` vs `webview`) pour les bêta utilisateurs.
- Décider si `verify-launcher` doit couvrir le build webview (smoke : fenêtre + titre document `/`).