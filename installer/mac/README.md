# Facet — lanceur macOS

Coquille Dock pour le viewer : le **code** et le **venv** restent dans le clone git ; **data/config** dans le dossier bibliothèque (`install.env`).

Calqué sur [`installer/` Windows](../Facet-Env.ps1). Mises à jour code : [UPDATING.md](UPDATING.md).

**Référence fonctionnelle** (webview Dock validée manuellement) : commit **`604aa785`**.  
Validation détaillée : [VALIDATION.md](VALIDATION.md) — distribution à tiers : [DISTRIBUTION.md](DISTRIBUTION.md).

## Première utilisation

1. Dossier bibliothèque (`data/`, `config/`, `logs/`).
2. `cp installer/mac/install.env.example …/Facet/install.env`
3. `~/.config/facet/install.env` avec `FACET_INSTALL_ROOT="/chemin/vers/Facet"`
4. `bash installer/mac/build-facet-app.sh` → `~/Applications/Facet.app` + `Quit Facet.command` (icône : `installer/mac/Facet.png` → `Facet.icns`)
5. Glisser **Facet.app** dans le Dock.

## Politique serveur

| Situation | Comportement |
|-----------|----------------|
| Instance **déjà gérée** (même DB, config, port, `viewer.py`) | **Pas de second serveur** — ouverture du navigateur |
| Relance **Facet.app** alors qu’il tourne | Dialogue **Ouvrir** / **Quitter Facet** |
| **Facet.command** (`run`) si déjà actif | Ouvre le navigateur (pas de dialogue) |
| **stop** / **Quit Facet.command** | Arrêt **uniquement** si l’identité du processus correspond |
| Port pris par **autre** service | Refus de démarrer ; **stop** ne tue pas l’étranger |
| Fichier `facet-viewer.launch` obsolète | Ignoré / effacé après contrôle `pid` + ligne de commande + `DB_PATH` / `FACET_CONFIG` dans l’environnement |

**Chemins bibliothèque** : `DB_PATH` et `FACET_CONFIG` viennent de `install.env` ou des défauts sous `FACET_INSTALL_ROOT`. Une variable du shell parent (ex. `DB_PATH=/tmp/...`) n’est **pas** reprise sauf si `install.env` la fixe explicitement.

**Adoption** : si Facet tourne déjà avec la **même identité** (`DB_PATH`, `FACET_CONFIG`, port, `viewer.py`), un lancement **`run` / `app`** peut **enregistrer** le PID existant avant réutilisation ou arrêt. En revanche, **`status`** et **`open`** restent **sans effet de bord** (ils ne créent jamais `facet-viewer.launch`). **`stop`** / **Quitter Facet** arrêtent un processus conforme **sans** adoption préalable.

**Concurrence** : `run` / `app` prennent un verrou `data/facet-start.lock.d` (création de répertoire atomique ; propriétaire mort = récupération après crash). Deux lancements rapprochés n’amènent qu’**un** serveur.

## Arrêt

| Moyen | Effet |
|-------|--------|
| **Cmd+Q** sur Facet.app | Le binaire Swift du bundle envoie SIGINT/SIGTERM au lanceur bash → arrêt du `viewer.py` |
| Clic Dock (app déjà ouverte) | `open` (navigateur) sans second serveur — `LSMultipleInstancesProhibited` |
| `launch-facet.sh stop` ou `stop-facet.sh` | Idem, même si démarré via `.command` |
| **Quit Facet.command** (~/Applications) | Appelle `stop` |
| Relance Facet.app → **Quitter Facet** | Arrêt puis fin de l’app |

Mode **run** : le Terminal ne garde pas le serveur ; utiliser **stop** pour arrêter.

## Journaux

| Fichier | Contenu |
|---------|---------|
| `logs/viewer.out.log` | stdout viewer |
| `logs/viewer.err.log` | stderr viewer |
| `logs/launcher.log` | start / stop / adopt / stale PID |
| `data/facet-viewer.launch` | pid, port, chemins (état courant) |

## Commandes

```bash
launch-facet.sh run | app | open | stop | status
```

## Tests

**Automatisés** (lanceur / cycle de vie — pas de validation pixel WKWebView) :

```bash
bash installer/mac/verify-launcher-isolated.sh
bash installer/mac/verify-launcher-webview.sh
bash installer/mac/verify-launcher.sh            # install.env courant
bash installer/mac/verify-launcher-library.sh 1000   # optionnel, *votre* bibliothèque
```

**Manuels** (Facet.app) : voir [VALIDATION.md](VALIDATION.md) — scénarios Dock/webview validés après `604aa785` ; checklist exports / Lightroom / liens **à faire** avant extension.

Réouverture Dock : `Facet.app` n’appelle `open` qu’après un `launch-facet.sh status` réussi (serveur prêt), pas après un délai fixe.

## Interface (`FACET_UI`)

| Valeur | Comportement |
|--------|----------------|
| `browser` (défaut) | Ouvre Safari/Chrome via `open` après démarrage |
| `webview` | Fenêtre native **WKWebView** ; pas d’onglet navigateur au lancement |

Dans votre `install.env` : `FACET_UI=webview`. Repli : `FACET_UI=browser`.

**Session** : la fenêtre Facet utilise le magasin WebKit de l’application (`WKWebsiteDataStore.default()`). Les identifiants sont **séparés** de Safari/Chrome : se connecter dans l’app ne connecte pas le navigateur, et inversement.

Fermer la fenêtre (❌) **masque** la fenêtre ; le serveur reste actif. **Cmd+Q** arrête le serveur (politique existante).

```bash
bash installer/mac/verify-launcher-webview.sh
```

### Téléchargements / fichiers (webview)

| Usage Facet | Mécanisme | État webview |
|-------------|-----------|----------------|
| Exports / images sélection | Facet.app : iframe `/api/download` + `WKDownload` ; navigateur : blob | à valider dans Facet.app |
| Manifeste Lightroom, CSV stats | idem | **OK** |
| Import JSON Lightroom | `<input type="file">` | **OK** via `NSOpenPanel` |
| Liens maps / docs / `_blank` | navigation externe | **OK** → navigateur système |
| Scan par dossier (UI scan) | chemins config API, pas file picker web | inchangé |
| Navigation `routerLink` `_blank` | même origine | **OK** dans la webview |

## Fichiers

| Fichier | Rôle |
|---------|------|
| `facet-env.sh` | `install.env` |
| `facet-process.sh` | Identité processus, état, stop |
| `launch-facet.sh` | Orchestration |
| `stop-facet.sh` | Raccourci stop |
| `build-facet-app.sh` | Construit les apps |
| `verify-launcher.sh` | Tests automatisés partiels |