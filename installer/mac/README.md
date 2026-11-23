# Facet — lanceur macOS

Coquille Dock pour le viewer : le **code** et le **venv** restent dans le clone git ; **data/config** dans le dossier bibliothèque (`install.env`).

Calqué sur [`installer/` Windows](../Facet-Env.ps1). Mises à jour code : [UPDATING.md](UPDATING.md).

## Première utilisation

1. Dossier bibliothèque (`data/`, `config/`, `logs/`).
2. `cp installer/mac/install.env.example …/Facet/install.env`
3. `~/.config/facet/install.env` avec `FACET_INSTALL_ROOT="/chemin/vers/Facet"`
4. `bash installer/mac/build-facet-app.sh` → `~/Applications/Facet.app` + `Quit Facet.command`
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

**Prise en charge** : si Facet a été lancé à la main avec les **mêmes** `DB_PATH` et `FACET_CONFIG`, le lanceur peut **adopter** le PID pour `status` / `stop`. Sinon : réutilisation de l’UI seulement si `/health` répond et l’identité matche.

## Arrêt

| Moyen | Effet |
|-------|--------|
| **Cmd+Q** sur Facet.app (session qui a démarré le serveur) | SIGTERM → arrêt géré du `viewer.py` enfant |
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

```bash
bash installer/mac/verify-launcher.sh
```

## Fichiers

| Fichier | Rôle |
|---------|------|
| `facet-env.sh` | `install.env` |
| `facet-process.sh` | Identité processus, état, stop |
| `launch-facet.sh` | Orchestration |
| `stop-facet.sh` | Raccourci stop |
| `build-facet-app.sh` | Construit les apps |
| `verify-launcher.sh` | Tests automatisés partiels |