# Distribuer Facet.app à d’autres utilisateurs

Objectif : coquille **maintenable** dans un fork (`installer/mac`), réconciliable avec `upstream/master`, proposable en amont sans embarquer la bibliothèque ni le venv dans le `.app`.

État actuel : **usage personnel / contributeurs avancés** — pas encore un produit signé prêt à l’envoi.

---

## Ce qui existe déjà

| Brique | Statut |
|--------|--------|
| Scripts lanceur (`facet-env.sh`, `launch-facet.sh`, …) | Fonctionnels ; chemins via `install.env` |
| `build-facet-app.sh` | Compile Swift + copie scripts vers une destination explicite (temporaire) ; installation via `rebuild-deploy-mac.sh` → `/Applications/Facet.app` |
| `FACET_UI=browser\|webview` | Défaut `browser` ; webview validé sur install de référence |
| Tests bash | Voir [VALIDATION.md](VALIDATION.md) |
| Doc mise à jour | [UPDATING.md](UPDATING.md), [README.md](README.md) |

Référence fonctionnelle webview : commit **`604aa785`**.

---

## Étapes restantes (ordre suggéré)

### 1. Installation initiale (documentation + script optionnel)

- [ ] Guide **premier lancement** : clone Facet, `install.sh`, dossier bibliothèque, `install.env.example` → chemins utilisateur
- [ ] `~/.config/facet/install.env` avec seulement `FACET_INSTALL_ROOT`
- [ ] Vérification volume / `FACET_VOLUME_CHECK` documentée comme optionnelle
- [ ] (Optionnel) `installer/mac/bootstrap.sh` : vérifie `swiftc`, `FACET_CODE`, pointeur config — **sans** écrire de chemins Photos par défaut

### 2. Dépendances

| Dépendance | Qui l’installe | Notes |
|------------|----------------|-------|
| Python + venv dans `FACET_CODE` | `install.sh` | Inchangé par rapport au projet principal |
| Xcode CLT (`swiftc`) | Utilisateur | Requis pour **rebuild** l’app ; binaire précompilé possible plus tard |
| exiftool, modèles GPU | Doc Facet existante | Hors coquille |

- [ ] Mentionner dans README : distribuer soit **sources + build**, soit **.app précompilé** + scripts Resources alignés sur la version du commit

### 3. Configuration sans chemins personnels

- [ ] `install.env.example` reste le seul modèle versionné — aucun chemin `$HOME/…/Photos` dans le dépôt
- [ ] `facet-env.sh` : ignorer `DB_PATH` hérité du shell (déjà en place)
- [ ] Checklist contributeur : pas de `FACET_INSTALL_ROOT` en dur dans Swift/bash

### 4. Identité visuelle et version

- [x] **Icône** `Facet.png` → `build-facet-icons.sh` → `Facet.icns` (`CFBundleIconFile`)
- [ ] Aligner `CFBundleShortVersionString` / `CFBundleVersion` sur la version Facet ou date du lanceur
- [ ] (Optionnel) Afficher version dans titre fenêtre ou menu Aide

### 5. Signature et notarisation (distribution hors App Store)

- [ ] Compte **Developer ID Application**
- [ ] Signer le binaire : `codesign --deep --force --options runtime --sign "Developer ID Application: …" Facet.app`
- [ ] Entitlements minimaux : client réseau (localhost + liens externes ouverts dans le navigateur système) ; pas d’accès fichiers arbitraires si sandbox un jour
- [ ] **Notarisation** : `notarytool submit` + stapler
- [ ] Premier DMG ou zip notarisé : `.app` + `Quit Facet.command` (à côté de l'app, dans `/Applications`) + README une page

Sans signature Developer ID : Gatekeeper bloque ou avertit sur les machines tierces — acceptable seulement en interne. Le build local pose tout de même une signature ad hoc (`codesign --sign -`) : sans elle, le bundle n’est pas scellé, et le lancement depuis le Dock reste bloqué dans l’ouverture du volume de la bibliothèque.

### 6. Qualité avant proposition upstream

- [ ] [VALIDATION.md](VALIDATION.md) : checklist webview complétée sur au moins une biblio de test
- [ ] CI optionnelle : `verify-launcher-isolated.sh` sur runner macOS (sans biblio perso)
- [ ] PR amont : périmètre `installer/mac/` uniquement, pas de dépendance au fork bolet777
- [ ] Description : parité intentionnelle avec installeur Windows, pas de duplication de l’UI Angular

---

## Stratégie fork / upstream

```
upstream/master  ──merge──►  master (fork, branche produit)
       │                           │
       │                           ├── installer/mac/*  (coquille WKWebView)
       └── viewer.py, client/       └── FACET_CODE = clone utilisateur
```

Les branches `installer/mac` et `merge/upstream-v131` sont des références
antérieures. Les synchronisations futures se font sur `master`.

- **Ne pas** embarquer Angular ni le venv dans le `.app` : les mises à jour suivent [UPDATING.md](UPDATING.md).
- **Rebuilder** `Facet.app` quand `installer/mac/*.swift` ou scripts changent.
- Conserver `FACET_UI=browser` par défaut dans le dépôt ; webview documenté comme opt-in.
- Proposition upstream : petite surface (`installer/mac/`), tests bash, doc — pas les `install.env` utilisateur.

---

## Ce qui n’est pas requis pour une première distribution « amis / bêta »

- App Store / sandbox stricte
- Installateur PKG
- Mise à jour auto de l’app (Sparkle). Les early adopters techniques suivent [UPDATING.md](UPDATING.md) : préparation dans un worktree pendant que l’app tourne, bascule par fast-forward après arrêt du seul viewer concerné, puis `rebuild-deploy-mac.sh` si le bundle doit changer. Pas de fusion dans le clone encore servi, et pas de `git pull`.