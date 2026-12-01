# Mettre à jour Facet sans perdre la bibliothèque macOS

Données (`data/`, `config/`, `install.env`, `data/access.key`) vivent **hors** du clone git. Le code vit dans `FACET_CODE`. Le client servi est `client/dist` (non versionné). Le bundle `/Applications/Facet.app` embarque les scripts du lanceur figés au moment du build, puis lance `viewer.py` **dans le clone**.

Toutes les commandes ci-dessous partent de la racine du clone. Un test client est un sous-processus : il ne laisse pas le shell dans `client/`.

Branche produit : `master`. Ne pas pousser vers `upstream`. Ne pousser `origin/master` qu’après les tests isolés et un contrôle manuel de la galerie.

Retour arrière : [ROLLBACK.md](ROLLBACK.md). Restaurer seulement le `.app` ne suffit pas.

## Commande unique

```bash
bash update-facet-mac.sh
```

Depuis n’importe quel dossier. La configuration est celle du lanceur : `~/.config/facet/install.env`, puis la bibliothèque. `FACET_CODE` et `FACET_INSTALL_ROOT` n’ont pas à être exportés. Le code lu doit être le clone qui contient la commande, sur `master`, avec les remotes `origin` et `upstream`.

Cette commande **récupère `upstream/master` et l’intègre au fork**. Elle ne remplace pas `master` par l’amont, ne fait pas `reset --hard`, et ne pousse ni vers `origin` ni vers `upstream`. `git push origin master` reste une action séparée, après le contrôle manuel de la galerie.

`bash rebuild-deploy-mac.sh` est l’autre commande : elle reconstruit et réinstalle **le code déjà présent** dans le clone. Elle ne fait ni `git fetch`, ni fusion, ni push.

Parcours de `update-facet-mac.sh` :

1. Dépôt, branche `master`, remotes, outils, configuration, et absence d’une bascule déjà en cours.
2. Verrou `<git>/facet-orch.lock.d`. Une seconde invocation s’arrête.
3. `git fetch upstream master` sans déplacer HEAD. Si l’amont est déjà dans `master` : message « Rien à intégrer », Facet reste lancé, aucune sauvegarde, aucune fusion.
4. `snapshot-install.sh`, puis contrôle de `COMPLETE`, du SHA, du bundle copié et de `PRAGMA integrity_check`. Les secrets ne sont pas affichés.
5. `prepare-update.sh` dans un worktree hors du clone : fusion, vérification isolée, construction du client si `client/` ou `i18n/` change.
6. Compilation Swift du résultat dans un dossier temporaire, avant d’arrêter Facet, lorsque `build-facet-app.sh` est dans ce résultat. Ni pytest ni `ng test`.
7. Arrêt de l’application dont l’exécutable est ce bundle, `switch-update.sh --hold`, puis `rebuild-deploy-mac.sh --dest /Applications/Facet.app --skip-client --keep-previous`. `--skip-install` seulement si les fichiers de dépendances Python n’ont pas changé. `sudo` seulement pour déplacer un bundle dans un parent non inscriptible.
8. Contrôle : HEAD, `client/dist` et `FacetBuildCommit` sont le même commit. Puis relance par le lanceur du clone. `/health` répond 403 sans la clé et 200 avec ; la clé n’est pas affichée. `--release` retire le journal, l’ancien bundle est supprimé, et `/Applications/Facet.app` est ouvert.
9. Bilan : versions, sauvegarde, tests, résultat, contrôles encore manuels.

| Situation | Code |
|-----------|------|
| Rien à intégrer, ou mise à jour terminée | 0 |
| Refus ou échec | 1 |
| Modifications locales | 2 |
| Conflit, worktree conservé | 3 |
| `db/schema.py` a changé, décision demandée avant la bascule | 4 |

Reprise, avec les mêmes `--code`, `--root` et `--bundle` que le bilan :

```bash
bash update-facet-mac.sh --continue                 # conflit résolu (git add dans le worktree)
bash update-facet-mac.sh --abort                    # abandonne la préparation ; garde la sauvegarde
bash update-facet-mac.sh --resume                   # reprend après une interruption
bash update-facet-mac.sh --rollback                 # annule une bascule encore tenue ; ne relance pas
bash update-facet-mac.sh --acknowledge-migration    # accepte de basculer un schéma, sans migrer ni démarrer
```

Limites de cette commande :

- Le venv n’est pas dans la transaction. S’il a changé, `install.sh` ne tourne qu’après la bascule, dans l’installation en service. Revenir au code précédent ne restaure pas les paquets. Le gel pip de la sauvegarde n’est pas une restauration vérifiée, et seulement quand le Python configuré est le venv du clone.
- Aucune migration automatique. Un changement de `db/schema.py` arrête avant la bascule : le démarrage du viewer appelle `init_database`. `--acknowledge-migration` bascule le code et le bundle, ne lance pas `database.py`, ne démarre pas Facet, et **garde le journal** pour que le lanceur refuse ce démarrage. L’ancien bundle est conservé. Après une migration lancée à la main, `switch-update.sh --release` retire le journal. Avant ça, `--rollback` revient au code, au client et au bundle précédents.
- Pas de déploiement dans `~/Applications`, et pas de `--migrate` automatique si les deux emplacements existent.
- Pas de push.
- Deux `switch-update.sh` lancés directement ne sont toujours pas verrouillés entre eux.
- La construction Swift a lieu deux fois : une fois avant l’arrêt, une fois dans `rebuild-deploy-mac.sh` pour graver le commit basculé dans le bundle.
- `restore-snapshot.sh` écrit dans un dossier vide. Il ne remplace ni `/Applications` ni une bibliothèque déjà remplie.
- Le contrôle de la galerie reste manuel.

Les sections suivantes décrivent les scripts que cette commande appelle. On ne les enchaîne à la main que pour reprendre un cas qu’elle a laissé en suspens.

## Sauvegarde avant une mise à jour

Depuis la racine du clone, avec le dossier bibliothèque explicite. Le script ne lit pas `~/.config/facet` et n’écrit rien dans le clone :

```bash
bash installer/mac/snapshot-install.sh --root "$FACET_INSTALL_ROOT" --dest "$HOME/.local/share/facet/snapshots/$(date +%Y%m%d%H%M%S)" --bundle /Applications/Facet.app
```

Cela enregistre ensemble le SHA commité, une archive de cet arbre, la base via l’API de sauvegarde SQLite, `install.env`, la configuration, la clé d’accès (mode `0600`, non affichée), le client compilé s’il est là, et le bundle passé en argument. La copie de la base ouvre sa propre connexion : elle ne reprend pas celle qui tient une transaction, cas qui bloquait sans limite. Si la copie n’avance plus, le script s’arrête et `--dest` n’est pas créé. Le dossier publié contient `COMPLETE`. Sans ce fichier, `restore-snapshot.sh` refuse la sauvegarde et n’écrit rien. Le venv n’est pas copié. `MANIFEST.txt` et `CLASSES.txt` dans la destination séparent ce qui est restaurable tel quel, ce qui doit être reconstruit, et ce qui n’est pas garanti après une migration de base. Vérification sans bibliothèque réelle : `bash installer/mac/verify-snapshot.sh`. La restauration qui garde la protection est `restore-snapshot.sh` : elle refuse le bundle `60f79c22`, qui ne transmet pas la clé, et écrit la base au `DB_PATH` que le lanceur résout dans l'`install.env` restauré, jamais ailleurs ([ROLLBACK.md](ROLLBACK.md#où-la-restauration-écrit-la-base)). `bash installer/mac/verify-restore-access.sh` et `bash installer/mac/verify-access-webview.sh` couvrent ce refus et une galerie de test, sans l’application installée.

## Préparer pendant que l’application tourne

Le viewer lit `viewer.py` et `client/dist` dans `FACET_CODE`. On ne fusionne pas dans ce dossier tant que cette instance tourne.

S’il y a des modifications locales, les conserver (commit sur une branche, ou les laisser en place). `prepare-update.sh` et `switch-update.sh` s’arrêtent sans rien extraire ni fusionner. Ils ne lancent pas `git reset`, `git checkout --` ni `git clean`.

La récupération des références distantes ne change pas les fichiers servis. La préparation crée un worktree détaché **au HEAD actuel du fork** (`FACET_CODE`, avec l'intégration macOS) et y fusionne l'amont (`upstream/master` par défaut). Le résultat est donc un descendant du commit servi : il contient l'intégration du fork et les changements amont, et `switch-update.sh` peut l'avancer en fast-forward. Ce n'est pas un checkout de `upstream/master`, qui n'a pas notre intégration et dont l'historique diverge.

Le worktree reçoit ensuite la vérification (`verify-launcher-config.sh` du résultat, puis `verify-update-gates.sh` s'il existe : ruff et tests ciblés des raccordements du fork, avec le Python du clone servi transmis par `FACET_GATE_PYTHON` ; ou `--verify-cmd`) et la construction du client si `client/` ou `i18n/` diffère du commit servi. `master` n'est pas déplacé, rien n'est poussé, ni vers `upstream` ni vers `origin`.

| Situation | Résultat | Code |
|-----------|----------|------|
| L'amont est déjà dans le clone servi | « Rien à intégrer », aucun worktree | 0 |
| Fusion propre, vérification et construction réussies | worktree + reçu `<dest>.ready` | 0 |
| Échec de vérification ou de construction (fusion propre) | worktree effacé, aucun reçu, donc aucune bascule | 1 |
| Historiques sans ancêtre commun | refusé, rien n'est laissé | 1 |
| Conflit de fusion | **worktree conservé, fusion en cours**, `<dest>.pending`, aucun reçu | 3 |
| Modifications locales dans le clone servi | rien n'est extrait | 2 |

`--dest` ne doit pas exister. Après une bascule réussie, il n'est plus là non plus.

### En cas de conflit

Le clone servi n'a pas changé et son viewer tourne toujours. Le script liste les fichiers en conflit. Résolvez-les dans le worktree (`cd <dest>`, éditer, `git add`), puis :

```bash
bash installer/mac/prepare-update.sh --code "$FACET_CODE" --dest "$HOME/.local/share/facet/update-worktree" --continue
```

`--continue` refuse tant qu'un fichier reste en conflit (il le nomme et ne touche à rien), conclut la fusion, relance la vérification et la construction, puis écrit le reçu. Si cette vérification échoue après une résolution manuelle, le worktree et votre résolution **restent** : corrigez et relancez `--continue`. Seul `--abort` efface un worktree en conflit ou résolu à la main :

```bash
bash installer/mac/prepare-update.sh --code "$FACET_CODE" --dest "$HOME/.local/share/facet/update-worktree" --abort
```

Si le clone servi a avancé entre-temps, `--continue` refuse : recommencez avec `--abort`, puis une nouvelle préparation.

Limite : une préparation en conflit ne sert à rien tant qu'elle n'est pas résolue. Elle n'est pas auto-résolue, et aucune stratégie `-X ours/theirs` n'est appliquée. La fusion a besoin d'une identité git (`user.name`, `user.email`) ; sans elle elle échoue sans conflit et le worktree est effacé.

Pas de rebase de `master` déjà publié. Pas de `git pull upstream`. Pas de `git push` à cette étape. `installer/mac` et `merge/upstream-v131` sont des références historiques. Ne pas y commiter.

```bash
bash installer/mac/prepare-update.sh \
  --code "$FACET_CODE" \
  --dest "$HOME/.local/share/facet/update-worktree"
```

## Basculer ensuite

```bash
bash installer/mac/switch-update.sh \
  --code "$FACET_CODE" \
  --prepared "$HOME/.local/share/facet/update-worktree" \
  --root "$FACET_INSTALL_ROOT"
```

Cette commande arrête seulement le viewer dont le port, le répertoire de travail, `DB_PATH` et `FACET_CONFIG` sont ceux de ce `--root`. Un autre processus sur le port, un historique qui n’est pas un descendant, ou des modifications locales : elle s’arrête sans fusion et sans tuer ce processus. Elle ne lit pas `~/.config/facet`. Elle ne relance jamais l’application.

### Ce que la bascule fait, dans l’ordre

Le code (git) et le client (`client/dist`, hors git) ne peuvent pas changer en une seule opération. La bascule est donc une transaction avec un journal dans `<.git>/facet-update/` :

1. **Avant tout arrêt** : le client construit dans la préparation est copié en zone de transit (même volume que `client/`, pour que la suite soit des renommages), puis comparé octet pour octet. Une copie qui échoue ou qui diffère annule la bascule : le viewer n’a pas été arrêté, rien n’a changé, la zone de transit est effacée.
2. Le journal est écrit (anciens et nouveaux commits, empreintes de l’ancien et du nouveau client), puis le viewer identifié s’arrête.
3. Fast-forward du code.
4. L’ancien `client/dist` est mis de côté (renommage), le nouveau prend sa place (renommage).
5. Validation : le commit est le nouveau, `client/dist` a l’empreinte du client préparé et son `index.html`. Sans `--hold`, le worktree, le reçu, l’ancien client et le journal sont alors supprimés. `--hold` s’arrête là et les conserve ; `--release` les retire, `--rollback` revient à l’ancienne version. `--check-consistent` ne fait que lire.

Chaque étape se déduit de l’état réel (HEAD, dossiers de transit), pas du seul journal, donc une reprise fonctionne aussi après un `kill -9`.

### Si la bascule s’interrompt

Après l’étape 2, le journal reste jusqu’à la fin. Le script affiche l’état et deux commandes :

```bash
bash installer/mac/switch-update.sh --code "$FACET_CODE" --root "$FACET_INSTALL_ROOT" --resume     # nouvelle version
bash installer/mac/switch-update.sh --code "$FACET_CODE" --root "$FACET_INSTALL_ROOT" --rollback   # ancienne version
```

| Interruption | Code / client | `--resume` | `--rollback` |
|--------------|---------------|-----------|--------------|
| avant l’arrêt (copie ou vérification du client) | ancien / ancien, viewer encore actif, pas de journal | relancer la bascule | sans objet |
| après l’arrêt | ancien / ancien, viewer arrêté (aucune modification n’a eu lieu) | nouvelle version | efface le journal, ancienne version |
| après le fast-forward | **nouveau / ancien** | nouvelle version | ancienne version |
| entre les deux renommages | nouveau / **absent** | nouvelle version | ancienne version |
| avant la validation | nouveau / nouveau, non validé | valide et termine | ancienne version |
| pendant `--resume` ou `--rollback` | l’un des états ci-dessus | relançable | relançable (un `--resume` après un `--rollback` interrompu repart vers l’avant) |

Les deux commandes gardent vos modifications locales : l’annulation du code utilise `git reset --keep` (jamais `--hard`), qui refuse sans rien changer si une modification locale porte sur un fichier que la mise à jour a modifié. Le message dit alors de la mettre de côté, ou de terminer avec `--resume`. Si `HEAD` n’est ni l’ancien ni le nouveau commit (quelqu’un a commité entre-temps), les deux s’arrêtent sans rien changer et gardent le journal. `--rollback` conserve la préparation et son reçu : une nouvelle tentative reste possible. Il ne défait pas une migration de base : voir [ROLLBACK.md](ROLLBACK.md).

Tant que le journal existe, `launch-facet.sh run` et `app` refusent de démarrer. La seule exception est la sonde de `update-facet-mac.sh` : elle démarre le viewer le temps de le contrôler, et seulement lorsque le commit et le client sont déjà ceux du journal. **Cette garde est dans le lanceur du clone ; le bundle `Facet.app` embarque une copie figée.** Un bundle construit avant ce changement ne la contient pas : tant qu’il n’est pas reconstruit (`bash rebuild-deploy-mac.sh`), ouvrir l’application pendant une bascule interrompue peut servir code et client de versions différentes. Ne l’ouvrez pas avant `--resume` ou `--rollback`.

Limites : pas de verrou entre deux `switch-update.sh` lancés en même temps. `update-facet-mac.sh` a le sien, et il tient le journal (`--hold`) jusqu’au contrôle du bundle. Le venv n’est pas dans la transaction (`bash install.sh` ensuite si les dépendances changent). Sans `--hold`, une bascule réussie supprime l’ancien client : revenir en arrière passe alors par une sauvegarde de [ROLLBACK.md](ROLLBACK.md). Avec `--hold`, `--rollback` reste possible tant que `--release` n’a pas retiré le journal. Les renommages ne sont pas synchronisés sur disque (`fsync`) : une coupure de courant pendant la bascule n’est pas couverte par les tests, seulement l’arrêt du processus.

## Tests qui ne remplacent pas l’application installée

Ils ne font pas `pkill` sur Facet et n’écrivent pas dans `/Applications`.

| Commande | Effet |
|----------|--------|
| `bash installer/mac/verify-launcher-config.sh` | Chemins et clé d’accès, base temporaire. Aucun viewer. |
| `FACET_GATE_PYTHON=venv/bin/python bash installer/mac/verify-update-gates.sh` | ruff et tests ciblés (digiKam, relink, export viewer, réécriture des chemins, schéma, routes, verrou CLI) sur bases temporaires. Ne remplace pas la CI complète du SHA de fusion. |
| `bash installer/mac/verify-snapshot.sh` | Sauvegarde d’une bibliothèque fictive, base SQLite incluse. |
| `bash installer/mac/verify-restore-access.sh` | Restauration fictive. Refuse un bundle qui n’ouvre pas la protection. |
| `bash installer/mac/verify-restore-path.sh` | Restaurations fictives : base au chemin configuré (nom par défaut, `librairies_scores.db`, espaces, chemins absolus, hors racine), refus sans écrasement, puis instance temporaire démarrée par le vrai lanceur sur la base restaurée, clé d’accès comprise. |
| `bash installer/mac/verify-access-webview.sh` | Galerie de test dans une WKWebView temporaire. Fenêtre de test, pas l’app installée. |
| `bash installer/mac/verify-update-integration.sh` | Dépôts fork et amont temporaires : fusion indépendante, conflit récupérable, échec de vérification ou de construction, historiques sans ancêtre commun, bascule du résultat en fast-forward. Ne vise pas le port 5001. |
| `bash installer/mac/verify-update-guard.sh` | Clone et viewer temporaires : modifications locales, échec de construction, bascule. Ne vise pas le port 5001. |
| `bash installer/mac/verify-update-recovery.sh` | Clones et viewers temporaires (une trentaine, ~2 min) : échec ou arrêt brutal à chaque étape de la bascule et de sa reprise, vérification du commit, de l’empreinte de `client/dist` et du serveur, puis `--resume` ou `--rollback`. Le `npm` de ce test est un remplaçant. Un argument (`base`, `after-merge`, `mid-swap`, `before-validate`, `recover`, `local`) n’en lance qu’un groupe ; la CI les lance en parallèle, chaque appel du lanceur coûtant plusieurs secondes sur un runner. |
| `bash installer/mac/verify-update-orchestrator.sh` | `update-facet-mac.sh` sur des dépôts, bibliothèques et bundles temporaires : rien à intégrer, fusion qui garde un ajout du fork, conflit puis reprise ou abandon, sauvegarde ou vérification en échec, deux invocations, bascule et installation en échec, dépendances et schéma, reprise après arrêt. Ne vise pas le port 5001 ni `/Applications`. |
| `(cd client && npx ng test --watch=false --include='src/app/shared/utils/download.spec.ts')` | Tests Angular de téléchargement. Compile les sources. Ne produit pas le `dist` servi par l’app. |
| `bash installer/mac/verify-webview-repro.sh` | Lots, annulation, fichier unique et CSV dans un bundle temporaire (autre identifiant). Fenêtres de test, pas l’app installée. |
| `bash installer/mac/verify-launcher-isolated.sh` | Lanceur sur une base `/tmp` et le port 58997, avec le venv du clone. Ne vise pas le port de la bibliothèque. Un second `viewer.py` démarre le temps du test. |

Le test client n’a pas besoin d’un `ng build` préalable. `verify-webview-repro.sh` a besoin de `swiftc` et construit son propre bundle. Il ne dépend pas de `client/dist`.

## Opérations qui arrêtent ou remplacent l’application

À lancer seulement après les tests isolés, quand il faut vraiment mettre à jour l’app en service.

| Commande | Effet |
|----------|--------|
| `bash installer/mac/verify-launcher.sh` | `stop` puis relance le viewer **de la bibliothèque configurée**. |
| `bash installer/mac/verify-launcher-webview.sh` | Même chose, mode webview. |
| `bash installer/mac/verify-launcher-library.sh` | Lit le nombre de photos de la base configurée. Ne la modifie pas, mais ce n’est pas un test isolé. |
| `bash update-facet-mac.sh` | Récupère `upstream/master`, l’intègre au fork, quitte Facet et remplace `/Applications/Facet.app`. Aucun push. Ne pas la lancer pour un essai : le test isolé est `verify-update-orchestrator.sh`. |
| `bash rebuild-deploy-mac.sh` | Reconstruit le code local déjà présent, quitte Facet.app, lance `install.sh`, remplace `/Applications/Facet.app`. Aucun `git fetch`, aucune fusion, aucun push. |
| `bash installer/mac/launch-facet.sh stop` | Arrête le viewer géré de la bibliothèque configurée. |
| `bash installer/mac/switch-update.sh --root …` | Arrête le viewer de ce `--root` seulement, puis fast-forward. |

`rebuild-deploy-mac.sh` depuis la racine du clone :

```bash
bash rebuild-deploy-mac.sh
```

`--skip-client` ne reconstruit pas Angular. Ne l’utiliser que si `client/` n’a pas changé **et** que `client/dist/client/browser/index.html` correspond déjà à ce code. Sinon le viewer sert un client périmé. Un changement de `client/` ou de `i18n/` demande le parcours complet (`install.sh` reconstruit le client). `--skip-install` ne lance pas `install.sh` du tout : le venv et le `dist` déjà présents sont réutilisés. Les deux options quittent quand même l’application avant de remplacer le bundle.

Reconstruction manuelle du client, toujours depuis la racine, sans rester dans `client/` :

```bash
(cd client && npm ci && npm run build)
```

`npm run build` écrit le `dist` que le viewer sert. Ce n’est pas la même commande que `ng test`.

Dépendances Python ou verrous modifiés : `bash install.sh` depuis la racine, pas depuis `client/`.

Migration annoncée dans le CHANGELOG : `venv/bin/python database.py` sur **votre** `DB_PATH`, après lecture du journal. Ne pas la lancer « pour tester » un retour arrière.

## Après validation seulement

Contrôle manuel : la galerie s’ouvre dans Facet.app. Les tests automatisés ne couvrent pas ce rendu.

```bash
git push origin master
```

Ne pas pousser vers `upstream`, et ne pas ouvrir de pull request vers `ncoevoet/facet` depuis cette routine. Ce push ne réécrit pas l’historique. Le workflow Windows d’installation, groupé par branche, annule l’exécution encore en cours du commit précédent : attendre son résultat avant de pousser si ce résultat compte.

## Quand un merge seul ne suffit pas

| Signal | Action, depuis la racine |
|--------|--------------------------|
| `requirements*.txt` / lockfiles | `bash install.sh` |
| `client/` ou `i18n/` | `prepare-update.sh` construit le client dans le worktree. `switch-update.sh` le copie après le fast-forward. |
| `installer/mac/` | `bash rebuild-deploy-mac.sh` après la bascule (le bundle embarque ces scripts et quitte l’app installée) |
| Migration `database.py` dans le CHANGELOG | `venv/bin/python database.py` sur votre `DB_PATH` |
| Conflit sur `scoring_config.json` dans le clone | Ignorer ce fichier du clone : la config utilisée est dans `FACET_INSTALL_ROOT/config/` |

Les chemins personnels restent dans `install.env`, non versionné.
