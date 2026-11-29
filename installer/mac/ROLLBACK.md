# Retour arrière de l’intégration macOS

Restaurer uniquement `/Applications/Facet.app` ne remet pas l’installation dans l’état précédent. L’application lance le clone (`FACET_CODE`) : `viewer.py`, le venv et `client/dist`. La bibliothèque (`install.env`, la base, `data/access.key`) est ailleurs. Ces morceaux ne sont pas dans le même fichier.

Ce document ne déclenche pas de retour arrière. Il décrit la sauvegarde historique déjà présente, et le mécanisme à utiliser avant une prochaine mise à jour. Aucune sauvegarde complète de l’installation en service n’a été produite par l’ajout de ce mécanisme.

## Sauvegarde à prendre avant la prochaine mise à jour

`bash installer/mac/snapshot-install.sh --root <bibliothèque> --dest <dossier nouveau>` écrit un dossier hors du clone. Le test `verify-snapshot.sh` ne l’exécute que sur une bibliothèque temporaire.

| Dans le dossier | Restauration |
|-----------------|--------------|
| `git/HEAD` et `git/code.tar` | Arbre commité exact. Le travail non commité n’y est pas. |
| `database/library.db` | Base au moment de la sauvegarde, via l’API SQLite (WAL inclus, transaction ouverte exclue). |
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

## Quoi remettre ensemble

Le bundle sauvegardé embarque les scripts **sans** clé d’accès. Il ne lit pas `data/access.key` et ne définit pas `FACET_ACCESS_KEY`. Le viewer n’active le contrôle de `api/access_key.py` que si cette variable est présente. Avec ce bundle, le fichier de clé peut rester : il est ignoré, et la galerie n’a pas besoin du cookie `facet_access`.

Le bundle construit depuis `master` actuel passe la clé au viewer et ouvre une fois `/api/access`. Ce code existe déjà dans `60f79c22` (`api/access_key.py` vient de l’amont). L’ancien bundle ne l’utilise simplement pas.

| Problème | Remettre ensemble | Laisser |
|----------|-------------------|---------|
| Régression dans les commits après `60f79c22` | Code du clone à ce SHA **et** le bundle sauvegardé (les scripts sont dans le bundle). Reconstruire `client/dist` depuis ce SHA : `(cd client && npm ci && npm run build)` depuis la racine. | `install.env`, la base, `data/access.key` |
| Le `.app` seul est en cause, le clone actuel convient | Soit recopier le bundle sauvegardé, soit `bash rebuild-deploy-mac.sh` depuis le commit voulu. Un bundle ancien sur un clone récent **désactive** le contrôle d’accès (les scripts anciens ne passent pas la clé) sans casser la galerie. | La clé sur disque |
| `client/dist` incohérent avec le code | Rebuild du client depuis le commit réellement extrait. Le bundle sauvegardé ne contient pas Angular. | — |
| venv inutilisable | `bash install.sh` depuis la racine du commit extrait. Il n’y a pas de venv à recopier. | — |
| Code antérieur à `60f79c22` | Ne pas le faire sur cette base. Voir les migrations ci-dessous. | — |

Ne pas combiner le bundle **nouveau** avec un clone d’avant `api/access_key.py` (par exemple `5f047288`). Le bundle demanderait `/api/access`, route absente, et la fenêtre ne joindrait pas la galerie. Ne pas exporter `FACET_ACCESS_KEY` dans le shell pour « aider » un ancien script : un viewer ancien qui hériterait de la variable activerait le contrôle sans que la fenêtre sache poser le cookie.

`git checkout` du SHA, si l’arbre est propre, ne restaure ni `dist/` ni le venv ni le bundle. Après le checkout il faut encore le client construit et le bundle qui correspond.

## Migrations de base

`60f79c22..master` ne change pas le schéma. Revenir à cette référence n’exige pas de réécrire la base, et un code de cette référence peut rouvrir la base qu’il ouvrait déjà.

En deçà, ce n’est plus vrai. La bibliothèque a été ouverte par le viewer v1.31. `db/maintenance.py` diffère entre `5f047288` et `60f79c22`. Rien ici ne prouve qu’un code plus ancien ouvre cette base. Ne pas lancer `database.py` pour annuler une migration : ce dépôt n’a pas de retour de schéma testé, et cette manœuvre n’a pas été essayée.

## Vérifications après une restauration réelle

À faire seulement le jour où une restauration est décidée. Les contrôler dans l’ordre :

1. `git rev-parse HEAD` égale le SHA visé, et `plutil -extract FacetBuildCommit raw /Applications/Facet.app/Contents/Info.plist` égale le bundle que vous croyez lancer (le bundle sauvegardé : `60f79c22`).
2. Le fichier de base configuré est toujours celui d’avant (même chemin, pas un fichier vide créé par un essai).
3. `data/access.key` est toujours là, mode `0600`. Ne pas l’afficher.
4. Santé HTTP, sans imprimer la clé. Bundle **ancien** : `GET /health` répond 200 sans en-tête. Bundle **nouveau** : 403 sans clé, 200 avec `X-Facet-Access-Key`. Un 403 avec l’ancien bundle veut dire qu’un viewer lancé autrement a encore la variable : ne pas effacer la clé, arrêter ce viewer et relancer avec le bundle choisi.
5. Ouvrir la galerie dans l’app et confirmer qu’elle s’affiche. Le code HTTP ne suffit pas.
6. Journaux du lanceur : ils ne doivent pas contenir la clé. Les consulter sans les recopier ici s’ils peuvent contenir autre chose de privé.

Aucune de ces étapes n’a été exécutée comme restauration sur la bibliothèque en service.
