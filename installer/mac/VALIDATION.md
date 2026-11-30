# Validation — lanceur macOS et Facet.app

## Référence fonctionnelle

| Élément | Valeur |
|---------|--------|
| **Commit** | `604aa785` (+ correctifs webview téléchargements sur `installer/mac`) |
| **Périmètre** | Lancement Dock, `FACET_UI=webview`, attente serveur, galerie WKWebView, fermeture fenêtre, Cmd+Q, réouverture Dock, attach serveur déjà actif |
| **Corrections clés** | UI sur thread principal ; Auto Layout overlays ; `_facet_attach_and_wait` ; `WKDownload` + pont blob |

Les évolutions ultérieures partent de ce point. En cas de régression, comparer avec `git show 604aa785 -- installer/mac/`. La branche produit du fork est `master` ; `installer/mac` reste le nom du répertoire et une référence git historique. La sauvegarde à remettre ensemble (code, bundle, client, venv, clé) est décrite dans [ROLLBACK.md](ROLLBACK.md) : ce n’est pas le commit `604aa785`.

---

## Tests automatisés (sans interface graphique)

Ces scripts **ne remplacent pas** un essai dans Facet.app. Ils ne valident pas le rendu WKWebView ni les interactions galerie.

| Script | Couverture | Application installée |
|--------|------------|------------------------|
| `verify-launcher-config.sh` | Chemins, défauts, clé d’accès, serveur HTTP factice | Non touchée |
| `verify-snapshot.sh` | Sauvegarde cohérente d’une bibliothèque fictive | Non touchée |
| `verify-restore-path.sh` | Base restaurée au `DB_PATH` du lanceur, chemins absolus et hors racine, refus sans écrasement, instance temporaire sous clé d’accès | Non touchée ; un viewer temporaire démarre |
| `verify-restore-access.sh` | Restauration fictive et refus d’un bundle sans protection | Non touchée |
| `verify-access-webview.sh` | Galerie de test, clé conservée, WKWebView temporaire | Non touchée |
| `verify-update-integration.sh` | Préparation fork + amont dans un worktree : fusion, conflit récupérable, échecs, fast-forward | Non touchée ; un viewer temporaire est arrêté |
| `verify-update-recovery.sh` | Bascule interrompue à chaque étape (dont SIGKILL), `--resume`, `--rollback`, modifications locales conservées | Non touchée ; une trentaine de viewers temporaires, ~2 min |
| `verify-update-guard.sh` | Préparation et bascule d’un clone temporaire | Non touchée ; un viewer temporaire est arrêté |
| `verify-launcher-isolated.sh` | Verrou, PID stale, volume, échec démarrage, concurrence — base `/tmp`, port 58997 | Non arrêtée ; un second viewer démarre |
| `verify-bundle-signature.sh` | Bundle temporaire : signature ad hoc scellée, icône, scripts, attente du lanceur hors du thread principal, messages d’erreur de démarrage encore présents | Non touchée |
| `verify-webview-repro.sh` | Lots, annulation, fichier unique, CSV — bundle temporaire | Non quittée |
| `verify-launcher.sh` | Cycle run/stop sur la bibliothèque configurée, sans ouvrir le navigateur | **Arrêtée** puis relancée |
| `verify-launcher-webview.sh` | Modes `ui`/`url` sur cette même bibliothèque | **Arrêtée** puis relancée |
| `verify-launcher-library.sh` | Seuil sqlite du nombre de photos | Non arrêtée ; **lit votre base** |

Sans quitter l’app, depuis la racine du clone :

```bash
bash installer/mac/verify-launcher-config.sh
bash installer/mac/verify-snapshot.sh
bash installer/mac/verify-restore-access.sh
bash installer/mac/verify-restore-path.sh
bash installer/mac/verify-update-integration.sh
bash installer/mac/verify-update-guard.sh
bash installer/mac/verify-update-recovery.sh
(cd client && npx ng test --watch=false --include='src/app/shared/utils/download.spec.ts')
bash installer/mac/verify-launcher-isolated.sh
bash installer/mac/verify-webview-repro.sh
```

Le `ng test` compile les sources. Il ne produit pas `client/dist`. L’app installée sert le `dist` construit par `install.sh` ou par `(cd client && npm ci && npm run build)`.

Les deux scripts qui font `stop` sur le viewer configuré, et la lecture de la base réelle, ne font pas partie de ce bloc.

---

## Vérifications manuelles — validées (install. Cyril)

Date : après correctifs téléchargement WKWebView (nov. 2026). Le 29/11/2026, sur l’application installée depuis `f7df6b5d`, seule la galerie a été confirmée. Les autres lignes de cette section n’ont pas été refaites ce jour-là. Les contrôles faits sur l’application installée depuis `47c1f4fe` sont dans [Mise en service du 29/11/2026](#mise-en-service-du-29112026-commit-47c1f4fe).

| Scénario | Résultat |
|----------|----------|
| Premier lancement Dock (webview) | Fenêtre : attente → galerie, photos visibles |
| Pas d’onglet Safari au lancement | OK |
| Fermeture fenêtre / Dock | Fenêtre masquée puis rouverte ; serveur conservé |
| Cmd+Q / menu **Quitter Facet** | App + serveur arrêtés (`launch-facet.sh stop`) |
| Bouton rouge fenêtre | Fenêtre masquée, serveur actif, Dock rouvre |
| Connexion galerie | OK (session Facet.app distincte du navigateur) |
| **Téléchargement d’une photo (fiche)** | Panneau Enregistrer ; fichier correct dans Téléchargements (ou chemin choisi) ; galerie intacte |

*Non couvert par les scripts CI ci-dessus : crash Auto Layout, fenêtre vide après orphelin — corrigés et confirmés manuellement.*

### Mise en service du 29/11/2026 (commit `47c1f4fe`)

Installation de `47c1f4fe` dans `/Applications/Facet.app` (`rebuild-deploy-mac.sh --skip-install` : venv et client déjà cohérents avec le code, rien n’a été réinstallé ni recompilé). Le commit embarqué dans `Info.plist` est `47c1f4fe`.

**Tests manuels effectués par l’utilisateur** (application installée, bibliothèque réelle) :

| Scénario | Résultat |
|----------|----------|
| Galerie après connexion | Les photos s’affichent |
| Téléchargement de trois photos | Fichiers enregistrés et ouvrables |
| Cmd+Q | L’application quitte |
| Relance depuis le Dock | L’application se relance |

**Contrôles automatisés et scriptés de la mise en service** (réalisés par l’agent, sans interface graphique) :

- Sauvegarde préalable `pre-launcher-20261129-164955` (`snapshot-install.sh`, dossier de sauvegardes hors dépôt ; son chemin personnel n’est pas reproduit ici) : `COMPLETE`, manifeste, `PRAGMA integrity_check` à `ok`, `user_version` 1, clé et configuration en mode 0600, bundle accepté par `restore-snapshot.sh --check-bundle`.
- Bundle installé : commit embarqué `47c1f4fe`, identifiant `ca.bolet777.facet.viewer`, scripts du lanceur identiques à ceux du dépôt, icône identique.
- Blocage du lancement pendant une bascule incomplète : le lanceur installé refuse de démarrer (code 1, ligne `start refused` dans le journal), essayé dans un clone, une racine et un port temporaires. Aucun journal de panne n’a été créé dans l’installation réelle.
- Serveur relancé avec la configuration existante : 403 sans clé d’accès, 200 avec ; un second `open` réutilise le même processus et le même serveur ; la sortie propre arrête l’application et son serveur et libère le port.
- `install.env`, la configuration et la clé d’accès sont inchangés (hash identique avant et après). Le schéma et `user_version` sont identiques à la sauvegarde.

Les tests manuels ci-dessus ne rejouent pas ces contrôles, et inversement : les scripts ne voient ni le rendu WKWebView ni les fichiers enregistrés.

**Écritures dans la base pendant cette mise en service.** L’intervention n’a pas été entièrement sans écriture. Après le démarrage du viewer, le fichier de la base différait de la sauvegarde sur 5 pages sur environ 242 000 (133 octets) : l’en-tête SQLite et la table `stats_cache`, un cache dérivé. Les clés `color_hue_buckets`, `color_temps`, `metric_ranges` et `pending_render_count` ont été réécrites dans la même seconde. Aucune photo, aucun schéma, aucune configuration et aucun mot de passe n’est concerné. L’appel précis qui a déclenché ces écritures n’est pas isolé : les appels de vérification faits à ce moment-là (statistiques, comptages, options de filtre) et le chargement de l’interface par l’application étaient simultanés. Le viewer ajoute aussi `-wal` et `-shm` à côté de la base pendant qu’il tourne.

**Contrôles futurs « sans modification de la bibliothèque ».** Ne pas appeler les routes qui écrivent dans `stats_cache`, même en simple lecture côté client :

| Route | Clé écrite |
|-------|------------|
| `GET /api/config` (appelée par l’interface à chaque démarrage) | `pending_render_count` |
| `GET /api/filter_options/colors` | `color_temps`, `color_hue_buckets` |
| `GET /api/filter_options/metric_ranges` | `metric_ranges` |
| `GET /api/updates/check` | `update_check` |
| Routes de scènes, de groupes de similarité et de couvertures d’albums intelligents | `scenes_*`, `similarity_groups_*`, clés de couverture |

Les contrôles qui ne doivent rien écrire se limitent à `GET /api/access` (403 sans clé), au code HTTP de `/` et à l’état du port ; ils n’ouvrent pas l’interface. Charger la galerie dans Facet.app ou un navigateur rafraîchit ces clés : le noter comme une écriture attendue, pas comme une anomalie. Pour prouver qu’une bibliothèque est inchangée, comparer les tables de données (`photos`, `faces`, `persons`, `user_preferences`) à la sauvegarde plutôt que la somme de contrôle du fichier, qui change dès que le viewer tourne.

### Lancement Dock du 30/11/2026

Le correctif fait deux choses. Le bundle construit reçoit une signature ad hoc scellée : sans elle, macOS traite l’application comme non signée et l’ouverture du volume de la bibliothèque ne revient pas. `applicationDidFinishLaunching` affiche la fenêtre d’attente, puis interroge le lanceur sur une file de fond. L’attente ne bloque plus le thread principal, ce qui laisse la boucle d’événements présenter une demande d’accès au dossier. Les erreurs de démarrage déjà affichées dans la fenêtre (`showError` : serveur arrêté, délai dépassé, clé illisible, URL introuvable) restent en place.

**Validation manuelle de l’utilisateur**, sur l’application installée qui contenait déjà ce correctif, avant son commit :

| Scénario | Résultat |
|----------|----------|
| Filtre digiKam | Le filtre fonctionne |
| Téléchargement | Le téléchargement fonctionne |
| Cmd+Q | L’application et son serveur quittent |
| Relance depuis le Dock | L’application se relance |

Ces quatre gestes ne sont pas rejoués par les scripts. Les scripts ne voient ni le filtre, ni le fichier téléchargé, ni le rendu de la fenêtre. Ils précèdent le commit : le bundle alors installé portait encore `FacetBuildCommit` `7e83c063` et l’arborescence « modifiée ».

**Validation manuelle de l’utilisateur sur le bundle installé**, le 30/11/2026, après installation de `2a047240b3fdc5cfc1fc403415e6134d39acbead` dans `/Applications/Facet.app` :

| Scénario | Résultat |
|----------|----------|
| Lancement depuis le Dock | L’application se lance |
| Filtre digiKam → `librairie-dk` → Architecture | 43 photos |
| Téléchargement d’une photo | Le téléchargement fonctionne |
| Cmd+Q, puis relance depuis le Dock | L’application quitte, puis se relance |

Cette passe porte sur le bundle dont le commit embarqué est `2a047240`. Elle est distincte de l’essai manuel ci-dessus, effectué avant le commit, et des contrôles automatisés ci-dessous, qui n’ouvrent ni cette fenêtre ni la bibliothèque réelle.

**Contrôles automatisés** (agent, bibliothèques et bundles temporaires, application installée non remplacée par ces scripts) :

```bash
bash installer/mac/verify-bundle-signature.sh
bash installer/mac/verify-access-webview.sh
bash installer/mac/verify-launcher-isolated.sh
```

`verify-bundle-signature.sh` construit un `Facet.app` hors de `/Applications` et de `~/Applications`, vérifie `codesign --verify --strict`, la signature ad hoc, les ressources scellées, l’icône, les scripts embarqués et le commit embarqué. Il vérifie aussi, dans la source, que `resolveUIMode()` n’est plus appelé sur le chemin synchrone du thread principal et que les messages d’erreur de démarrage sont encore présents. `verify-access-webview.sh` ouvre un bundle temporaire contre un serveur fictif : refus sans clé, galerie atteinte avec la clé. `verify-launcher-isolated.sh` exerce le lancement, l’échec visible (code de sortie non nul, pas de fichier de session), le refus d’arrêter un processus étranger et l’arrêt par SIGTERM du mode `app`, sur une base et un port temporaires. Aucun de ces scripts n’efface les autorisations macOS ni n’ouvre le catalogue digiKam.

Résultat de cette passe, avant le commit : `verify-bundle-signature.sh` 12 contrôles réussis, `verify-access-webview.sh` réussi (refus sans clé, galerie atteinte par `/api/access`, clé inchangée en mode 0600 et absente des journaux), `verify-launcher-isolated.sh` 13 contrôles réussis.

---

## Webview — checklist

À faire **manuellement** dans Facet.app. Ne pas lancer scan ni import massif sans décision explicite.

| # | Action | Critère de succès | Statut |
|---|--------|-------------------|--------|
| 1 | **Téléchargement d’une photo (fiche)** | Panneau Enregistrer → fichier non vide ; galerie inchangée | **Validé** |
| 1b | **Annuler le panneau Enregistrer** | Galerie utilisable ; pas d’écran « Facet n’a pas pu démarrer » | À faire |
| 2 | **Téléchargement sélection galerie** (2–3 JPEG) | Snack progression puis panneau(x) ; fichiers OK | À faire |
| 3 | **Export CSV stats** (menu exporter) | Panneau Enregistrer ; `.csv` non vide | À faire |
| 4 | **Lien externe** | Safari/navigateur par défaut ; webview inchangée | À faire |
| 5 | **`open_in_new` photo** (route interne) | Reste dans la webview | À faire |
| 6 | **Session** | JWT/cookies après fermeture fenêtre + rouvrir app | À faire |
| 7 | **Import JSON Lightroom** | `NSOpenPanel` → import | À faire |

### Procédures courtes (1b et 4)

**Annuler un téléchargement**

1. Fiche photo → **Télécharger**.
2. Dans le panneau macOS **Enregistrer le téléchargement**, cliquer **Annuler**.
3. Attendu : retour immédiat à la fiche ; aucun overlay d’erreur de démarrage.

**Lien externe (sans modifier la bibliothèque)**

1. Photo **avec lieu** → mode **édition** → icône **Modifier la position**.
2. Cliquer le lien **Photon** (ou bouton **Google Maps** / OSM avec `open_in_new`).
3. Attendu : navigateur système au premier plan ; fermer le dialogue **sans Enregistrer**.

**Petit export sans écriture bibliothèque (recommandé)**

1. Galerie : sélectionner **2 photos JPEG** (cases en haut à gauche).
2. Actions → **Télécharger** → confirmer.
3. Attendu : snack de progression puis panneau(x) Enregistrer ; galerie intacte.
4. *Alternative lecture seule :* **Statistiques** → onglet avec **Exporter en CSV** → panneau Enregistrer (fichier généré côté client, pas d’écriture sur les photos).

---

## Exports Facet.app vs navigateur

Il n’y a **pas** d’export ZIP navigateur dans le viewer actuel. Les sorties « fichier » pertinentes :

| Sortie | Mécanisme UI | Navigateur | Facet.app (webview) |
|--------|----------------|------------|---------------------|
| Photo / RAW (`/api/download`) | Fiche ou sélection | `fetch` + blob | **WKDownload** (iframe + `Content-Disposition`) |
| Recadrage social (`/api/photo/social_crop`) | Fiche | blob | **WKDownload** (idem) |
| Sélection multi | `DownloadProgressService` | blob par fichier | **≥2** : `facetBatchDownload` (1 dossier, progression native) ; **1** : WKDownload |
| CSV statistiques | `downloadCsv` → `downloadBlob` | blob | **Pont `facetSaveBlob`** → panneau Enregistrer |
| Manifeste Lightroom | Dialog export → POST JSON puis `downloadBlob` | blob | **Pont `facetSaveBlob`** |
| Export sidecars / portfolio | Dialog → écriture **sur disque** (chemins serveur) | identique | identique (hors périmètre « téléchargement ») |
| Album partagé (lien public) | `/api/shared/.../download` | blob ou URL | **WKDownload** si déclenché comme URL |

Règle : dans Facet.app, un clic ne doit **ni** remplacer la galerie par l’écran d’erreur de démarrage **ni** se terminer sans retour visible (panneau, alerte export, ou toast Angular existant).

Détection coquille : suffixe user-agent `FacetMacWebView` (défini dans `WKWebViewConfiguration.applicationNameForUserAgent`).

---

### Validation fermeture (après barre de menus)

1. Lancer Facet.app → galerie visible.
2. **Menus** : barre macOS → menu **Facet** → présence de **À propos de Facet** et **Quitter Facet** (⌘Q affiché).
3. Cliquer dans un **champ de recherche** de la galerie, puis **⌘Q** → l’app quitte ; `launch-facet.sh status` → inactif.
4. Relancer → fermer avec le **bouton rouge** → Dock : l’icône reste active ; clic Dock → fenêtre revient ; `status` → encore actif.
5. **Quitter Facet** (menu) → `status` → inactif ; pas de `viewer.py` orphelin pour cette bibliothèque.

---

## Régressions rapides après changement code

Cette séquence **remplace** l’application installée. La faire seulement après les tests du tableau ci-dessus. Ordre complet : [UPDATING.md](UPDATING.md).

1. `bash rebuild-deploy-mac.sh` (depuis la racine : `install.sh` reconstruit le client, puis le bundle remplace `/Applications/Facet.app`). `--skip-client` seulement si `client/dist` est déjà celui de ce code.
2. Contrôle manuel : Dock, galerie, un téléchargement, Cmd+Q, puis `launch-facet.sh status` inactif. `verify-launcher-webview.sh` arrête aussi le viewer configuré : ne pas le lancer en plus si l’app doit rester ouverte.

### Lot (≥2 photos) — corrélation crash / journal

Build diagnostic (stderr + symboles `-g`, dSYM dans `Facet.app/Contents/Facet.dSYM` du bundle construit) :

```bash
FACET_DIAG_BATCH=1 bash installer/mac/build-facet-app.sh /tmp/Facet-diag/Facet.app
log stream --predicate 'subsystem == "ca.bolet777.facet.viewer" AND category == "BatchDownload"'
```

Jalons attendus : `jsMessage` → `parseOK` → `dirPrompt` → `dirChosen` → `batchModeOn` → `progressShow` → `itemBegin` → `iframeJS` → `waitDownload` → `downloadDest` → `downloadFinish` → `itemDone` → … → `summary`.

Progression lot par défaut : **titre de fenêtre** (`FACET_BATCH_PROGRESS=windowTitle`, ou `overlay` / `none`).

Repro contrôlée (même pont JS + WKDownload, sans bibliothèque) :

```bash
FACET_DIAG_BATCH=1 bash installer/mac/build-facet-app.sh /tmp/Facet-diag/Facet.app
FACET_APP=/tmp/Facet-diag/Facet.app bash installer/mac/run-batch-repro.sh
```

Sortie attendue : `RESULTAT: 3 fichiers OK` et jalons jusqu’à `summary saved=3`.