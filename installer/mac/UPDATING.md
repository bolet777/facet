# Mettre à jour Facet sans perdre la bibliothèque macOS

Données (`data/`, `config/`, `install.env`) vivent **hors** du clone git. Le code vit dans `FACET_CODE`.

## Routine (souvent suffisante)

```bash
cd "$FACET_CODE"
git checkout master
git fetch upstream
git merge upstream/master   # avance directe ; pas de rebase de master publié
```

Puis, **si** le dépôt a changé côté dépendances Python, client Angular ou
`installer/mac/` :

```bash
bash rebuild-deploy-mac.sh   # commande principale : install.sh + build temporaire
                             # vérifié + installation dans /Applications/Facet.app
                             # (--skip-client si seul le backend a bougé)
```

`build-facet-app.sh` seul ne déploie plus : il construit vers une destination
explicite (normalement temporaire) et refuse `/Applications`/`~/Applications`.

## Quand un `git pull` seul ne suffit pas

| Signal | Action |
|--------|--------|
| `requirements*.txt` / lockfiles modifiés | `bash install.sh` (recrée le venv si le script l’exige) |
| `client/` modifié | `cd client && npm ci && npm run build` ou `install.sh` complet |
| Migration `database.py` annoncée dans CHANGELOG | `venv/bin/python database.py` sur **votre** `DB_PATH` |
| Nouveau modèle / profil VRAM | rescan ou commandes doc |
| `installer/mac/` modifié | `bash rebuild-deploy-mac.sh` (réinstalle dans `/Applications/Facet.app`) |
| Conflit sur `scoring_config.json` dans le clone | **Ignorer** — votre config est dans `FACET_INSTALL_ROOT/config/` |

## Branche produit : `master`

`master` du fork contient l’amont (`upstream/master`) et l’intégration WKWebView
(`installer/mac/`). C’est la branche à mettre à jour et à publier.

`installer/mac` et `merge/upstream-v131` restent des références historiques.
Ne pas y reposer le travail courant, et ne pas les réécrire.

```bash
git checkout master
git fetch upstream
git merge upstream/master
# conflits les plus probables : client téléchargements, CHANGELOG.md
git push origin master
```

Conserver les chemins personnels uniquement dans `install.env` (non versionné).

## Vérifier après mise à jour

```bash
bash installer/mac/verify-launcher.sh
bash installer/mac/launch-facet.sh status
```

## Rollback code

```bash
git checkout <sha-connue>
bash install.sh   # si l’ancien commit l’exigeait
```

Le fichier de base n’est pas affecté par le rollback git. Le défaut d’un
nouveau dossier est `data/photo_scores.db`. Une base déjà créée sous un autre
nom, dont l’ancien défaut `librairies_scores.db`, reste en place tant que
`DB_PATH` est fixé dans `install.env`.