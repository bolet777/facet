#!/usr/bin/env bash
# Reconstruit et installe l'application macOS WKWebView de Facet (installer/mac),
# SANS toucher à l'autre application produite par macos/build-app.sh.
#
# Usage : bash rebuild-deploy-mac.sh [--dest PATH] [--open] [--migrate]
#                                    [--skip-client | --skip-install]
#                                    [--verify-launcher] [--keep-previous]
#
# Principe : install.sh (environnement Python + dépendances + client Angular)
# et installer/mac/build-facet-app.sh (application Swift, icône, ressources)
# construisent dans un emplacement temporaire ; le bundle n'est vérifié puis
# substitué à l'application installée qu'en cas de succès. L'ancienne
# application est conservée à côté pendant la substitution et restaurée si
# l'installation échoue. Aucun git pull/merge/push ni changement de branche :
# seul le code local courant est utilisé.
set -euo pipefail

# ---------------------------------------------------------------------------
# Chemins et options
# ---------------------------------------------------------------------------
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MAC_DIR="$REPO_ROOT/installer/mac"
BUNDLE_ID="ca.bolet777.facet.viewer"   # celui de build-facet-app.sh (WKWebView)
SYS_APP="/Applications/Facet.app"
USER_APP="$HOME/Applications/Facet.app"
# Emplacement historique, uniquement détecté pour la migration (jamais une
# destination implicite) :
LEGACY_QUIT="$HOME/Applications/Quit Facet.command"
# Sauvegardes récupérables des copies retirées, HORS dossiers Applications :
BACKUP_DIR="${FACET_APP_BACKUP_DIR:-$HOME/.local/share/facet/app-backups}"
MIGRATION_BACKUP=""

DEST="$SYS_APP"
OPEN_AFTER=0
MIGRATE=0
SKIP_INSTALL=0
SKIP_CLIENT=0
VERIFY_LAUNCHER=0
KEEP_PREVIOUS=0

usage() {
  cat <<'EOF'
Usage: bash rebuild-deploy-mac.sh [OPTIONS]

Reconstruit (install.sh + application Swift WKWebView) et installe Facet.app.
Aucune opération git : le code local courant est utilisé tel quel.

Options:
  --dest PATH        Destination du bundle (défaut: /Applications/Facet.app ;
                     toute autre destination doit être explicite, ex.
                     --dest /tmp/Facet-test/Facet.app)
  --open             Lance l'application installée à la fin
  --migrate          Après une installation réussie et vérifiée, retire
                     l'autre copie canonique (/Applications ou ~/Applications)
                     en la déplaçant vers une sauvegarde récupérable hors des
                     dossiers Applications ($FACET_APP_BACKUP_DIR, défaut
                     ~/.local/share/facet/app-backups), pour ne pas laisser
                     deux Facet.app ambigus. Sans --migrate, un terminal
                     interactif demande confirmation ; hors terminal, le
                     script s'arrête et explique la migration.
  --skip-client      Transmis à install.sh : garde le client Angular actuel
  --skip-install     Ne lance pas install.sh (venv et client supposés à jour) ;
                     réservé aux itérations rapides et aux tests du script
  --verify-launcher  Lance en plus installer/mac/verify-launcher-webview.sh.
                     Attention : ce test arrête puis redémarre le serveur géré
                     de la bibliothèque configurée (install.env), puis
                     l'arrête. Il est donc désactivé par défaut ; la
                     vérification structurelle du bundle, elle, est toujours
                     exécutée et ne touche ni la bibliothèque ni le serveur.
  --keep-previous    Après une installation vérifiée, ne supprime pas la copie
                     de l'application précédente. Affiche PREVIOUS_BUNDLE=<chemin>
                     pour qu'un appelant puisse la remettre en place.
  -h, --help         Affiche cette aide
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dest|--destination)
      [[ $# -ge 2 ]] || { echo "Erreur: --dest attend un chemin." >&2; exit 2; }
      DEST="$2"; shift 2 ;;
    --open)            OPEN_AFTER=1; shift ;;
    --migrate)         MIGRATE=1; shift ;;
    --skip-install)    SKIP_INSTALL=1; shift ;;
    --skip-client)     SKIP_CLIENT=1; shift ;;
    --verify-launcher) VERIFY_LAUNCHER=1; shift ;;
    --keep-previous)   KEEP_PREVIOUS=1; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "Erreur: option inconnue: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# `~` cité sur la ligne de commande arrive non expansé : l'étendre ici.
case "$DEST" in
  "~")   DEST="$HOME" ;;
  "~/"*) DEST="$HOME/${DEST#\~/}" ;;
esac
# Une destination relative est relative au dossier d'invocation, pas au dépôt.
case "$DEST" in
  /*) : ;;
  *)  DEST="$PWD/$DEST" ;;
esac
DEST="${DEST%/}"
# Le raccourci d'arrêt vit à côté de l'application installée (donc dans
# /Applications pour l'installation habituelle), jamais implicitement dans
# ~/Applications.
QUIT_CMD="$(dirname "$DEST")/Quit Facet.command"

# ---------------------------------------------------------------------------
# Messages, état global et nettoyage
# ---------------------------------------------------------------------------
step() { printf '\n==> %s\n' "$1"; }
info() { printf '    %s\n' "$1"; }
warn() { printf '    ! %s\n' "$1" >&2; }
die()  { printf '\nErreur: %s\n' "$1" >&2; exit 1; }

[[ "$DEST" == *.app ]] || die "la destination doit être un bundle .app : $DEST"
[[ "$DEST" != "/" && "$DEST" != "$HOME" && "$DEST" != "$REPO_ROOT" ]] \
  || die "destination refusée (trop large) : $DEST"

STAGE_ROOT=""        # dossier temporaire de construction (bundle stagé)
BACKUP_PATH=""       # ancienne application, conservée le temps de la substitution
QUIT_SAVED=""        # copie de sauvegarde de « Quit Facet.command »
QUIT_ATTEMPTED=0     # l'écriture du raccourci final a été tentée (rollback)
SUDO_DEST=0          # sudo requis pour écrire dans le parent de DEST
SUDO_OTHER=0         # sudo requis pour supprimer l'autre copie (--migrate)
SWAPPED=0            # le bundle stagé a été déplacé dans DEST

dest_parent() { dirname "$DEST"; }

# canonicalise PATH sans exiger qu'il existe : parent résolu + basename.
canon_path() {
  local p="$1" parent base
  parent="$(dirname "$p")"; base="$(basename "$p")"
  if [[ -d "$parent" ]]; then
    printf '%s/%s' "$(cd "$parent" && pwd -P)" "$base"
  else
    printf '%s/%s' "$parent" "$base"
  fi
}

run_priv() { # run_priv USE_SUDO cmd...
  local use_sudo="$1"; shift
  if [[ "$use_sudo" -eq 1 ]]; then sudo "$@"; else "$@"; fi
}

# « Quit Facet.command » vit à côté de l'application installée ($QUIT_CMD).
# build-facet-app.sh ne l'écrit plus ; on le sauvegarde avant de le réécrire
# (pour pouvoir le restaurer en cas de rollback) et on l'installe avec les
# mêmes droits que le bundle (sudo uniquement si le parent l'exige).
save_quit_cmd() {
  [[ -n "$STAGE_ROOT" ]] || return 0
  if [[ -e "$QUIT_CMD" || -L "$QUIT_CMD" ]]; then
    cp -p "$QUIT_CMD" "$STAGE_ROOT/quit-facet.saved" && QUIT_SAVED=1
  fi
}

restore_quit_cmd() {
  # Ne toucher au raccourci que si ce script a tenté de le réécrire :
  # un rollback antérieur à cette écriture doit laisser l'existant intact.
  [[ "$QUIT_ATTEMPTED" -eq 1 ]] || return 0
  if [[ -n "$QUIT_SAVED" && -f "$STAGE_ROOT/quit-facet.saved" ]]; then
    run_priv "$SUDO_DEST" install -m 755 "$STAGE_ROOT/quit-facet.saved" "$QUIT_CMD"
  else
    run_priv "$SUDO_DEST" rm -f "$QUIT_CMD"
  fi
}

write_final_quit_cmd() {
  local tmp="$STAGE_ROOT/quit-facet.new"
  cat >"$tmp" <<EOF
#!/bin/zsh
APP_RES="$DEST/Contents/Resources"
if [[ -x "\$APP_RES/stop-facet.sh" ]]; then
  exec "\$APP_RES/stop-facet.sh"
fi
exec "$MAC_DIR/stop-facet.sh"
EOF
  chmod +x "$tmp"
  run_priv "$SUDO_DEST" install -m 755 "$tmp" "$QUIT_CMD"
}

# Ancien raccourci personnel de ~/Applications : il pointait vers la copie
# retirée. Une fois la nouvelle installation validée (et l'ancienne copie
# partie), on le retire vers la même sauvegarde récupérable plutôt que de le
# laisser désigner un bundle absent. Jamais pour une destination temporaire.
retire_legacy_quit_cmd() {
  [[ "$DEST_IS_CANONICAL" -eq 1 ]] || return 0
  [[ "$LEGACY_QUIT" != "$QUIT_CMD" ]] || return 0
  [[ -e "$LEGACY_QUIT" || -L "$LEGACY_QUIT" ]] || return 0
  mkdir -p "$BACKUP_DIR" || { warn "Impossible de créer $BACKUP_DIR : ancien raccourci laissé dans $LEGACY_QUIT"; return 0; }
  local retired="$BACKUP_DIR/Quit Facet.command.retired-$(date +%Y%m%d%H%M%S)"
  if mv -- "$LEGACY_QUIT" "$retired"; then
    info "Ancien raccourci retiré : $LEGACY_QUIT → sauvegarde $retired (le raccourci actif est $QUIT_CMD)."
  else
    warn "Ancien raccourci non retiré : $LEGACY_QUIT (le raccourci actif est $QUIT_CMD)."
  fi
}

rollback_install() {
  # Restaure l'ancienne application si la substitution a commencé.
  if [[ "$SWAPPED" -eq 1 && -z "$BACKUP_PATH" ]]; then
    # Installation neuve sans prédécesseur : retirer le bundle fautif.
    if [[ -e "$DEST" || -L "$DEST" ]]; then
      run_priv "$SUDO_DEST" rm -rf -- "$DEST" || true
    fi
    SWAPPED=0
    restore_quit_cmd
    return 0
  fi
  if [[ -n "$BACKUP_PATH" && ( -e "$BACKUP_PATH" || -L "$BACKUP_PATH" ) ]]; then
    warn "Restauration de l'ancienne application vers $DEST"
    if [[ -e "$DEST" || -L "$DEST" ]]; then
      run_priv "$SUDO_DEST" rm -rf -- "$DEST" || true
    fi
    if run_priv "$SUDO_DEST" mv -- "$BACKUP_PATH" "$DEST"; then
      BACKUP_PATH=""
      SWAPPED=0
      info "Ancienne application restaurée : $DEST"
    else
      warn "Restauration automatique impossible ; l'ancienne application est conservée dans : $BACKUP_PATH"
    fi
    restore_quit_cmd
  fi
}

cleanup() {
  local rc=$?
  # Dernier recours : ne jamais laisser la destination vide alors que
  # l'ancienne application attend dans sa copie de secours.
  if [[ $rc -ne 0 && -n "$BACKUP_PATH" && ( -e "$BACKUP_PATH" || -L "$BACKUP_PATH" ) \
        && ! -e "$DEST" && ! -L "$DEST" ]]; then
    mv -- "$BACKUP_PATH" "$DEST" 2>/dev/null \
      || printf 'Ancienne application conservée dans : %s\n' "$BACKUP_PATH" >&2
  fi
  if [[ -n "$STAGE_ROOT" && -d "$STAGE_ROOT" ]]; then
    rm -rf -- "$STAGE_ROOT"
  fi
  exit "$rc"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Détection des installations Facet.app (WKWebView) déjà présentes
# ---------------------------------------------------------------------------
bundle_id_of() { # bundle_id_of APP -> identifiant ou rien
  local plist="$1/Contents/Info.plist"
  [[ -f "$plist" ]] || return 0
  /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || true
}

# Autre emplacement canonique que DEST, s'il contient NOTRE bundle.
OTHER_APP=""
OTHER_KIND=""
detect_other_install() {
  local sys_canon user_canon dest_canon candidate
  sys_canon="$(canon_path "$SYS_APP")"
  user_canon="$(canon_path "$USER_APP")"
  dest_canon="$(canon_path "$DEST")"
  for candidate in "$SYS_APP" "$USER_APP"; do
    [[ "$(canon_path "$candidate")" == "$dest_canon" ]] && continue
    [[ -e "$candidate" || -L "$candidate" ]] || continue
    if [[ "$(bundle_id_of "$candidate")" == "$BUNDLE_ID" ]]; then
      OTHER_APP="$candidate"
      if [[ "$(canon_path "$candidate")" == "$sys_canon" ]]; then OTHER_KIND="/Applications"
      elif [[ "$(canon_path "$candidate")" == "$user_canon" ]]; then OTHER_KIND="~/Applications"
      else OTHER_KIND="autre emplacement"; fi
      return 0
    fi
    warn "$candidate existe mais n'est pas l'application WKWebView ($BUNDLE_ID) : elle ne sera pas touchée."
  done
}

# Un parent est-il inscriptible sans élévation ? (plus proche ancêtre existant)
parent_writable() {
  local dir="$1"
  while [[ ! -d "$dir" ]]; do dir="$(dirname "$dir")"; done
  [[ -w "$dir" ]]
}

# ---------------------------------------------------------------------------
# 1. Prérequis et configuration — lecture seule, bibliothèque non modifiée
# ---------------------------------------------------------------------------
step "Prérequis et configuration (lecture seule)"
[[ "$(uname -s)" == "Darwin" ]] || die "ce script est réservé à macOS."
[[ "$(uname -m)" == "arm64" || "$(uname -m)" == "x86_64" ]] \
  || die "architecture non prise en charge : $(uname -m)"

for cmd in swiftc sips iconutil plutil file; do
  command -v "$cmd" >/dev/null 2>&1 \
    || die "outil introuvable : $cmd (Xcode Command Line Tools requis : xcode-select --install)."
done
# swiftc est exigé : sans lui, build-facet-app.sh retomberait sur un lanceur
# bash sans fenêtre WKWebView ni Cmd+Q fiable — ce n'est pas cette application.
info "swiftc : $(swiftc --version 2>/dev/null | head -1)"

for f in "install.sh" \
         "installer/mac/build-facet-app.sh" \
         "installer/mac/verify-launcher-webview.sh" \
         "installer/mac/facet-env.sh" \
         "installer/mac/launch-facet.sh" \
         "installer/mac/Facet.png"; do
  [[ -f "$REPO_ROOT/$f" ]] || die "fichier du dépôt introuvable : $f (dépôt : $REPO_ROOT)"
done

# Résolution de la configuration exactement comme le lanceur la fait
# (facet-env.sh), dans un sous-shell : aucune écriture, aucun démarrage,
# la base n'est ni ouverte ni migrée — seuls test -f/-d/-x sont appliqués.
RESOLVED_ENV="$(
  # shellcheck disable=SC1091
  ( . "$MAC_DIR/facet-env.sh" >/dev/null 2>&1
    printf 'FACET_INSTALL_ROOT=%s\n' "${FACET_INSTALL_ROOT:-}"
    printf 'FACET_CODE=%s\n' "${FACET_CODE:-}"
    printf 'DB_PATH=%s\n' "${DB_PATH:-}"
    printf 'FACET_CONFIG=%s\n' "${FACET_CONFIG:-}"
    printf 'FACET_PYTHON=%s\n' "${FACET_PYTHON:-}"
    printf 'FACET_PORT=%s\n' "${FACET_PORT:-}"
    printf 'FACET_UI=%s\n' "${FACET_UI:-}" )
)" || die "configuration illisible : définissez FACET_INSTALL_ROOT dans ~/.config/facet/install.env (voir installer/mac/install.env.example). Rien n'a été modifié."

facet_var() { printf '%s\n' "$RESOLVED_ENV" | sed -n "s/^$1=//p" | head -1; }
CFG_ROOT="$(facet_var FACET_INSTALL_ROOT)"
CFG_CODE="$(facet_var FACET_CODE)"
CFG_DB="$(facet_var DB_PATH)"
CFG_CONFIG="$(facet_var FACET_CONFIG)"
CFG_PYTHON="$(facet_var FACET_PYTHON)"
CFG_PORT="$(facet_var FACET_PORT)"
CFG_UI="$(facet_var FACET_UI)"

[[ -n "$CFG_ROOT" && -d "$CFG_ROOT" ]] \
  || die "FACET_INSTALL_ROOT introuvable ou non monté : '${CFG_ROOT:-<vide>}' (volume non monté ?). Bibliothèque non modifiée."
[[ -n "$CFG_DB" && -f "$CFG_DB" ]] \
  || die "base introuvable : '${CFG_DB:-<vide>}' — vérifiez install.env. Bibliothèque non modifiée."
[[ -n "$CFG_CONFIG" && -f "$CFG_CONFIG" ]] \
  || die "configuration introuvable : '${CFG_CONFIG:-<vide>}' — vérifiez install.env. Bibliothèque non modifiée."
[[ -n "$CFG_CODE" ]] || die "FACET_CODE non résolu par install.env."
CFG_CODE_CANON="$(cd "$CFG_CODE" 2>/dev/null && pwd -P || printf '%s' "$CFG_CODE")"
[[ "$CFG_CODE_CANON" == "$REPO_ROOT" ]] \
  || die "FACET_CODE pointe vers '$CFG_CODE' mais ce script reconstruit '$REPO_ROOT' : l'application lancerait un autre code que celui reconstruit. Corrigez FACET_CODE dans install.env ou lancez le script depuis ce clone. Bibliothèque non modifiée."
if [[ "$SKIP_INSTALL" -eq 1 ]]; then
  [[ -n "$CFG_PYTHON" && -x "$CFG_PYTHON" ]] \
    || die "--skip-install : Python du venv introuvable ou non exécutable : '${CFG_PYTHON:-<vide>}' (lancez d'abord install.sh)."
  [[ -f "$REPO_ROOT/client/dist/client/browser/index.html" ]] \
    || die "--skip-install : client Angular non construit (client/dist/client/browser/index.html absent). Retirez --skip-install."
fi
info "Bibliothèque : $CFG_ROOT"
info "Base (présence vérifiée, non ouverte) : $CFG_DB"
info "Config : $CFG_CONFIG"
info "Code lancé par l'application : $CFG_CODE (ce dépôt)"
info "Port du viewer géré : ${CFG_PORT:-?} ; FACET_UI=${CFG_UI:-browser}"
if [[ "${CFG_UI:-browser}" != "webview" ]]; then
  warn "FACET_UI n'est pas 'webview' dans install.env : le bundle reste l'application WKWebView, mais le lanceur peut ouvrir le navigateur. Ajoutez FACET_UI=webview à install.env pour la fenêtre native (voir installer/mac/README.md)."
fi

# Destination existante : ne jamais écraser un bundle étranger (notamment
# l'application de macos/build-app.sh, identifiant io.github.ncoevoet.facet).
if [[ -e "$DEST" || -L "$DEST" ]]; then
  existing_id="$(bundle_id_of "$DEST")"
  [[ "$existing_id" == "$BUNDLE_ID" ]] \
    || die "$DEST existe déjà avec l'identifiant '${existing_id:-inconnu}' (attendu $BUNDLE_ID) : ce n'est pas l'application WKWebView de installer/mac, elle ne sera pas remplacée. Choisissez une autre --dest."
  info "Application WKWebView déjà présente à la destination : elle sera remplacée après vérification du nouveau bundle."
fi

# Ambiguïté /Applications ↔ ~/Applications : détectée avant tout travail.
detect_other_install
DEST_IS_CANONICAL=0
if [[ "$(canon_path "$DEST")" == "$(canon_path "$SYS_APP")" \
   || "$(canon_path "$DEST")" == "$(canon_path "$USER_APP")" ]]; then
  DEST_IS_CANONICAL=1
fi
if [[ -n "$OTHER_APP" ]]; then
  step "Autre installation détectée"
  info "Une application Facet WKWebView existe aussi dans $OTHER_APP."
  info "Deux Facet.app (même identifiant $BUNDLE_ID) rendent LaunchServices et le Dock ambigus : on ne sait plus laquelle se lance."
  if [[ "$DEST_IS_CANONICAL" -eq 0 ]]; then
    warn "Destination non canonique ($DEST) : l'autre installation est laissée en place (test/migration manuelle). Aucune suppression."
    OTHER_APP=""
  elif [[ "$MIGRATE" -eq 0 ]]; then
    if [[ -t 0 ]]; then
      printf '    Après une installation réussie dans %s, retirer l’ancienne copie %s (sauvegarde hors dossiers Applications) ? [o/N] ' "$DEST" "$OTHER_APP"
      read -r answer || answer=""
      case "$answer" in
        o|O|oui|y|Y|yes) MIGRATE=1 ;;
        *) die "migration refusée : relancez avec --migrate pour retirer $OTHER_APP (sauvegarde dans $BACKUP_DIR) après installation, ou choisissez --dest $OTHER_APP pour la remplacer en place. Rien n'a été modifié." ;;
      esac
    else
      die "deux installations possibles : relancez avec --migrate pour retirer $OTHER_APP (sauvegarde dans $BACKUP_DIR) après une installation réussie dans $DEST, ou avec --dest $OTHER_APP pour la remplacer en place. Rien n'a été modifié."
    fi
  fi
  if [[ -n "$OTHER_APP" && "$MIGRATE" -eq 1 ]]; then
    info "Migration prévue : $OTHER_APP sera retirée UNIQUEMENT après installation et vérification réussies dans $DEST, vers une sauvegarde récupérable dans $BACKUP_DIR."
  fi
fi

# Droits : les builds ne sont jamais lancés avec sudo ; sudo ne sert qu'à
# déplacer/supprimer des bundles dans un parent non inscriptible (typiquement
# /Applications sur une machine où le groupe admin n'écrit pas).
if ! parent_writable "$(dest_parent)"; then SUDO_DEST=1; fi
if [[ -n "$OTHER_APP" ]] && ! parent_writable "$(dirname "$OTHER_APP")"; then SUDO_OTHER=1; fi
if [[ "$SUDO_DEST" -eq 1 || "$SUDO_OTHER" -eq 1 ]]; then
  info "Droits administrateur requis uniquement pour installer/supprimer le bundle (les compilations restent sans sudo)."
fi

# ---------------------------------------------------------------------------
# 2. Arrêt propre de l'application active et de son serveur géré
# ---------------------------------------------------------------------------
# Ne concerne que l'application qui va être remplacée (ou migrée) : une
# destination temporaire de test ne ferme pas l'application en cours.
TARGET_BUNDLES=""
if [[ "$DEST_IS_CANONICAL" -eq 1 || "$VERIFY_LAUNCHER" -eq 1 ]]; then
  TARGET_BUNDLES="$DEST"
  [[ -n "$OTHER_APP" ]] && TARGET_BUNDLES="$TARGET_BUNDLES $OTHER_APP"
fi

if [[ -n "$TARGET_BUNDLES" ]]; then
  step "Arrêt de l'application Facet active et de son serveur géré"
  running_pids=""
  for pid in $(pgrep -f 'Facet\.app/Contents/MacOS/Facet' 2>/dev/null || true); do
    args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
    exe="${args%% *}"
    case "$exe" in */Contents/MacOS/Facet) bundle="${exe%/Contents/MacOS/Facet}" ;; *) continue ;; esac
    [[ "$(bundle_id_of "$bundle")" == "$BUNDLE_ID" ]] || { info "Autre application Facet ($bundle) en cours : laissée en place."; continue; }
    hit=0
    for target in $TARGET_BUNDLES; do
      [[ "$(canon_path "$bundle")" == "$(canon_path "$target")" ]] && hit=1
    done
    [[ "$VERIFY_LAUNCHER" -eq 1 ]] && hit=1
    if [[ "$hit" -eq 1 ]]; then
      running_pids="$running_pids $pid"
      # Cmd+Q propre, adressé à CE bundle par son chemin (pas par le seul
      # identifiant, ambigu tant que deux copies existent).
      if command -v osascript >/dev/null 2>&1; then
        osascript -e "tell application \"$bundle\" to quit" >/dev/null 2>&1 || true
      fi
    else
      info "Application Facet en cours depuis $bundle : non concernée par cette destination, laissée en place."
    fi
  done
  if [[ -n "$running_pids" ]]; then
    for _ in $(seq 1 20); do
      alive=0
      for pid in $running_pids; do kill -0 "$pid" 2>/dev/null && alive=1; done
      [[ "$alive" -eq 0 ]] && break
      sleep 0.5
    done
    for pid in $running_pids; do
      if kill -0 "$pid" 2>/dev/null; then
        warn "L'application (pid $pid) ne s'est pas quittée proprement ; envoi de SIGTERM."
        kill -TERM "$pid" 2>/dev/null || true
      fi
    done
    sleep 1
    for pid in $running_pids; do
      if kill -0 "$pid" 2>/dev/null; then
        warn "L'application (pid $pid) résiste ; envoi de SIGKILL."
        kill -KILL "$pid" 2>/dev/null || true
      fi
    done
    info "Application Facet quittée."
  else
    info "Aucune instance de l'application à remplacer n'est en cours."
  fi
  # Serveur géré : même politique d'identité que le lanceur (stop refuse un
  # processus étranger ou d'une autre bibliothèque — on relaie son verdict).
  if [[ -x "$MAC_DIR/launch-facet.sh" ]]; then
    # FACET_LAUNCHER_QUIET : pas d'alerte modale osascript pendant un déploiement.
    if FACET_LAUNCHER_QUIET=1 bash "$MAC_DIR/launch-facet.sh" stop; then
      info "Serveur géré arrêté (ou déjà inactif)."
    else
      die "le serveur géré n'a pas pu être arrêté proprement (voir ci-dessus ; un processus étranger sur le port ${CFG_PORT:-?} n'est jamais tué par le lanceur). Ancienne application préservée."
    fi
  fi
else
  step "Arrêt de l'application active : non requis"
  info "Destination non canonique ($DEST) : l'application en cours et son serveur géré sont laissés en place."
fi

# ---------------------------------------------------------------------------
# 3. Reconstruction : install.sh puis application Swift, dans un temporaire
# ---------------------------------------------------------------------------
STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/facet-rebuild.XXXXXX")"
STAGED_APP="$STAGE_ROOT/Facet.app"

step "Reconstruction du code (install.sh) — aucun git pull/merge/push"
cd "$REPO_ROOT"
if [[ "$SKIP_INSTALL" -eq 1 ]]; then
  warn "--skip-install : install.sh ignoré, venv et client actuels réutilisés."
else
  # install.sh travaille en chemins relatifs : il est lancé depuis le dépôt.
  # (Pas de tableau : le bash 3.2 de macOS + `set -u` rejette "${vide[@]}".)
  if [[ "$SKIP_CLIENT" -eq 1 ]]; then
    install_ok=0; bash install.sh --skip-client || install_ok=$?
  else
    install_ok=0; bash install.sh || install_ok=$?
  fi
  if [[ "$install_ok" -ne 0 ]]; then
    die "install.sh a échoué (voir ci-dessus). Ancienne application préservée : rien n'a été installé dans $DEST."
  fi
  [[ -x "$CFG_PYTHON" ]] \
    || die "install.sh terminé mais Python introuvable : $CFG_PYTHON. Ancienne application préservée."
fi

step "Construction de l'application WKWebView dans un emplacement temporaire"
info "Bundle stagé : $STAGED_APP"
# build-facet-app.sh fait « rm -rf DEST » AVANT de compiler et refuse les
# emplacements d'installation : ne jamais lui donner la destination finale.
# On construit dans le temporaire, on vérifie, puis seulement on substitue.
# Il n'écrit plus aucun raccourci : « Quit Facet.command » est installé par
# ce script, à côté du bundle final, après vérification.
if ! bash "$MAC_DIR/build-facet-app.sh" "$STAGED_APP"; then
  die "build-facet-app.sh a échoué (voir ci-dessus). Ancienne application préservée : rien n'a été installé dans $DEST."
fi

# ---------------------------------------------------------------------------
# 4. Vérification du bundle stagé (structurelle : ni serveur, ni bibliothèque)
# ---------------------------------------------------------------------------
verify_bundle() { # verify_bundle APP LABEL -> 0 si conforme, 1 sinon (sans quitter)
  local app="$1" label="$2" exe plist bid icon
  exe="$app/Contents/MacOS/Facet"
  plist="$app/Contents/Info.plist"
  _vb_fail() { printf 'Erreur: %s : %s\n' "$label" "$1" >&2; return 1; }
  [[ -x "$exe" ]] || { _vb_fail "exécutable absent ou non exécutable : $exe"; return 1; }
  file "$exe" | grep -q 'Mach-O' \
    || { _vb_fail "$exe n'est pas un binaire Mach-O (repli bash de build-facet-app.sh ?) — swiftc est requis pour la version WKWebView."; return 1; }
  plutil -lint "$plist" >/dev/null \
    || { _vb_fail "Info.plist illisible : $plist"; return 1; }
  bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || true)"
  [[ "$bid" == "$BUNDLE_ID" ]] \
    || { _vb_fail "CFBundleIdentifier inattendu ('${bid:-vide}', attendu $BUNDLE_ID)."; return 1; }
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist" 2>/dev/null || true)" == "Facet" ]] \
    || { _vb_fail "CFBundleExecutable inattendu dans Info.plist."; return 1; }
  icon="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$plist" 2>/dev/null || true)"
  [[ -n "$icon" && -s "$app/Contents/Resources/$icon.icns" ]] \
    || { _vb_fail "icône absente ou vide : Contents/Resources/${icon:-?}.icns"; return 1; }
  # Métadonnées « À propos » embarquées au build (sans dépôt à l'exécution) :
  # version Facet régénérée depuis pyproject.toml, commit, version macOS.
  local facet_v mac_v commit expected_v
  facet_v="$(/usr/libexec/PlistBuddy -c 'Print :FacetVersion' "$plist" 2>/dev/null || true)"
  expected_v="$(sed -n 's/^version = "\(.*\)"/\1/p' "$REPO_ROOT/pyproject.toml" | head -1)"
  [[ -n "$facet_v" && "$facet_v" == "$expected_v" ]] \
    || { _vb_fail "FacetVersion ('${facet_v:-vide}') ≠ pyproject.toml ('${expected_v:-vide}')."; return 1; }
  mac_v="$(/usr/libexec/PlistBuddy -c 'Print :FacetMacIntegrationVersion' "$plist" 2>/dev/null || true)"
  [[ -n "$mac_v" ]] || { _vb_fail "FacetMacIntegrationVersion absente de Info.plist."; return 1; }
  commit="$(/usr/libexec/PlistBuddy -c 'Print :FacetBuildCommit' "$plist" 2>/dev/null || true)"
  [[ -n "$commit" ]] || { _vb_fail "FacetBuildCommit absent de Info.plist."; return 1; }
  for res in launch-facet.sh facet-env.sh facet-process.sh stop-facet.sh install.env.example; do
    [[ -f "$app/Contents/Resources/$res" ]] \
      || { _vb_fail "ressource manquante : Contents/Resources/$res"; return 1; }
  done
  [[ -x "$app/Contents/Resources/launch-facet.sh" ]] \
    || { _vb_fail "Contents/Resources/launch-facet.sh non exécutable."; return 1; }
  info "$label vérifié : Mach-O, $BUNDLE_ID, icône et ressources du lanceur présents."
  return 0
}

step "Vérification du bundle construit"
verify_bundle "$STAGED_APP" "Bundle stagé" \
  || die "le bundle construit n'est pas conforme (voir ci-dessus). Ancienne application préservée : rien n'a été installé dans $DEST."

if [[ "$VERIFY_LAUNCHER" -eq 1 ]]; then
  step "Vérification du lanceur webview (verify-launcher-webview.sh)"
  warn "Ce test arrête/redémarre le serveur géré de la bibliothèque configurée, puis l'arrête ; il exerce le lanceur du dépôt, pas le bundle stagé."
  if ! bash "$MAC_DIR/verify-launcher-webview.sh"; then
    die "verify-launcher-webview.sh a échoué (voir ci-dessus). Ancienne application préservée : rien n'a été installé dans $DEST."
  fi
fi

# ---------------------------------------------------------------------------
# 5. Installation : substitution avec conservation de l'ancienne application
# ---------------------------------------------------------------------------
step "Installation dans $DEST"
if [[ "$SUDO_DEST" -eq 1 ]]; then
  info "sudo est demandé maintenant, uniquement pour déplacer les bundles dans $(dest_parent) (jamais pour compiler)."
  sudo -v || die "sudo refusé : impossible d'installer dans $(dest_parent). Ancienne application préservée."
fi
run_priv "$SUDO_DEST" mkdir -p -- "$(dest_parent)" \
  || die "impossible de créer le dossier de destination $(dest_parent). Ancienne application préservée."

if [[ -e "$DEST" || -L "$DEST" ]]; then
  BACKUP_PATH="$(dest_parent)/.Facet.app.backup-$(date +%Y%m%d%H%M%S)-$$"
  [[ ! -e "$BACKUP_PATH" ]] || die "copie de secours déjà présente : $BACKUP_PATH — déplacez-la puis relancez. Ancienne application préservée."
  run_priv "$SUDO_DEST" mv -- "$DEST" "$BACKUP_PATH" \
    || die "impossible de mettre l'ancienne application de côté ($BACKUP_PATH). Rien n'a été remplacé."
  info "Ancienne application conservée temporairement : $BACKUP_PATH"
fi

if ! run_priv "$SUDO_DEST" mv -- "$STAGED_APP" "$DEST"; then
  rollback_install
  die "l'installation du nouveau bundle dans $DEST a échoué. Ancienne application restaurée (ou conservée dans ${BACKUP_PATH:-—})."
fi
SWAPPED=1

# Re-vérification sur le bundle réellement installé avant de solder.
if ! verify_bundle "$DEST" "Bundle installé"; then
  rollback_install
  die "le bundle installé ne passe pas la vérification. Ancienne application restaurée (ou conservée dans ${BACKUP_PATH:-—})."
fi

# « Quit Facet.command » à côté du bundle installé, quelle que soit la
# destination explicite (une destination temporaire reçoit donc le sien dans
# son propre dossier, sans détourner celui de l'installation habituelle).
save_quit_cmd
QUIT_ATTEMPTED=1
if ! write_final_quit_cmd; then
  rollback_install
  die "impossible d'écrire $QUIT_CMD. Ancienne application restaurée."
fi
info "« Quit Facet.command » installé : $QUIT_CMD"

# Migration : retrait de l'autre copie seulement maintenant que la nouvelle
# installation est vérifiée. Elle n'est pas détruite : elle est déplacée vers
# une sauvegarde récupérable HORS des dossiers Applications ($BACKUP_DIR).
if [[ -n "$OTHER_APP" && "$MIGRATE" -eq 1 ]]; then
  step "Migration : retrait de l'ancienne installation $OTHER_APP"
  other_priv_ok=1
  if [[ "$SUDO_OTHER" -eq 1 ]] && ! sudo -v; then
    warn "sudo refusé pour retirer $OTHER_APP : elle est laissée en place, aucun retrait tenté."
    other_priv_ok=0
  fi
  mkdir -p "$BACKUP_DIR" || warn "Impossible de créer le dossier de sauvegarde $BACKUP_DIR : ancienne copie laissée en place."
  if [[ "$other_priv_ok" -eq 1 && -d "$BACKUP_DIR" ]]; then
    MIGRATION_BACKUP="$BACKUP_DIR/Facet.app.retired-$(date +%Y%m%d%H%M%S)-$$"
    if run_priv "$SUDO_OTHER" mv -- "$OTHER_APP" "$MIGRATION_BACKUP"; then
      info "Ancienne copie retirée : $OTHER_APP → sauvegarde récupérable : $MIGRATION_BACKUP"
      info "Une seule Facet.app WKWebView installée subsiste : $DEST. Pour revenir en arrière : mv \"$MIGRATION_BACKUP\" \"$OTHER_APP\" (après avoir retiré la nouvelle copie)."
      OTHER_APP=""
    else
      warn "Échec du retrait de $OTHER_APP : deux copies subsistent. Retirez-la manuellement vers une sauvegarde, par ex. : mv \"$OTHER_APP\" \"$MIGRATION_BACKUP\""
      MIGRATION_BACKUP=""
    fi
  fi
fi
# Ancien raccourci ~/Applications/Quit Facet.command, seulement si l'ancienne
# copie est bien partie (ou absente) et que l'installation est canonique.
if [[ -z "$OTHER_APP" ]]; then
  retire_legacy_quit_cmd
fi

# Installation vérifiée : la copie de secours de l'ancienne version est soldée,
# sauf si l'appelant doit encore pouvoir la remettre (--keep-previous).
if [[ -n "$BACKUP_PATH" && ( -e "$BACKUP_PATH" || -L "$BACKUP_PATH" ) ]]; then
  if [[ "$KEEP_PREVIOUS" -eq 1 ]]; then
    info "Ancienne application conservée : $BACKUP_PATH"
    printf 'PREVIOUS_BUNDLE=%s\n' "$BACKUP_PATH"
  elif run_priv "$SUDO_DEST" rm -rf -- "$BACKUP_PATH"; then
    BACKUP_PATH=""
  else
    warn "Copie de secours non supprimée (à retirer manuellement) : $BACKUP_PATH"
  fi
fi

# ---------------------------------------------------------------------------
# 6. Bilan
# ---------------------------------------------------------------------------
step "Terminé"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$DEST/Contents/Info.plist" 2>/dev/null || echo '?')"
info "Application installée : $DEST (version $version, $BUNDLE_ID)"
info "Raccourci d'arrêt : $QUIT_CMD"
if [[ -n "$MIGRATION_BACKUP" ]]; then
  info "Sauvegarde de l'ancienne copie (hors dossiers Applications) : $MIGRATION_BACKUP"
fi
info "Code reconstruit depuis : $REPO_ROOT (code local courant, aucun git pull/merge/push)"
if [[ -n "$OTHER_APP" ]]; then
  warn "Il subsiste une autre copie : $OTHER_APP — pensez à la migration (--migrate) pour lever l'ambiguïté."
fi
info "Lancement : open \"$DEST\"   (ou relancez avec --open)"

if [[ "$OPEN_AFTER" -eq 1 ]]; then
  step "Lancement de l'application installée"
  open "$DEST" || die "installation réussie dans $DEST, mais « open » a échoué : lancez-la manuellement."
  info "Facet.app lancée : $DEST"
fi
