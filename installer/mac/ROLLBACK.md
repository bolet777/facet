# Retour arrière de l’intégration macOS

Restaurer uniquement `/Applications/Facet.app` ne remet pas l’installation dans l’état précédent. L’application lance le clone (`FACET_CODE`) : `viewer.py`, le venv et `client/dist`. La bibliothèque (`install.env`, la base, `data/access.key`) est ailleurs. Ces morceaux ne sont pas dans le même fichier.

Ce document ne déclenche pas de retour arrière. Il décrit la sauvegarde historique déjà présente, et le mécanisme à utiliser avant une prochaine mise à jour. Aucune sauvegarde complète de l’installation en service n’a été produite par l’ajout de ce mécanisme.

## Sauvegarde à prendre avant la prochaine mise à jour

`bash installer/mac/snapshot-install.sh --root <bibliothèque> --dest <dossier nouveau>` écrit un dossier hors du clone. Le test `verify-snapshot.sh` ne l’exécute que sur une bibliothèque temporaire.

| Dans le dossier | Restauration |
|-----------------|--------------|
| `git/HEAD` et `git/code.tar` | Arbre commité exact. Le travail non commité n’y est pas. |
| `database/library.db` | Nom interne à la sauvegarde, quel que soit le nom de la base d'origine. Base au moment de la sauvegarde, via l’API SQLite (WAL inclus, transaction ouverte exclue). Connexion distincte de celle qui écrit. |
| `COMPLETE` | Présent seulement si la publication s’est terminée. Sans lui, la restauration est refusée et aucun dossier n’est écrit. |
| `config/` et `secrets/access.key` | Fichiers copiés, mode `0600`. Jamais affichés, jamais commités. |
| `client/dist` | Client compilé, s’il existait. |
| `bundle/` | Bundle copié, s’il a été passé. |
| `versions/pip-freeze.txt` | Recette. Le venv lui-même est à reconstruire avec `install.sh`. |

Une base sauvegardée après une migration ne redevient pas l’ancien schéma. Un code plus ancien que `user_version` (noté dans `database/meta.txt`) n’est pas garanti de l’ouvrir. Les photos écrites après la sauvegarde ne sont pas dans le fichier.

## Référence qui fonctionnait avant les commits du 29 novembre 2026

| Élément | Emplacement | Commit |
|---------|-------------|--------|
| Code | Branche locale `backup/functional-20261129-60f79c22` | `60f79c228e0a38f3e27fe617c7254c174119d7dd` |
| Même commit sur le fork | `origin/merge/upstream-v131` | le même SHA |
| Bundle | `~/.local/share/facet/app-backups/Facet.app.functional-20261129121022-60f79c22` | `FacetBuildCommit` = ce SHA, identifiant `ca.bolet777.facet.viewer` |
| Raccourci d’arrêt copié avec le bundle | `~/.local/share/facet/app-backups/Quit Facet.command.functional-20261129121022` | — |

`master` publié ensuite est `f7df6b5d`. Entre les deux : documentation, chemins du lanceur, traductions des alertes de téléchargement, clé d’accès locale, tests et CI. Aucun changement de schéma dans `db/` ni dans `database.py`.

La branche `installer/mac` (`5f047288`) est **plus ancienne** que cette référence. Elle est antérieure à la fusion v1.31. Ce n’est pas la cible d’un retour arrière de la bibliothèque actuelle.

Une autre copie, `Facet.app.retired-20261129115432-92002`, annonce la version `0.1.0` et n’a pas de `FacetBuildCommit`. Elle n’est pas la version validée. Ne pas l’utiliser comme restauration.

## Ce qui n’a pas été sauvegardé

- Le venv. `rebuild-deploy-mac.sh` relance `install.sh`, qui réinstalle les paquets du commit extrait. Aucune copie du venv d’avant ce déploiement n’a été gardée.
- `client/dist`. Il est ignoré par git (`dist/`) et a été réécrit par ce `install.sh`. L’ancien JavaScript compilé n’est pas récupérable.
- La base de photos. Aucune copie n’a été faite. Ne pas la remplacer, la déplacer ni lancer une migration pour « tester » ce document.
- L’ancien `install.env` octet pour octet. La ligne `DB_PATH` vers `data/librairies_scores.db` a été ajoutée. L’ancien lanceur utilisait déjà ce nom quand `DB_PATH` était absent. La ligne explicite reste valable pour l’ancien et le nouveau lanceur. Ne pas l’enlever pour revenir en arrière.
- `data/access.key`. Le nouveau lanceur l’a créée (mode `0600`). Elle n’est pas un mot de passe du viewer. Ne pas la supprimer, ne pas la journaliser, et ne pas désactiver `FACET_ACCESS_KEY` pour simplifier un retour.

## Parcours protégé

La mise à jour qui précède un retour suit [UPDATING.md](UPDATING.md) : préparation dans un worktree, puis bascule. On ne fusionne pas le clone servi par l’application encore ouverte.

Le retour recommandé garde la protection actuelle. `restore-snapshot.sh` refuse, avant d’écrire quoi que ce soit, un bundle qui ne transmet pas `FACET_ACCESS_KEY` ou qui ne fait pas ouvrir `/api/access`. Le bundle `60f79c22` est dans le premier cas : il ne lit pas `data/access.key` et ne définit pas la variable, donc le viewer laisserait la protection inactive. Ce n’est pas un secours. La clé sur disque resterait ignorée. Le script la laisse en place et s’arrête.

```bash
bash installer/mac/restore-snapshot.sh --check-bundle /chemin/vers/Facet.app
```

La commande quitte 0 seulement si ce bundle transmet la clé et ouvre `/api/access`. Elle ne copie pas l’application installée.

| Code | Bundle / lanceur | Client | Résultat |
|------|------------------|--------|----------|
| `master` actuel | bundle actuel | `client/dist` de ce code | Protégé. C’est le parcours normal. |
| `60f79c22` (la route `api/access_key.py` est déjà là) | bundle actuel, pas le bundle sauvegardé | client reconstruit depuis ce SHA, `(cd client && npm ci && npm run build)` depuis la racine | Protégé : le serveur a la route, la fenêtre actuelle pose le cookie. |
| n’importe quel code | bundle `60f79c22` | n’importe lequel | Refusé. La protection serait inactive. |
| code d’avant `api/access_key.py` (`5f047288`) | bundle actuel | n’importe lequel | Refusé. `/api/access` manquerait. La clé n’est pas retirée pour contourner ça. |

Le venv n’est pas dans le bundle. S’il est inutilisable, `bash install.sh` depuis la racine du commit choisi le reconstruit. `git checkout` ne restaure ni `dist/` ni le venv.

Ne pas exporter `FACET_ACCESS_KEY` dans le shell pour faire accepter un ancien script.

## Si une bascule s’interrompt avant la fin

Ce n’est pas une restauration de sauvegarde : le code et le client sont rétablis ensemble par `switch-update.sh --rollback` (ancienne version) ou `--resume` (nouvelle version). Le parcours, la table des états et les limites sont dans [UPDATING.md](UPDATING.md#si-la-bascule-sinterrompt). Un arrêt avant toute modification n’est qu’un arrêt : il n’éprouve pas un retour arrière. Les cas où le code ou le client avaient déjà changé sont ceux que `verify-update-recovery.sh` rejoue, sur des clones temporaires, dans les deux sens, après chaque étape.

Cette récupération ne remplace pas la sauvegarde ci-dessus : elle ne ramène ni le venv, ni la base, ni un `client/dist` d’une bascule déjà terminée (l’ancien client est supprimé à la validation).

## Où la restauration écrit la base

`restore-snapshot.sh` ne choisit pas le nom de la base. Il charge l'`install.env` restauré par `facet-env.sh`, comme le lanceur, et écrit la base à ce que le lanceur résout pour `DB_PATH` : `data/photo_scores.db` si la ligne manque, `data/librairies_scores.db` si l'ancien fichier le désigne, `data/my photos.db`, etc. Il refuse de prétendre avoir restauré une base que le lanceur ne lira pas.

| `DB_PATH` du fichier sauvegardé | Traitement |
|----------------------------------|------------|
| absent | `<root>/data/photo_scores.db` (défaut du lanceur) |
| sous l'ancienne racine (relatif à elle ou absolu) | même chemin sous la nouvelle racine |
| absolu, **hors** de l'ancienne racine | restauré sous `<root>/data/<nom>`, jamais au chemin d'origine. `install.env` reçoit une ligne finale `DB_PATH=…` qui l'emporte (l'ancienne ligne reste au-dessus, la dernière gagne) et le script l'annonce |
| relatif au répertoire courant | refus (code 5), rien n'est écrit |
| nom qui écraserait `data/access.key` ou `install.env`, ou même fichier que `FACET_CONFIG` | refus (code 5), rien n'est écrit |

`FACET_CONFIG` et `FACET_LOG_DIR` suivent la même règle (`<root>/config/<nom>`, `<root>/logs`), et `FACET_CODE` doit désigner `--code`. Aucune restauration n'écrit dans la bibliothèque d'origine, ni à un chemin absolu d'origine : `verify-restore-path.sh` compare octets et dates de la base source avant et après. La destination doit être absente ou vide. Si la copie échoue en route, le script retire ce qu'il a créé et seulement cela, parents créés compris.

Ce que le test prouve, avec des bibliothèques temporaires : pour chaque cas (nom par défaut, `library.db`, `librairies_scores.db`, chemins avec espaces, ancien chemin absolu, base hors racine, configuration et journaux hors racine), le **vrai lanceur** démarre une instance sur un port libre ; son fichier d'état et le processus reçoivent exactement la base restaurée, qui contient les lignes attendues, et le viewer reçoit la clé : 403 sans elle, 200 avec la clé restaurée. Le viewer du test est un remplaçant qui imite ce contrat, pas le vrai `viewer.py`. Limites : le port de l'`install.env` restauré est celui de la source. Une restauration à côté de l'original, tous deux lancés, entre en conflit de port tant qu'on ne change pas `FACET_PORT`. Un `DB_PATH` relatif n'est pas converti, il est refusé.

## Migrations de base

`60f79c22..master` ne change pas le schéma. Revenir à cette référence n’exige pas de réécrire la base, et un code de cette référence peut rouvrir la base qu’il ouvrait déjà.

En deçà, ce n’est plus vrai. La bibliothèque a été ouverte par le viewer v1.31. `db/maintenance.py` diffère entre `5f047288` et `60f79c22`. Rien ici ne prouve qu’un code plus ancien ouvre cette base. Ne pas lancer `database.py` pour annuler une migration : ce dépôt n’a pas de retour de schéma testé, et cette manœuvre n’a pas été essayée.

## Vérifications après une restauration réelle

À faire seulement le jour où une restauration est décidée. Les contrôler dans l’ordre :

1. `git rev-parse HEAD` égale le SHA visé. `bash installer/mac/restore-snapshot.sh --check-bundle` sur l’application qui va servir quitte 0. Le bundle `60f79c22` ne passe pas ce contrôle.
2. Le fichier de base configuré est toujours celui d’avant (même chemin, pas un fichier vide créé par un essai). Après une restauration, `DB_PATH` résolu par le lanceur est le fichier restauré (voir le tableau ci-dessus), pas `data/library.db` par défaut.
3. `data/access.key` est toujours là, mode `0600`. Ne pas l’afficher.
4. Santé HTTP, sans imprimer la clé. Sans cookie ni en-tête : 403. Avec `X-Facet-Access-Key` ou le cookie `facet_access` posé par `/api/access` : 200. Un 200 sans clé veut dire que le processus n’a pas reçu `FACET_ACCESS_KEY` : ne pas effacer la clé, arrêter ce processus et relancer avec un bundle qui transmet la clé.
5. Ouvrir la galerie dans l’app et confirmer qu’elle s’affiche. Le code HTTP ne suffit pas.
6. Journaux du lanceur : ils ne doivent pas contenir la clé. Les consulter sans les recopier ici s’ils peuvent contenir autre chose de privé.

Aucune de ces étapes n’a été exécutée comme restauration sur la bibliothèque en service.
