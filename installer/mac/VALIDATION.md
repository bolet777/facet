# Validation — lanceur macOS et Facet.app

## Référence fonctionnelle

| Élément | Valeur |
|---------|--------|
| **Commit** | `604aa785` (`installer/mac`) |
| **Périmètre** | Lancement Dock, `FACET_UI=webview`, attente serveur, galerie WKWebView, fermeture fenêtre, Cmd+Q, réouverture Dock, attach serveur déjà actif |
| **Corrections clés** | UI sur thread principal ; Auto Layout overlays ; `_facet_attach_and_wait` en réutilisation webview |

Les évolutions ultérieures partent de ce point. En cas de régression, comparer avec `git show 604aa785 -- installer/mac/`.

---

## Tests automatisés (sans interface graphique)

Ces scripts **ne remplacent pas** un essai dans Facet.app. Ils ne valident pas le rendu WKWebView ni les interactions galerie.

| Script | Couverture |
|--------|------------|
| `verify-launcher-isolated.sh` | Verrou, PID stale, volume, échec démarrage, concurrence — sandbox `/tmp` |
| `verify-launcher.sh` | Cycle run/stop, `DB_PATH` install, env pollué — **sans ouvrir le navigateur** (`FACET_LAUNCHER_NO_OPEN=1`) |
| `verify-launcher-webview.sh` | Modes `ui`/`url`, pas d’`open` système quand `FACET_UI=webview` |
| `verify-launcher-library.sh` | Optionnel : seuil photos sqlite sur **votre** `DB_PATH` |

Lancement typique :

```bash
bash installer/mac/verify-launcher-isolated.sh
bash installer/mac/verify-launcher-webview.sh
bash installer/mac/verify-launcher-library.sh 1000   # optionnel, bibliothèque locale
```

---

## Vérifications manuelles — validées (install. Cyril)

Date : après `604aa785`.

| Scénario | Résultat |
|----------|----------|
| Premier lancement Dock (webview) | Fenêtre : attente → galerie, photos visibles |
| Pas d’onglet Safari au lancement | OK |
| Fermeture fenêtre / Dock | Fenêtre masquée puis rouverte ; serveur conservé |
| Cmd+Q | App + serveur arrêtés |
| Connexion galerie | OK (session Facet.app distincte du navigateur) |

*Non couvert par les scripts CI ci-dessus : crash Auto Layout, fenêtre vide après orphelin — corrigés et confirmés manuellement.*

---

## Webview — validation restante (avant nouvelles fonctions)

À faire **manuellement** dans Facet.app. Ne pas lancer scan ni import massif sans décision explicite.

| # | Action | Critère de succès | Implémentation attendue |
|---|--------|-------------------|-------------------------|
| 1 | **Export / téléchargement d’une photo** | Fichier enregistré dans Téléchargements (ou dossier choisi) | JS : `getRaw` + `downloadBlob` — pas de `WKDownload` natif |
| 2 | **Export lot / sidecar** (si utilisé) | Progression snack puis fichier(s) | Idem blob ; surveiller gros fichiers |
| 3 | **Import JSON Lightroom** | Dialogue fichier → import sans erreur | Seul `<input type="file">` côté client ; `NSOpenPanel` côté app |
| 4 | **Lien externe** | S’ouvre dans Safari/Chrome, pas dans la webview | Photon/OSM, release notes, etc. |
| 5 | **`open_in_new` photo** (route interne `_blank`) | Reste dans la webview (même origine) | Délégué navigation |
| 6 | **Session** | Reconnexion conservée après fermeture fenêtre + rouvrir app | Cookies WebKit app |

Notes :

- **Scan par dossier** : chemins côté serveur / API ; pas de file picker web dédié dans l’UI actuelle.
- **MCP bridge WebSocket** : non inclus dans la checklist minimale ; à tester si vous activez MCP in-page.

---

## Régressions rapides après changement code

1. `bash installer/mac/build-facet-app.sh`
2. `bash installer/mac/verify-launcher-webview.sh`
3. Lancement Dock : attente → galerie → Cmd+Q → `launch-facet.sh status` → inactif