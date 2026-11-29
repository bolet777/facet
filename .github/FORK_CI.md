# CI du fork

Ce fichier décrit ce qui diffère de la CI officielle de `ncoevoet/facet`.
Il ne fait pas partie du produit. Lors d’une synchronisation avec
`upstream/master`, le garder et réappliquer uniquement le delta indiqué
plus bas sur `.github/workflows/ci.yml`.

## Deux parcours

| | Validation rapide | Validation complète |
|---|---|---|
| Fichier | `.github/workflows/ci-fast.yml` | `.github/workflows/ci.yml` |
| Déclencheur | push sur une branche autre que `master`, ou `workflow_dispatch` | push sur `master`, pull request vers `master`, ou `workflow_dispatch` |
| Rôle | Retour pendant les corrections | Suite générale, Linux et Windows |
| Statuts `Python Tests` et `Python Tests (Windows)` | Non émis | Émis, y compris quand une matrice est sautée |

La validation rapide n’est pas une validation complète. Son job de synthèse
l’écrit dans le résumé du run, et un succès de `ci-fast.yml` ne remplace pas
les statuts requis par les règles de branche de l’amont.

## Ce que la validation rapide exécute

- Le job Lint officiel, recopié : ruff, mypy, traductions, `keys.ts`,
  `ng lint`, les deux `tsc`, et les contrôles d’empaquetage du même job.
- La détection de périmètre de `ci.yml` (`scripts/ci_fast_select.py`,
  même liste d’autorisation : `client/`, `i18n/`, `docs/`, `.claude/`,
  README, `CHANGELOG`). Un diff limité à cette liste lance
  `pytest -m cross_file`, comme une pull request officielle.
- Sinon, une sélection de tests. Elle ne retient pas un fichier parce que
  son nom contient `digikam`. Un changement de schéma prend l’inventaire
  d’index, le registre de relink et l’export viewer. Un changement de
  filtre ou de provenance prend les tests qui appellent ces contrats,
  y compris `test_personal_star_filter.py` et `test_dump_filter_keys.py`,
  plus les specs Angular des filtres et le spec voisin du fichier touché.
  Un changement de `facet.py` prend les deux tests qui classent chaque drapeau
  CLI pour le verrou de bibliothèque, pas tout `test_scan.py`.
  Les modules importés par une grande partie de la suite
  (`db.schema`, `api.routers.gallery`, …) ne sélectionnent pas tous leurs
  importateurs.
- `npm run gen:api` quand le job Python tourne, comme le shard 1 officiel.
- Les caches `setup-python` / `setup-node` déjà utilisés par `ci.yml`.

Les chemins sans test ciblé sont listés dans le résumé. Ils ne sont pas
comptés comme couverts.

## Ce que la validation rapide ne fait pas

- Les quatre shards Linux de toute la suite, ni les quatre shards Windows.
- Playwright.
- Le dry-run des fichiers de lock.
- Un statut que les règles de branche pourraient confondre avec
  `Python Tests` ou `Python Tests (Windows)`.

## Annulation

- Sur une branche de travail, un nouveau push annule le run rapide précédent
  de cette branche (`concurrency`, `cancel-in-progress`).
- Le même push annule aussi les runs complets encore actifs de cette branche
  dont le SHA n’est plus le commit poussé.
- Un push sur `master` n’annule pas les autres pushes de `master`. Chaque
  commit destiné à `master` garde sa validation complète, pour la raison
  déjà écrite dans `ci.yml` : un groupe partagé peut laisser un commit sans CI.

## Lancer la suite complète avant de merger vers `master`

```bash
gh workflow run ci.yml --ref work/ma-branche
```

Le run émet `Python Tests` et `Python Tests (Windows)`. Un second lancement
sur la même branche annule le précédent. Merger ensuite vers `master` relance
la suite complète sur ce commit.

## Synchroniser avec l’amont

`ci.yml` amont ne contient pas `workflow_dispatch`, et son groupe de
concurrence ne connaît pas ce déclencheur. Après une fusion de
`upstream/master` :

1. Conserver `workflow_dispatch` sous `on:`.
2. Conserver le groupe de concurrence qui isole `workflow_dispatch` par
   branche, avec annulation, sans changer le groupe par SHA des pushes de
   `master`.
3. Conserver le commentaire qui pointe ici.
4. Si le job `lint` ou le job `changes` ont bougé en amont, reporter le même
   changement dans `ci-fast.yml` et dans `official_change_scope` /
   `ALLOWLIST` de `scripts/ci_fast_select.py`. Le test
   `tests/test_ci_fast_select.py` verrouille le périmètre cross-file et le
   fait que `api/routers/gallery.py` ne sélectionne pas tous ses importateurs.
5. Ne pas proposer `ci-fast.yml`, ce fichier, ni le sélecteur dans une pull
   request vers `ncoevoet/facet` : ils décrivent le fork.
