# Facet — lanceur macOS

Coquille Dock pour le viewer : le **code** et le **venv** restent dans le clone git ; **data/config** dans le dossier bibliothèque (`install.env`).

Calqué sur [`installer/` Windows](../Facet-Env.ps1). Mises à jour code : [UPDATING.md](UPDATING.md). Retour arrière : [ROLLBACK.md](ROLLBACK.md).

Branche produit du fork : **`master`** (amont + cette coquille). Ne pas développer
sur les références `installer/mac` ou `merge/upstream-v131`.

**Référence fonctionnelle** (webview Dock validée manuellement) : commit **`604aa785`**.  
Validation détaillée : [VALIDATION.md](VALIDATION.md) — distribution à tiers : [DISTRIBUTION.md](DISTRIBUTION.md).

## Première utilisation

1. Dossier bibliothèque (`data/`, `config/`, `logs/`).
2. `cp installer/mac/install.env.example …/Facet/install.env`
3. `~/.config/facet/install.env` avec `FACET_INSTALL_ROOT="/chemin/vers/Facet"`
4. `bash rebuild-deploy-mac.sh` → **`/Applications/Facet.app`** (unique installation habituelle) + `/Applications/Quit Facet.command` (icône : `installer/mac/Facet.png` → `Facet.icns`). `build-facet-app.sh` ne déploie plus : il construit vers une destination explicite, normalement temporaire, et refuse `/Applications` comme `~/Applications`.
5. Glisser **`/Applications/Facet.app`** dans le Dock.

## Reconstruction et installation (`rebuild-deploy-mac.sh`)

Pour reconstruire et réinstaller **cette** application WKWebView (celle de
`installer/mac/`, identifiant `ca.bolet777.facet.viewer`) depuis le code local
courant — sans aucun `git pull` / merge / push ni changement de branche :

```bash
bash rebuild-deploy-mac.sh           # → /Applications/Facet.app (commande principale)
bash rebuild-deploy-mac.sh --open    # idem, puis lance l'application
bash rebuild-deploy-mac.sh --migrate # idem + retire une ancienne copie ~/Applications
```

Le script, lançable depuis n'importe quel dossier, enchaîne :

1. **Prérequis en lecture seule** : outils (dont `swiftc`, exigé — pas de repli
   bash), résolution de `install.env` comme le lanceur (`FACET_INSTALL_ROOT`,
   `FACET_CODE` doit être ce clone, base et config présentes). La bibliothèque
   n'est ni ouverte ni modifiée à ce stade.
2. **Arrêt propre** de l'application active concernée (Cmd+Q adressé au bundle
   remplacé) et de son serveur géré via `launch-facet.sh stop` — jamais un
   processus étranger.
3. **Reconstruction** : `install.sh` (environnement Python, dépendances, client
   Angular), puis `build-facet-app.sh` — mais vers un **emplacement
   temporaire**, car ce dernier fait `rm -rf` sur sa destination avant de
   compiler. Toute étape qui échoue arrête le script et préserve l'application
   installée.
4. **Vérification structurelle** du bundle stagé (binaire Mach-O, identifiant,
   icône, ressources du lanceur). `--verify-launcher` lance en plus
   `verify-launcher-webview.sh` ; il est désactivé par défaut car ce test
   arrête/redémarre le serveur géré de la bibliothèque configurée.
5. **Installation** : l'ancienne application est mise de côté à côté de la
   destination, le nouveau bundle est substitué puis re-vérifié ; en cas
   d'échec, l'ancienne est restaurée. `sudo` n'est demandé que pour déplacer
   les bundles dans un parent non inscriptible (typiquement `/Applications`),
   jamais pour compiler.

**Ambiguïté `/Applications` ↔ `~/Applications`** : l'installation habituelle
unique est `/Applications/Facet.app`. Si l'ancien emplacement `~/Applications`
contient encore cette application, le script explique la migration et, après
une installation réussie **et vérifiée**, ne la retire qu'avec `--migrate` (ou
confirmation interactive) — en la **déplaçant vers une sauvegarde récupérable
hors des dossiers Applications** (`~/.local/share/facet/app-backups/`, ou
`$FACET_APP_BACKUP_DIR`), jamais en la détruisant. L'ancien raccourci
`~/Applications/Quit Facet.command` est retiré vers la même sauvegarde ; le
raccourci actif vit à côté de l'application : `/Applications/Quit Facet.command`.
À défaut de `--migrate`, le script s'arrête avant de modifier quoi que ce soit.
Astuce pour valider le parcours sans toucher aux installations canoniques :
`bash rebuild-deploy-mac.sh --dest /tmp/Facet-test/Facet.app` (destination
temporaire explicite : l'application en cours n'est ni quittée ni remplacée, et
son `Quit Facet.command` va dans le dossier temporaire). Options utiles :
`--skip-client` (transmis à `install.sh`) et `--skip-install` (itérations
rapides, venv et client supposés à jour).

Ne pas confondre avec `macos/build-app.sh`, qui construit l'**autre**
application (`io.github.ncoevoet.facet`, DMG autonome) : `rebuild-deploy-mac.sh`
ne l'appelle jamais.

## Mise à jour depuis l'amont (`update-facet-mac.sh`)

`bash update-facet-mac.sh`, à la racine du clone, **récupère `upstream/master` et l'intègre au fork**, puis réinstalle `/Applications/Facet.app`. Elle s'utilise depuis n'importe quel dossier. Elle résout la bibliothèque comme le lanceur, sans exiger que `FACET_CODE` ou `FACET_INSTALL_ROOT` soient déjà exportés.

Ce n'est pas `rebuild-deploy-mac.sh`. Celui-ci reconstruit le code déjà présent dans le clone : aucun `git fetch`, aucune fusion, aucun push. `update-facet-mac.sh` fait la récupération et la fusion, puis appelle `rebuild-deploy-mac.sh` seulement pour installer le résultat. Elle ne pousse pas. Elle ne déploie pas dans `~/Applications`. Le détail, les reprises (`--continue`, `--abort`, `--resume`, `--rollback`, `--acknowledge-migration`) et les limites (venv hors transaction, pas de migration automatique) sont dans [UPDATING.md](UPDATING.md).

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
| **Quit Facet.command** (/Applications, à côté de Facet.app) | Appelle `stop` |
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

Depuis la racine du clone. Ces trois-là ne quittent pas Facet.app :

```bash
bash installer/mac/verify-launcher-config.sh
bash installer/mac/verify-snapshot.sh
bash installer/mac/verify-restore-access.sh
bash installer/mac/verify-restore-path.sh        # base restaurée au chemin configuré, instance temporaire
bash installer/mac/verify-access-webview.sh      # WKWebView temporaire, autre identifiant
bash installer/mac/verify-update-integration.sh  # fork + amont temporaires
bash installer/mac/verify-update-guard.sh        # clone et viewer temporaires
bash installer/mac/verify-update-recovery.sh     # bascule interrompue puis reprise ou retour, ~2 min
bash installer/mac/verify-update-orchestrator.sh # update-facet-mac.sh, dépôts temporaires seulement
bash installer/mac/verify-webview-repro.sh
bash installer/mac/verify-launcher-isolated.sh   # second viewer, base /tmp, port 58997
```

`switch-update.sh` arrête le viewer du `--root` qu’on lui donne, puis fait un fast-forward et remplace `client/dist` sous journal (`--resume` / `--rollback` après une interruption). `prepare-update.sh` ne l’arrête pas : il fusionne l’amont dans un worktree au HEAD du fork. Ni l’un ni l’autre ne vise `/Applications/Facet.app`. Le parcours complet est dans [UPDATING.md](UPDATING.md).

Celles-ci arrêtent ou lisent l’installation en service. Ne pas les lancer pour une simple vérification de code :

```bash
bash installer/mac/verify-launcher-webview.sh   # stop puis relance le viewer configuré
bash installer/mac/verify-launcher.sh           # idem
bash installer/mac/verify-launcher-library.sh 1000   # lit le nombre de photos de *votre* base
```

Le détail et l’ordre (tests, puis installation, puis `git push origin master`) sont dans [UPDATING.md](UPDATING.md).

**Manuels** (Facet.app) : voir [VALIDATION.md](VALIDATION.md) — scénarios Dock/webview validés après `604aa785` ; checklist exports / Lightroom / liens **à faire** avant extension.

Réouverture Dock : `Facet.app` n’appelle `open` qu’après un `launch-facet.sh status` réussi (serveur prêt), pas après un délai fixe.

## Interface (`FACET_UI`)

| Valeur | Comportement |
|--------|----------------|
| `browser` (défaut) | Ouvre Safari/Chrome via `open` après démarrage |
| `webview` | Fenêtre native **WKWebView** ; pas d’onglet navigateur au lancement |

Dans votre `install.env` : `FACET_UI=webview`. Repli : `FACET_UI=browser`.

**Session** : la fenêtre Facet utilise le magasin WebKit de l’application (`WKWebsiteDataStore.default()`). Les identifiants sont **séparés** de Safari/Chrome : se connecter dans l’app ne connecte pas le navigateur, et inversement.

**Accès local** : au démarrage, le lanceur crée `data/access.key` (mode `0600`) dans le dossier bibliothèque et passe `FACET_ACCESS_KEY` au `viewer.py`. C’est le mécanisme déjà fourni par l’amont (`api/access_key.py`) : sans cookie `facet_access` ni en-tête `X-Facet-Access-Key`, le viewer refuse les requêtes autres que `/mcp`. La fenêtre charge une fois `/api/access` pour poser le cookie, puis la galerie. La commande `url` et `logs/launcher.log` ne contiennent pas la clé. Ce fichier n’est pas celui de l’application officielle (`~/Library/Application Support/Facet/access.key`) : les deux apps peuvent coexister, avec des identifiants de bundle différents (`ca.bolet777.facet.viewer` et `io.github.ncoevoet.facet`).

**Ponts WKWebView** : la détection, l’iframe de téléchargement et les messages `facetBatchDownload` / `facetSaveBlob` sont centralisés dans `client/src/app/shared/utils/download.ts`. Le reste du client appelle ces fonctions. Les réponses natives vivent dans `FacetWebViewController.swift` et `FacetBatchDownload.swift`, qui reconnaissent `/api/download`, `/api/photo/social_crop` et les en-têtes `Content-Disposition`.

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

## Fenêtre « À propos de Facet »

Menu **Facet → À propos de Facet** : icône et nom, courte description (adaptée de `README.fr.md`), versions, commit embarqué, licence MIT, liens externes (navigateur par défaut) et section **Crédits** repliée.

| Information | Source au build (aucune valeur Facet codée en dur dans le Swift) |
|---|---|
| Version Facet | `pyproject.toml` (`version`), recopiée par `build-facet-app.sh` dans `Info.plist` (`FacetVersion`, aussi `CFBundleShortVersionString`) |
| Version intégration macOS | propre à cette coquille WKWebView (`FacetMacIntegrationVersion`, héritée de l’ancien `0.1.0`), distincte de la version Facet |
| Commit | `git rev-parse HEAD` au build, embarqué (`FacetBuildCommit`, + `FacetBuildTree`, `FacetBuildDate`) : lisible dans l’app installée **sans le dépôt** |
| Description | phrase d’ouverture de `README.fr.md`, adaptée |
| Crédits | projet d’origine : Nicolas Coevoet (`LICENSE`, `pyproject.toml`) et contributeurs de `ncoevoet/facet` ; intégration macOS présente : fork `bolet777/facet` — sans attribuer tout le projet au fork |
| Licence / liens | MIT (`LICENSE`) ; adresses vérifiées : `github.com/ncoevoet/facet`, `github.com/bolet777/facet`, documentation et licence du projet d’origine |

`rebuild-deploy-mac.sh` revérifie ces clés dans le bundle stagé puis installé (`FacetVersion` doit égaler `pyproject.toml`).

## Fichiers

| Fichier | Rôle |
|---------|------|
| `facet-env.sh` | `install.env` |
| `facet-process.sh` | Identité processus, état, stop |
| `launch-facet.sh` | Orchestration |
| `stop-facet.sh` | Raccourci stop |
| `build-facet-app.sh` | Construit le bundle vers une destination explicite (temporaire) ; ne déploie pas — installation via `rebuild-deploy-mac.sh` (racine) |
| `verify-launcher.sh` | Arrête puis relance le viewer de la bibliothèque configurée |