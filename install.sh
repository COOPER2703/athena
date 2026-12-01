#!/usr/bin/env bash
#
# Installateur d'Athena — Déploiement local, serveur seul (#219).
#
# Ce script installe et active le Serveur sur Arch, Debian 13 et Ubuntu 24.04 :
# il vérifie le système avant toute écriture, crée le Compte système `athena`,
# installe la version derrière `/opt/athena/current`, écrit la configuration
# d'orchestration, installe l'unité systemd sandboxée et la démarre.
#
# Le client desktop (#220), les modes Console (#221) et headless (#222) et le
# cycle de vie (#223) ne sont pas encore implémentés : les points d'extension
# existent plus bas et répondent par un message « à venir ». La collecte de
# l'archive, la somme SHA-256, l'extraction et la lecture de `VERSION` viennent
# du squelette #218 et restent utilisables.
#
# Codes de sortie (décision figée du déploiement local) :
#   0    succès (service sain, Installation complète ou explicitement passée)
#   1    pré-vérification refusée (root, terminal, archive, somme, distribution,
#        ports, disque, systemd)
#   2    échec d'installation (extraction, venv, unité, démarrage) — et, tant
#        que le cycle de vie n'est pas livré, « non encore implémenté »
#   3    Installation incomplète mais service sain (clé Gemini refusée ou
#        absente, attente Console expirée)
#   130  interruption Ctrl-C (services laissés actifs, annoncé)
#
# Toute invite est lue sur /dev/tty : le script peut arriver par un tube
# (`curl … | bash`).

set -Eeuo pipefail

# SC2155 : les `local x="$(…)"` ci-dessous ne masquent aucun échec utile ;
# chaque commande dont le statut compte est testée explicitement.
# SC2329 : les points d'extension #220-#223 sont définis et appelés plus tard.
# shellcheck disable=SC2155,SC2329

readonly ASSET_NAME="athena-linux-x86_64.tar.gz"
readonly MANIFEST_NAME="SHA256SUMS"
readonly RELEASES_BASE_URL="${ATHENA_RELEASES_BASE_URL:-https://github.com/COOPER2703/athena/releases}"

# Chemins du Déploiement local (CONTEXT #217, ADR-0028/0029).
readonly ATHENA_ROOT="/opt/athena"
readonly RELEASES_DIR="${ATHENA_ROOT}/releases"
readonly CURRENT_LINK="${ATHENA_ROOT}/current"
readonly MODELS_DIR="${ATHENA_ROOT}/models"
readonly STATE_DIR="/var/lib/athena"
readonly LOG_DIR="/var/log/athena"
readonly CACHE_DIR="/var/cache/athena"
readonly CONFIG_DIR="/etc/athena"
readonly ENV_FILE="${CONFIG_DIR}/athena.env"
readonly UNIT_FILE="/etc/systemd/system/athena.service"
readonly SYSTEM_USER="athena"
readonly SYSTEM_GROUP="athena"
readonly SERVICE_NAME="athena.service"
readonly CONSOLE_URL="http://127.0.0.1:8767"
readonly MIN_FREE_KIB=$((2 * 1024 * 1024)) # 2 Gio

readonly MANAGED_PORTS=(8765 8766 8767 8768)

OPT_HELP=0
OPT_HEADLESS=0
OPT_UNINSTALL=0
OPT_PURGE=0
OPT_VERSION=""
OPT_ARCHIVE=""

WORK_DIR=""
ARCHIVE_PATH=""
MANIFEST_PATH=""
EXTRACT_DIR=""
RELEASE_DIR=""
RELEASE_VERSION=""
DISTRO_FAMILY=""
PKG_MANAGER=""

log() {
    printf '==> %s\n' "$*"
}

warn() {
    printf 'attention : %s\n' "$*" >&2
}

# die <code> <message…> — message lisible sur stderr, puis sortie.
die() {
    local code="$1"
    shift
    printf 'Erreur : %s\n' "$*" >&2
    exit "$code"
}

usage() {
    cat <<'EOF'
Usage : install.sh [options]

Déploiement local d'Athena (Linux x86_64, systemd).
Installe et active le Serveur ; la Console répond ensuite sur
http://127.0.0.1:8767 et le service démarre au boot.

Options :
  --headless             Tout faire dans le terminal, sans navigateur (à venir).
  --version <tag>        Version à installer (asset fixe sous releases/download/<tag>).
  --archive <chemin|url> Archive de release locale ou URL (sinon : dernière release).
  --uninstall            Désinstaller en conservant l'état (ticket #223, à venir).
  --purge                Tout supprimer après confirmation explicite (ticket #223, à venir).
  --help                 Afficher cette aide et quitter.

Sans --archive, l'archive est téléchargée depuis :
  https://github.com/COOPER2703/athena/releases/latest/download/athena-linux-x86_64.tar.gz
`ATHENA_RELEASES_BASE_URL` surcharge la base des releases (utile en miroir).

La somme SHA-256 de l'archive est vérifiée contre le fichier SHA256SUMS placé à
côté d'elle avant toute extraction. Un `curl … | bash` ne peut pas vérifier sa
propre intégrité : téléchargez et inspectez `install.sh` séparément si besoin.

Le script refuse d'être lancé en root ; chaque étape privilégiée est annoncée
et passe par sudo séparément. Relancer la même version est un no-op.

Codes de sortie :
  0    succès
  1    pré-vérification refusée (root, terminal, archive, somme, distribution, ports, disque, systemd)
  2    échec d'installation (y compris « non encore implémenté »)
  3    Installation incomplète mais service sain
  130  interruption Ctrl-C
EOF
}

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}

on_interrupt() {
    printf '\nInterruption : les services déjà installés restent actifs.\n' >&2
    printf 'Relancez install.sh quand vous voulez ; l état et les journaux sont intacts.\n' >&2
    exit 130
}

trap cleanup EXIT
trap on_interrupt INT

# --- Arguments ------------------------------------------------------------

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h)
                OPT_HELP=1
                ;;
            --headless)
                OPT_HEADLESS=1
                ;;
            --uninstall)
                OPT_UNINSTALL=1
                ;;
            --purge)
                OPT_PURGE=1
                ;;
            --version)
                [[ $# -ge 2 ]] || die 1 "--version exige une valeur (un tag, par exemple v0.1.0)."
                OPT_VERSION="$2"
                shift
                ;;
            --version=*)
                OPT_VERSION="${1#*=}"
                ;;
            --archive)
                [[ $# -ge 2 ]] || die 1 "--archive exige une valeur (chemin local ou URL)."
                OPT_ARCHIVE="$2"
                shift
                ;;
            --archive=*)
                OPT_ARCHIVE="${1#*=}"
                ;;
            --)
                shift
                break
                ;;
            -*)
                die 1 "option inconnue : $1 (essayez --help)."
                ;;
            *)
                die 1 "argument inattendu : $1 (essayez --help)."
                ;;
        esac
        shift
    done

    if [[ $# -gt 0 ]]; then
        die 1 "argument inattendu : $1 (essayez --help)."
    fi

    if [[ -n "$OPT_VERSION" && ! "$OPT_VERSION" =~ ^[A-Za-z0-9._+-]+$ ]]; then
        die 1 "--version invalide : « $OPT_VERSION » (lettres, chiffres, . _ + - attendus)."
    fi

    if [[ $OPT_UNINSTALL -eq 1 && $OPT_PURGE -eq 1 ]]; then
        die 1 "--uninstall et --purge s'excluent mutuellement."
    fi
}

# --- Pré-vérifications (avant toute écriture) ----------------------------

# Accepte un UID explicite pour rester testable par sourcing : EUID est en
# lecture seule en Bash.
require_not_root() {
    local uid="${1:-${EUID:-$(id -u)}}"
    if [[ "$uid" -eq 0 ]]; then
        die 1 "ne pas lancer l'installateur en root. Relancez-le en utilisateur normal : les étapes privilégiées passeront par sudo, une par une."
    fi
}

# Un `--purge` demande une confirmation tapée en toutes lettres : sans
# terminal de contrôle, il n'y a personne pour la taper.
require_terminal() {
    if ! ( exec </dev/tty ) 2>/dev/null; then
        die 1 "cette opération exige un terminal interactif (/dev/tty). Relancez-la depuis un terminal, pas depuis un tube."
    fi
}

require_systemd() {
    [[ -d /run/systemd/system ]] \
        || die 1 "systemd n'est pas le gestionnaire de services de cette machine. Le Déploiement local exige systemd."
    command -v systemctl >/dev/null 2>&1 \
        || die 1 "systemctl est introuvable. Le Déploiement local exige systemd."
    systemctl --version >/dev/null 2>&1 \
        || die 1 "systemctl ne répond pas correctement. Le Déploiement local exige systemd."
}

# Lit /etc/os-release (ou un fichier fourni pour les tests) et fixe
# DISTRO_FAMILY (arch|debian). Refuse tout le reste avec un message explicite.
detect_distro() {
    local os_release="${1:-/etc/os-release}"
    [[ -r "$os_release" ]] \
        || die 1 "fichier $os_release illisible : impossible de reconnaître la distribution."

    local key value id="" like="" version="" family=""
    while IFS='=' read -r key value; do
        [[ -n "$key" && "$key" != \#* ]] || continue
        value="${value%\"}"
        value="${value#\"}"
        case "$key" in
            ID) id="${value,,}" ;;
            ID_LIKE) like="${value,,}" ;;
            VERSION_ID) version="$value" ;;
        esac
    done < "$os_release"

    case "$id" in
        arch) family="arch" ;;
        debian|ubuntu) family="debian" ;;
    esac

    if [[ -z "$family" ]]; then
        local token
        local -a tokens=()
        if [[ -n "$like" ]]; then
            read -ra tokens <<<"$like"
        fi
        for token in "${tokens[@]}"; do
            token="${token%\"}"
            token="${token#\"}"
            case "$token" in
                arch) family="arch" ;;
                debian|ubuntu) family="debian" ;;
            esac
            if [[ -n "$family" ]]; then
                break
            fi
        done
    fi

    if [[ -z "$family" ]]; then
        die 1 "distribution non reconnue (ID=${id:-?}) : le Déploiement local vise Arch, Debian 13 et Ubuntu 24.04. Aucun fichier n'a été modifié."
    fi

    DISTRO_FAMILY="$family"
    log "distribution détectée : ${id:-inconnue}${version:+ $version} (famille $family)"
}

require_package_manager() {
    case "$DISTRO_FAMILY" in
        arch)
            PKG_MANAGER="pacman"
            command -v pacman >/dev/null 2>&1 \
                || die 1 "pacman est introuvable alors que la distribution est de famille Arch."
            ;;
        debian)
            PKG_MANAGER="apt-get"
            command -v apt-get >/dev/null 2>&1 \
                || die 1 "apt-get est introuvable alors que la distribution est de famille Debian."
            ;;
        *)
            die 1 "aucun gestionnaire de paquets connu pour la famille « ${DISTRO_FAMILY:-?} »."
            ;;
    esac
    log "gestionnaire de paquets : $PKG_MANAGER"
}

require_x86_64() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64) ;;
        *) die 1 "architecture $arch non prise en charge : le Déploiement local vise x86_64 uniquement." ;;
    esac
}

# Refuse un port tenu par un autre processus, mais accepte ceux déjà tenus par
# le service athena actif : c'est ce qui rend un re-run un no-op.
check_ports() {
    command -v ss >/dev/null 2>&1 \
        || die 1 "ss (iproute2) est introuvable : impossible de vérifier les ports 8765 à 8768."

    local listening
    listening="$(ss -ltn 2>/dev/null || true)"
    [[ -n "$listening" ]] || die 1 "ss n'a rendu aucune écoute : impossible de vérifier les ports."

    local athena_active=0
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
        athena_active=1
    fi

    local port busy=""
    for port in "${MANAGED_PORTS[@]}"; do
        if printf '%s\n' "$listening" | awk 'NR > 1 { print $4 }' | grep -Eq "[:.]${port}\$"; then
            if [[ "$athena_active" -eq 1 ]]; then
                log "port $port déjà tenu par $SERVICE_NAME actif (re-run accepté)"
            else
                busy="$busy $port"
            fi
        fi
    done

    if [[ -n "$busy" ]]; then
        die 1 "ports déjà occupés :$busy. Libérez-les avant d'installer (par exemple « sudo ss -ltnp | grep -E ':876[5-8]' »). Aucun fichier n'a été modifié."
    fi
}

free_kib() {
    local path="$1"
    [[ -d "$path" ]] || path="/"
    df -Pk -- "$path" | awk 'NR == 2 { print $4 }'
}

fs_device() {
    local path="$1"
    [[ -d "$path" ]] || path="/"
    df -Pk -- "$path" | awk 'NR == 2 { print $1 }'
}

# Au moins 2 Gio libres pour l'installation et l'état. Quand /opt et /var
# partagent un système de fichiers, un seul pool les sert : il est vérifié une
# fois contre le seuil, pas deux (on n'exige pas 4 Gio par double comptage).
check_disk() {
    local opt_dev var_dev opt_free var_free
    opt_dev="$(fs_device /opt)"
    var_dev="$(fs_device /var)"

    if [[ "$opt_dev" == "$var_dev" ]]; then
        opt_free="$(free_kib /opt)"
        [[ "$opt_free" =~ ^[0-9]+$ ]] \
            || die 1 "impossible de lire l'espace libre sur /opt."
        if (( opt_free < MIN_FREE_KIB )); then
            die 1 "espace disque insuffisant sur ${opt_dev} : $(human_kib "$opt_free") libres, 2 Gio requis. Aucun fichier n'a été modifié."
        fi
        return 0
    fi

    local path
    for path in /opt /var; do
        local free
        free="$(free_kib "$path")"
        [[ "$free" =~ ^[0-9]+$ ]] \
            || die 1 "impossible de lire l'espace libre sur $path."
        if (( free < MIN_FREE_KIB )); then
            die 1 "espace disque insuffisant sur $path : $(human_kib "$free") libres, 2 Gio requis. Aucun fichier n'a été modifié."
        fi
    done
}

human_kib() {
    local kib="$1"
    printf '%s Mio' "$((kib / 1024))"
}

preflight() {
    require_systemd
    detect_distro
    require_package_manager
    require_sudo
    require_x86_64
    check_ports
    check_disk
}

# --- Étapes privilégiées --------------------------------------------------

# Annonce chaque étape qui touche au système, puis exécute une commande sudo
# séparée (jamais « sudo » pour tout le script).
privileged() {
    local description="$1"
    shift
    log "Étape privilégiée : $description"
    if ! sudo "$@"; then
        die 2 "échec de l'étape privilégiée : $description"
    fi
}

require_sudo() {
    command -v sudo >/dev/null 2>&1 \
        || die 1 "sudo est introuvable. Le Déploiement local l'utilise pour chaque étape privilégiée."
}

install_packages() {
    case "$DISTRO_FAMILY" in
        arch)
            privileged "installation des paquets système (portaudio, tzdata)" \
                pacman -S --needed --noconfirm portaudio tzdata
            ;;
        debian)
            privileged "mise à jour de l'index des paquets" \
                apt-get update
            privileged "installation des paquets système (libportaudio2, ca-certificates, tzdata)" \
                apt-get install -y --no-install-recommends libportaudio2 ca-certificates tzdata
            ;;
    esac
}

nologin_shell() {
    if [[ -x /usr/sbin/nologin ]]; then
        printf '%s\n' /usr/sbin/nologin
    else
        printf '%s\n' /sbin/nologin
    fi
}

ensure_system_user() {
    if ! getent group "$SYSTEM_GROUP" >/dev/null 2>&1; then
        privileged "création du groupe système $SYSTEM_GROUP" \
            groupadd --system "$SYSTEM_GROUP"
    else
        log "groupe système $SYSTEM_GROUP déjà présent"
    fi

    if ! getent passwd "$SYSTEM_USER" >/dev/null 2>&1; then
        local shell
        shell="$(nologin_shell)"
        privileged "création du compte système $SYSTEM_USER (home $STATE_DIR, shell $shell)" \
            useradd --system --gid "$SYSTEM_GROUP" --home-dir "$STATE_DIR" \
            --shell "$shell" --no-create-home "$SYSTEM_USER"
    else
        log "compte système $SYSTEM_USER déjà présent"
    fi
}

prepare_directories() {
    privileged "création de $ATHENA_ROOT, $RELEASES_DIR et $MODELS_DIR" \
        install -d -o root -g root -m 0755 "$ATHENA_ROOT" "$RELEASES_DIR" "$MODELS_DIR"
    privileged "création de $STATE_DIR, $LOG_DIR et $CACHE_DIR (propriétaire $SYSTEM_USER)" \
        install -d -o "$SYSTEM_USER" -g "$SYSTEM_GROUP" -m 0750 "$STATE_DIR" "$LOG_DIR" "$CACHE_DIR"
    privileged "création de $CONFIG_DIR" \
        install -d -o root -g root -m 0755 "$CONFIG_DIR"
}

launcher_contents() {
    cat <<'EOF'
#!/bin/sh
# Lanceur du Serveur Athena, pointé par l'unité systemd.
exec /opt/athena/current/venv/bin/python -m server "$@"
EOF
}

# Copie la version dans un répertoire de staging, déplace le cache de modèles
# vers le partage, puis bascule le répertoire final. Le venv est créé APRÈS le
# déplacement, pour que ses shebangs pointent le chemin définitif.
install_release() {
    local staging="${RELEASES_DIR}/.staging-${RELEASE_VERSION}"
    local target="${RELEASES_DIR}/${RELEASE_VERSION}"

    privileged "nettoyage d'un éventuel staging précédent" \
        rm -rf -- "$staging"
    privileged "préparation du staging de la version $RELEASE_VERSION" \
        install -d -m 0755 "$staging"
    privileged "copie des fichiers de la version $RELEASE_VERSION" \
        cp -a "${RELEASE_DIR}/." "$staging/"
    privileged "propriété root:root du programme" \
        chown -R root:root "$staging"
    privileged "retrait des permissions d'écriture de groupe et d'autres" \
        chmod -R go-w "$staging"

    # Le cache de modèles est partagé entre versions : on le déplace une fois
    # vers /opt/athena/models, puis on retire la copie propre à la version.
    if [[ -d "$staging/models" ]]; then
        if [[ ! -d "$MODELS_DIR" || -z "$(ls -A "$MODELS_DIR" 2>/dev/null)" ]]; then
            privileged "installation du cache de modèles partagé dans $MODELS_DIR" \
                cp -a "${staging}/models/." "$MODELS_DIR/"
        fi
        privileged "retrait de la copie de modèles propre à la version" \
            rm -rf -- "$staging/models"
    fi

    launcher_contents > "$WORK_DIR/athena-server"
    privileged "installation du lanceur bin/athena-server" \
        install -D -m 0755 "$WORK_DIR/athena-server" "$staging/bin/athena-server"

    privileged "publication du répertoire de version $RELEASE_VERSION" \
        rm -rf -- "$target"
    privileged "bascule du répertoire final vers $target" \
        mv -- "$staging" "$target"

    privileged "création de l'environnement Python $target/venv (hors ligne)" \
        "$target/python/bin/python3.12" -m venv "$target/venv" \
        || die 2 "création du venv impossible (ensurepip absent de l'interpréteur autonome ?)."
    privileged "installation du wheelhouse hors ligne (pip --no-index)" \
        "$target/venv/bin/python" -m pip install \
        --disable-pip-version-check --no-index --find-links "$target/wheelhouse" athena \
        || die 2 "installation du wheelhouse hors ligne impossible."
    privileged "retrait du wheelhouse après installation (le venv suffit)" \
        rm -rf -- "$target/wheelhouse"
}

switch_current() {
    local target="${RELEASES_DIR}/${RELEASE_VERSION}"
    local tmp_link="${RELEASES_DIR}/.current-$$"
    privileged "nettoyage d'un lien temporaire éventuel" \
        rm -f -- "$tmp_link"
    privileged "bascule atomique de $CURRENT_LINK vers $RELEASE_VERSION" \
        ln -sfn "$target" "$tmp_link"
    privileged "remplacement de $CURRENT_LINK" \
        mv -Tf -- "$tmp_link" "$CURRENT_LINK"
}

detect_timezone() {
    local timezone=""
    if [[ -r /etc/timezone ]]; then
        timezone="$(head -n 1 /etc/timezone 2>/dev/null || true)"
    fi
    if [[ -z "$timezone" ]] && command -v timedatectl >/dev/null 2>&1; then
        timezone="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    fi
    timezone="${timezone//[[:space:]]/}"
    if [[ -z "$timezone" || ! "$timezone" =~ ^[A-Za-z0-9_+\-/]+$ ]]; then
        timezone="UTC"
    fi
    printf '%s\n' "$timezone"
}

# Contenu du fichier d'orchestration. Fonction pure (aucune écriture) pour
# rester testable sans privilège.
env_contents() {
    local timezone
    timezone="$(detect_timezone)"
    cat <<EOF
# Athena — variables d'orchestration du Déploiement local.
# Écrit par install.sh ; les Réglages et Secrets vivent dans le magasin, pas ici.
TZ=$timezone
WS_HOST=127.0.0.1
WS_PORT=8765
ATHENA_WEBHOOK_ENABLED=1
ATHENA_WEBHOOK_HOST=127.0.0.1
ATHENA_WEBHOOK_PORT=8766
ATHENA_CONSOLE_ENABLED=1
ATHENA_CONSOLE_HOST=127.0.0.1
ATHENA_CONSOLE_PORT=8767
ATHENA_CONSOLE_STATIC_DIR=/opt/athena/current/web/dist
ATHENA_PLUGINS_DIR=/opt/athena/current/plugins
ATHENA_PLUGINS_STATE=/var/lib/athena/plugins.json
ATHENA_AUTH_DB=/var/lib/athena/auth.db
ATHENA_MEMORY_DB=/var/lib/athena/athena_memory.db
ATHENA_SETTINGS_DB=/var/lib/athena/settings.db
ATHENA_MASTER_KEY_FILE=/var/lib/athena/master.key
ATHENA_LOG_DIR=/var/log/athena
ATHENA_RESTART_ON_APPLY=1
ATHENA_RESTART_COMMAND=systemctl restart athena
HF_HOME=/opt/athena/models
HF_HUB_OFFLINE=1
HOME=/var/lib/athena
XDG_CACHE_HOME=/var/cache/athena
PYTHONUNBUFFERED=1
PYTHONDONTWRITEBYTECODE=1
EOF
}

# Template de l'unité système. Il est dupliqué à l'identique dans
# packaging/systemd/athena.service (testé), parce que l'archive de release ne
# contient que install.sh, pas le dossier packaging/.
unit_contents() {
    cat <<'ATHENA_UNIT'
[Unit]
Description=Athena — serveur vocal local
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=athena
Group=athena
WorkingDirectory=/var/lib/athena
EnvironmentFile=/etc/athena/athena.env
ExecStart=/opt/athena/current/bin/athena-server
Restart=always
RestartSec=5
TimeoutStopSec=30
UMask=0027
StateDirectory=athena
LogsDirectory=athena
CacheDirectory=athena
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
NoNewPrivileges=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictSUIDSGID=yes
RestrictRealtime=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
SystemCallFilter=@system-service

[Install]
WantedBy=multi-user.target
ATHENA_UNIT
}

write_env_file() {
    env_contents > "$WORK_DIR/athena.env"
    privileged "écriture de $ENV_FILE (0640 root:$SYSTEM_GROUP)" \
        install -D -m 0640 -o root -g "$SYSTEM_GROUP" "$WORK_DIR/athena.env" "$ENV_FILE"
}

write_unit_file() {
    unit_contents > "$WORK_DIR/athena.service"
    privileged "installation de l'unité $UNIT_FILE" \
        install -D -m 0644 -o root -g root "$WORK_DIR/athena.service" "$UNIT_FILE"
}

enable_and_start_service() {
    privileged "rechargement des unités systemd" \
        systemctl daemon-reload
    privileged "activation de $SERVICE_NAME au boot" \
        systemctl enable "$SERVICE_NAME"
    privileged "démarrage de $SERVICE_NAME" \
        systemctl restart "$SERVICE_NAME"
}

# --- Santé ----------------------------------------------------------------

http_get() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 2 "$url"
        return
    fi
    "$CURRENT_LINK/venv/bin/python" - "$url" <<'PY'
import sys
import urllib.request

with urllib.request.urlopen(sys.argv[1], timeout=2) as response:
    sys.stdout.write(response.read().decode("utf-8", "replace"))
PY
}

health_ok() {
    http_get "${CONSOLE_URL}/healthz" >/dev/null 2>&1
}

wait_for_health() {
    local deadline=$((SECONDS + 120))
    log "attente de ${CONSOLE_URL}/healthz (jusqu'à 120 s)"
    until health_ok; do
        if (( SECONDS >= deadline )); then
            warn "le service n'a pas répondu sur /healthz en 120 s."
            systemctl status "$SERVICE_NAME" --no-pager >&2 2>/dev/null || true
            journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 2>/dev/null || true
            die 2 "démarrage en échec : ${CONSOLE_URL}/healthz muet. Consultez « systemctl status $SERVICE_NAME » et « journalctl -u $SERVICE_NAME -f »."
        fi
        sleep 1
    done
    log "service sain : /healthz répond 200"
}

verify_spa() {
    local body
    body="$(http_get "${CONSOLE_URL}/" || true)"
    if [[ "$body" != *'id="root"'* ]]; then
        die 2 "la Console répond mais la SPA n'est pas servie sur ${CONSOLE_URL}/. Vérifiez ATHENA_CONSOLE_STATIC_DIR dans $ENV_FILE."
    fi
    log "SPA servie sur ${CONSOLE_URL}/"
}

installation_pending() {
    local body
    body="$(http_get "${CONSOLE_URL}/api/session" 2>/dev/null || true)"
    printf '%s' "$body" | grep -Eq '"setup_required"[[:space:]]*:[[:space:]]*true'
}

current_version() {
    [[ -L "$CURRENT_LINK" ]] || return 0
    local target
    target="$(readlink -- "$CURRENT_LINK" 2>/dev/null || true)"
    [[ -n "$target" ]] || return 0
    printf '%s\n' "${target##*/}"
}

service_active() {
    systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

# Version demandée explicitement, sans « latest » (qui n'engage aucune version).
requested_version() {
    local requested="${OPT_VERSION:-}"
    [[ -n "$requested" ]] || return 0
    [[ "${requested,,}" == "latest" ]] && return 0
    printf '%s\n' "${requested#[vV]}"
}

# Compare un tag demandé à la version de l'archive. Un tag absent ou « latest »
# accepte n'importe quelle version ; un préfixe « v » est toléré des deux côtés.
version_matches() {
    local requested="${1:-}"
    local actual="${2:-}"
    [[ -n "$requested" ]] || return 0
    [[ "${requested,,}" == "latest" ]] && return 0
    local left="${requested#[vV]}"
    local right="${actual#[vV]}"
    [[ "${left,,}" == "${right,,}" ]]
}

# --- Récapitulatif --------------------------------------------------------

print_summary() {
    local pending=0
    if installation_pending; then
        pending=1
    fi

    printf '\n'
    log "installation terminée"
    cat <<EOF

Console      : ${CONSOLE_URL}/
Version      : ${RELEASE_VERSION}
État         : ${STATE_DIR}
Journaux     : ${LOG_DIR}
Configuration: ${ENV_FILE}

Commandes utiles :
  systemctl status athena
  journalctl -u athena -f
  sudo systemctl restart athena

EOF

    if [[ "$pending" -eq 1 ]]; then
        cat <<EOF
L'Installation applicative n'est pas encore faite : ouvrez la Console
${CONSOLE_URL}/ pour créer le premier Compte. La clé maître y sera affichée
une seule fois — sauvegardez-la avec ${STATE_DIR}/settings.db.

EOF
    fi

    cat <<EOF
Sauvegarde : arrêtez le service, puis sauvegardez ${STATE_DIR} en entier
(les bases et ${STATE_DIR}/master.key doivent voyager ensemble).
EOF
}

# --- Orchestration de l'installation -------------------------------------

install_server() {
    install_packages
    ensure_system_user
    prepare_directories
    install_release
    switch_current
    write_env_file
    write_unit_file
    enable_and_start_service
}

# --- Points d'extension des tickets suivants (#220 à #223) ----------------

install_client() {
    die 2 "l'installation du client desktop n'est pas encore disponible (ticket #220). Rien n'a été modifié pour le client."
}

run_console_mode() {
    die 2 "le mode Console guidé n'est pas encore disponible (ticket #221)."
}

run_headless_mode() {
    die 2 "le mode --headless n'est pas encore disponible (ticket #222)."
}

uninstall() {
    die 2 "la désinstallation (« --uninstall ») n'est pas encore implémentée (ticket #223). Rien n'a été modifié."
}

purge() {
    die 2 "la purge (« --purge ») n'est pas encore implémentée (ticket #223). Rien n'a été modifié."
}

# --- Archive (héritée du squelette #218) ---------------------------------

download_file() {
    local url="$1"
    local destination="$2"
    local tmp_destination="${destination}.part"

    if command -v curl >/dev/null 2>&1; then
        if ! curl --fail --silent --show-error --location \
            --retry 3 --retry-delay 2 --connect-timeout 20 \
            --output "$tmp_destination" "$url"; then
            rm -f -- "$tmp_destination"
            return 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        if ! wget --quiet --tries=3 --timeout=20 \
            --output-document="$tmp_destination" "$url"; then
            rm -f -- "$tmp_destination"
            return 1
        fi
    else
        die 1 "ni curl ni wget n'est disponible pour télécharger l'archive."
    fi

    mv -- "$tmp_destination" "$destination"
}

default_archive_url() {
    if [[ -n "$OPT_VERSION" ]]; then
        printf '%s/download/%s/%s\n' "$RELEASES_BASE_URL" "$OPT_VERSION" "$ASSET_NAME"
    else
        printf '%s/latest/download/%s\n' "$RELEASES_BASE_URL" "$ASSET_NAME"
    fi
}

# Choisit l'archive (URL téléchargée ou chemin local) et le SHA256SUMS voisin.
resolve_archive() {
    local source_url=""
    local archive_name=""

    mkdir -p -- "$WORK_DIR"

    if [[ -z "$OPT_ARCHIVE" ]]; then
        source_url="$(default_archive_url)"
    elif [[ "$OPT_ARCHIVE" =~ ^https?:// ]]; then
        source_url="$OPT_ARCHIVE"
    fi

    if [[ -n "$source_url" ]]; then
        archive_name="$(basename -- "${source_url%%\?*}")"
        [[ -n "$archive_name" ]] || die 1 "URL d'archive invalide : $source_url"
        ARCHIVE_PATH="$WORK_DIR/$archive_name"
        MANIFEST_PATH="$WORK_DIR/$MANIFEST_NAME"

        log "téléchargement de l'archive : $source_url"
        download_file "$source_url" "$ARCHIVE_PATH" \
            || die 1 "téléchargement impossible : $source_url"

        local manifest_url="${source_url%/*}/$MANIFEST_NAME"
        log "téléchargement des sommes : $manifest_url"
        download_file "$manifest_url" "$MANIFEST_PATH" \
            || die 1 "téléchargement du fichier $MANIFEST_NAME impossible : $manifest_url"
    else
        [[ -e "$OPT_ARCHIVE" ]] || die 1 "archive introuvable : $OPT_ARCHIVE"
        [[ -f "$OPT_ARCHIVE" ]] || die 1 "l'archive n'est pas un fichier : $OPT_ARCHIVE"
        [[ -r "$OPT_ARCHIVE" ]] || die 1 "archive illisible : $OPT_ARCHIVE"

        ARCHIVE_PATH="$(cd -- "$(dirname -- "$OPT_ARCHIVE")" && pwd)/$(basename -- "$OPT_ARCHIVE")"
        MANIFEST_PATH="$(dirname -- "$ARCHIVE_PATH")/$MANIFEST_NAME"
        [[ -f "$MANIFEST_PATH" ]] \
            || die 1 "fichier $MANIFEST_NAME introuvable à côté de l'archive ($MANIFEST_PATH)."
    fi
}

sha256_of() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 -- "$file" | awk '{print $1}'
    else
        die 1 "ni sha256sum ni shasum n'est disponible pour vérifier l'archive."
    fi
}

# Compare l'empreinte de l'archive à la ligne correspondante de SHA256SUMS.
verify_sha256() {
    local archive_name expected actual
    archive_name="$(basename -- "$ARCHIVE_PATH")"

    expected="$(awk -v name="$archive_name" '
        $2 == name || $2 == "*" name { print tolower($1); exit }
    ' "$MANIFEST_PATH")"

    [[ -n "$expected" ]] \
        || die 1 "aucune somme SHA-256 pour « $archive_name » dans $MANIFEST_PATH."

    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] \
        || die 1 "somme SHA-256 illisible pour « $archive_name » dans $MANIFEST_PATH."

    actual="$(sha256_of "$ARCHIVE_PATH" | tr 'A-F' 'a-f')"

    if [[ "$expected" != "$actual" ]]; then
        die 1 "somme SHA-256 invalide pour « $archive_name » (attendu $expected, obtenu $actual). L'archive est corrompue ou n'est pas celle publiée : abandon avant toute extraction."
    fi
}

extract_archive() {
    EXTRACT_DIR="$WORK_DIR/extract"
    mkdir -p -- "$EXTRACT_DIR"

    log "extraction de l'archive"
    tar -xzf "$ARCHIVE_PATH" -C "$EXTRACT_DIR" \
        || die 2 "extraction impossible : $ARCHIVE_PATH"

    RELEASE_DIR="$EXTRACT_DIR/athena"
    [[ -d "$RELEASE_DIR" ]] \
        || die 2 "archive invalide : le répertoire racine « athena/ » est absent."
    [[ -f "$RELEASE_DIR/VERSION" ]] \
        || die 2 "archive invalide : le fichier athena/VERSION est absent."
}

read_version() {
    RELEASE_VERSION="$(tr -d '[:space:]' < "$RELEASE_DIR/VERSION")"
    [[ -n "$RELEASE_VERSION" ]] \
        || die 2 "archive invalide : athena/VERSION est vide."
    log "version détectée : $RELEASE_VERSION"
}

# Lit VERSION directement dans le tarball vérifié, sans extraire les 500 Mo :
# c'est ce qui rend un re-run « même version » réellement sans réextraction.
read_version_from_archive() {
    RELEASE_VERSION="$(tar -xzOf "$ARCHIVE_PATH" athena/VERSION 2>/dev/null | tr -d '[:space:]' || true)"
    [[ -n "$RELEASE_VERSION" ]] \
        || die 2 "archive invalide : athena/VERSION est absent ou vide."
}

# --- Entrée ---------------------------------------------------------------

main() {
    parse_args "$@"

    if [[ $OPT_HELP -eq 1 ]]; then
        usage
        exit 0
    fi

    require_not_root

    if [[ $OPT_UNINSTALL -eq 1 ]]; then
        uninstall
    fi

    if [[ $OPT_PURGE -eq 1 ]]; then
        require_terminal
        purge
    fi

    preflight

    if [[ $OPT_HEADLESS -eq 1 ]]; then
        log "mode --headless : le parcours guidé au terminal arrive avec #222 ; le Serveur est installé normalement."
    fi

    # No-op immédiat quand une version explicite est déjà active : inutile de
    # télécharger et d'extraire 500 Mo pour le constater.
    local requested current
    requested="$(requested_version)"
    current="$(current_version)"
    if [[ -n "$requested" && -n "$current" && "$requested" == "$current" ]] \
        && service_active; then
        RELEASE_VERSION="$current"
        log "version $RELEASE_VERSION déjà installée et active : rien à réinstaller"
        wait_for_health
        verify_spa
        print_summary
        exit 0
    fi

    WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/athena-install.XXXXXX")" \
        || die 1 "impossible de créer un répertoire de travail temporaire."

    resolve_archive
    verify_sha256
    log "somme SHA-256 vérifiée : $(basename -- "$ARCHIVE_PATH")"

    # Lire VERSION dans le tarball permet d'éviter l'extraction sur un re-run.
    read_version_from_archive
    log "version détectée : $RELEASE_VERSION"

    if ! version_matches "$OPT_VERSION" "$RELEASE_VERSION"; then
        die 1 "la version demandée « $OPT_VERSION » ne correspond pas à VERSION de l'archive (« $RELEASE_VERSION »). Aucun fichier n'a été installé."
    fi

    # No-op quand l'archive « latest » contient déjà la version active.
    current="$(current_version)"
    if [[ -n "$current" && "$current" == "$RELEASE_VERSION" ]] && service_active; then
        log "version $RELEASE_VERSION déjà installée et active : rien à réinstaller"
        wait_for_health
        verify_spa
        print_summary
        exit 0
    fi

    extract_archive
    read_version

    install_server
    wait_for_health
    verify_spa
    print_summary
}

# Guard de sourcing. `curl … | bash` laisse BASH_SOURCE[0] vide : sous
# `set -u`, nounset est désactivé le temps de lire le tableau, puis rétabli.
set +u
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    _athena_run_main=1
elif [[ -z "${BASH_SOURCE[0]}" ]]; then
    # Exécution par un tube : $0 vaut « bash », BASH_SOURCE[0] est vide.
    _athena_run_main=1
else
    _athena_run_main=0
fi
set -u

if [[ "$_athena_run_main" -eq 1 ]]; then
    main "$@"
fi
