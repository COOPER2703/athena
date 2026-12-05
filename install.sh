#!/usr/bin/env bash
#
# Installateur d'Athena — Déploiement local, Serveur et client desktop (#219/#220).
#
# Ce script installe et active le Serveur sur Arch, Debian 13 et Ubuntu 24.04 :
# il vérifie le système avant toute écriture, propose le choix « Serveur seul »
# ou « Serveur + client desktop de cette machine », crée le Compte système
# `athena`, installe la version derrière `/opt/athena/current`, écrit la
# configuration d'orchestration, installe l'unité systemd sandboxée et la
# démarre. Le client retenu est installé sous l'Utilisateur, dans une unité
# `systemd --user` sandboxée, avec un fichier de couplage privé.
#
# Le mode Console guidé (#221) est le mode par défaut : après un démarrage sain,
# il ouvre la Console, attend la fin de l'Installation (Entrée ou 30 minutes au
# plus) puis ouvre la page du client et rappelle où créer un Jeton. Le mode
# `--headless` (#222) fait tout au terminal, sans navigateur : setup ou login,
# clé maître affichée une seule fois, clé Gemini facultative, puis forge et
# écriture du Jeton du client local. Le cycle de vie (#223) complète le tout :
# mise à jour par relance et bascule atomique de `current`, `--uninstall` qui
# conserve l'état et `--purge` après confirmation tapée en toutes lettres.
# La collecte de l'archive, la somme SHA-256, l'extraction et la lecture de
# `VERSION` viennent du squelette #218 et restent utilisables.
#
# Codes de sortie (décision figée du déploiement local) :
#   0    succès (service sain, Installation complète ou explicitement passée)
#   1    pré-vérification refusée (root, terminal, archive, somme, distribution,
#        ports, disque, systemd) — et purge refusée (confirmation différente
#        de « PURGE », rien n'a été modifié)
#   2    échec d'installation (extraction, venv, unité, démarrage) ou de
#        désinstallation/purge (suppression impossible)
#   3    Installation incomplète mais service sain (clé Gemini refusée ou
#        absente, attente Console expirée)
#   130  interruption Ctrl-C (services laissés actifs, annoncé)
#
# Toute invite est lue sur /dev/tty : le script peut arriver par un tube
# (`curl … | bash`).

set -Eeuo pipefail

# SC2155 : les `local x="$(…)"` ci-dessous ne masquent aucun échec utile ;
# chaque commande dont le statut compte est testée explicitement.
# SC2329 : certaines aides ne sont appelées que par un mode (Console, headless,
# cycle de vie), donc pas sur tous les chemins visibles par shellcheck.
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
# URL ouverte dans le navigateur : le contrat du mode Console nomme « localhost »,
# que le navigateur résout vers la boucle locale (le serveur, lui, est joint par
# 127.0.0.1 pour les contrôles de santé).
readonly CONSOLE_BROWSER_URL="http://localhost:8767"
readonly CLIENT_SERVICE_NAME="athena-client.service"
readonly CLIENT_PAGE_URL="http://127.0.0.1:8768"
readonly CLIENT_SERVER_URL="ws://127.0.0.1:8765"
readonly CLIENT_TOKEN_NAME="athena-local-client"
readonly MIN_FREE_KIB=$((2 * 1024 * 1024))      # 2 Gio sur /opt et /var
readonly MIN_FREE_TMP_KIB=$((3 * 1024 * 1024))  # 3 Gio dans TMPDIR (extraction)

readonly MANAGED_PORTS=(8765 8766 8767 8768)

OPT_HELP=0
OPT_HEADLESS=0
OPT_UNINSTALL=0
OPT_PURGE=0
OPT_VERSION=""
OPT_ARCHIVE=""

# Menu initial (#220) : 0 = Serveur seul, 1 = Serveur + client desktop.
WANT_CLIENT=0
CLIENT_INSTALLED=0
CLIENT_STARTED=0
CLIENT_TOKEN_WRITTEN=0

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

Par défaut, le mode Console ouvre http://localhost:8767 dès que le service est
sain, attend la fin de l'Installation (Entrée ou 30 minutes au plus), puis
ouvre la page du client s'il est installé et rappelle où créer un Jeton.

Avec --headless, tout se fait au terminal, sans navigateur : création du Compte
ou connexion, clé maître affichée une seule fois, clé Gemini facultative, puis
Jeton du client local forgé et écrit dans son fichier de couplage. Une clé
Gemini refusée laisse l'Installation incomplète et sort en code 3.

Options :
  --headless             Tout faire dans le terminal, sans navigateur.
  --version <tag>        Version à installer (artefact à nom fixe sous releases/download/<tag>).
  --archive <chemin|url> Archive de release locale ou URL (sinon : dernière release).
  --uninstall            Désinstaller le programme et les unités en conservant l'état,
                         les journaux et le Compte système.
  --purge                Tout supprimer (programme, unités, état, journaux, cache,
                         Compte système) après confirmation explicitement tapée « PURGE ».
  --help                 Afficher cette aide et quitter.

Relancer avec une nouvelle --version (ou une autre archive) installe la nouvelle
version dans releases/<version>, bascule « current » atomiquement, recharge
systemd et redémarre le service en conservant l'ancienne version pour un retour
manuel. Relancer la même version active est un no-op.

--uninstall et --purge s'exécutent avant les pré-vérifications de distribution,
de ports et d'espace disque : une machine déjà démontée peut être nettoyée.
Une purge dont la confirmation n'est pas exactement « PURGE » ne modifie rien
et sort en code 1.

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
  1    pré-vérification refusée, ou purge refusée (confirmation différente de PURGE)
  2    échec d'installation, de désinstallation ou de purge
  3    Installation incomplète mais service sain
  130  interruption Ctrl-C
EOF
}

# --- Menu initial (#220) --------------------------------------------------

menu_contents() {
    cat <<'EOF'
Fonctionnalités à installer sur cette machine :

  1) Serveur seul
  2) Serveur + client desktop de cette machine

Le client desktop ajoute le micro, la Veille et la page locale de couplage
(http://127.0.0.1:8768) dans votre session graphique. Choisissez 1 sur un
poste sans micro ou sans session de bureau.
EOF
}

# menu_choice_to_client <réponse> — imprime 0 (Serveur seul) ou 1 (avec client).
# Une réponse vide vaut 1 (Serveur seul, le défaut). Rend 1 sans rien écrire si
# le choix est invalide : le menu peut alors redemander.
menu_choice_to_client() {
    local choice="${1:-}"
    choice="${choice//[[:space:]]/}"
    case "$choice" in
        ""|1) printf '0\n' ;;
        2) printf '1\n' ;;
        *) return 1 ;;
    esac
}

# Lit le choix sur /dev/tty, le valide et fixe WANT_CLIENT. Le menu s'affiche
# après les pré-vérifications et avant toute écriture. Un mode non interactif
# est interdit (#217) : sans terminal de contrôle (tube, CI), le menu refuse au
# lieu de choisir un défaut silencieux.
choose_installation() {
    if ! ( exec </dev/tty ) 2>/dev/null; then
        die 1 "aucun terminal interactif (/dev/tty) : le menu d'installation exige un terminal. Relancez depuis un terminal ; aucune installation n'a été modifiée."
    fi

    local response selected
    while true; do
        menu_contents > /dev/tty
        printf '\nChoix [1] : ' > /dev/tty
        if ! IFS= read -r response < /dev/tty; then
            die 1 "lecture du menu interrompue : aucun choix n'a été enregistré."
        fi
        if selected="$(menu_choice_to_client "$response")"; then
            WANT_CLIENT="$selected"
            break
        fi
        printf 'Choix invalide « %s » : tapez 1 ou 2.\n' "$response" > /dev/tty
    done

    if [[ "$WANT_CLIENT" -eq 1 ]]; then
        log "choix : Serveur + client desktop de cette machine"
    else
        log "choix : Serveur seul"
    fi
}

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}

on_interrupt() {
    printf '\nInterruption : les services déjà installés restent actifs.\n' >&2
    printf "Relancez install.sh quand vous voulez ; l'état et les journaux sont intacts.\n" >&2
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

# PID qui écoutent sur un port TCP, d'après `ss -p` (processus visibles de
# l'utilisateur courant). Vide si `ss` ne peut pas les nommer.
listening_pids() {
    local port="$1"
    ss -ltnpH "sport = :${port}" 2>/dev/null \
        | grep -o 'pid=[0-9]*' \
        | cut -d= -f2 \
        | sort -u \
        || true
}

# Vrai quand le port est tenu par le client desktop de l'utilisateur courant.
# C'est le cas d'un re-run ou d'une mise à jour lancés depuis un TTY/SSH sans
# bus de session : `systemctl --user` échoue alors que le client tourne. On
# n'accepte que le processus de cet utilisateur dont la ligne de commande est
# bien le client, jamais un écouteur quelconque sur 8768.
port_held_by_current_client() {
    local port="$1" pid uid cmd
    for pid in $(listening_pids "$port"); do
        uid="$(ps -o uid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
        [[ -n "$uid" && "$uid" == "$(id -u)" ]] || continue
        cmd="$(ps -o args= -p "$pid" 2>/dev/null || true)"
        case "$cmd" in
            *"-m client"*|*athena-client*) return 0 ;;
        esac
    done
    return 1
}

# Refuse un port tenu par un autre processus, mais accepte ceux déjà tenus par
# le service qui les possède : c'est ce qui rend un re-run un no-op.
# 8765-8767 sont les Surfaces du Serveur (`athena.service`) ; 8768 est la page
# du client, tenue par `athena-client.service` dans le gestionnaire --user de
# l'utilisateur courant. Un Serveur actif ne réserve donc pas 8768.
check_ports() {
    command -v ss >/dev/null 2>&1 \
        || die 1 "ss (iproute2) est introuvable : impossible de vérifier les ports 8765 à 8768."

    local listening
    listening="$(ss -ltn 2>/dev/null || true)"
    [[ -n "$listening" ]] || die 1 "ss n'a rendu aucune écoute : impossible de vérifier les ports."

    local athena_active=0 client_active=0
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
        athena_active=1
    fi
    if systemctl --user is-active --quiet "${CLIENT_SERVICE_NAME%.service}" 2>/dev/null; then
        client_active=1
    fi

    local port busy=""
    for port in "${MANAGED_PORTS[@]}"; do
        if printf '%s\n' "$listening" | awk 'NR > 1 { print $4 }' | grep -Eq "[:.]${port}\$"; then
            local owned=0
            case "$port" in
                8765|8766|8767) [[ "$athena_active" -eq 1 ]] && owned=1 ;;
                8768)
                    [[ "$client_active" -eq 1 ]] && owned=1
                    if [[ "$owned" -eq 0 ]] && port_held_by_current_client "$port"; then
                        owned=1
                    fi
                    ;;
            esac
            if [[ "$owned" -eq 1 ]]; then
                log "port $port déjà tenu par son service actif (re-run accepté)"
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

# Au moins 2 Gio libres pour l'installation et l'état, et 3 Gio dans TMPDIR :
# l'archive est téléchargée et extraite dans `${TMPDIR:-/tmp}`, pas dans /opt
# ni /var. Quand /opt et /var partagent un système de fichiers, un seul pool
# les sert : il est vérifié une fois contre le seuil, pas deux (on n'exige pas
# 4 Gio par double comptage).
check_disk() {
    local tmp_dir="${TMPDIR:-/tmp}"
    local tmp_free
    [[ -d "$tmp_dir" ]] \
        || die 1 "répertoire temporaire introuvable : $tmp_dir. Définissez TMPDIR sur un répertoire existant ou laissez le défaut /tmp. Aucun fichier n'a été modifié."
    tmp_free="$(free_kib "$tmp_dir")"
    [[ "$tmp_free" =~ ^[0-9]+$ ]] \
        || die 1 "impossible de lire l'espace libre dans le répertoire temporaire $tmp_dir."
    if (( tmp_free < MIN_FREE_TMP_KIB )); then
        die 1 "espace disque insuffisant dans le répertoire temporaire $tmp_dir : $(human_kib "$tmp_free") libres, 3 Gio requis pour télécharger et extraire l'archive. Aucun fichier n'a été modifié."
    fi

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

# Variante non fatale, réservée au cycle de vie : une désinstallation doit
# rester idempotente sur une machine où le service, l'unité ou le Compte ne
# sont déjà plus là. L'étape est annoncée comme les autres.
privileged_soft() {
    local description="$1"
    shift
    log "Étape privilégiée : $description"
    if ! sudo "$@"; then
        warn "étape non aboutie (poursuite) : $description"
        return 1
    fi
}

# Variante qui rend le statut sans sortir : l'appelant peut restaurer l'état
# antérieur (par exemple l'ancienne version d'une release) avant d'annoncer
# l'échec. L'étape est annoncée comme les autres.
privileged_status() {
    local description="$1"
    shift
    log "Étape privilégiée : $description"
    sudo "$@"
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

client_launcher_contents() {
    cat <<'EOF'
#!/bin/sh
# Lanceur du client desktop Athena, pointé par l'unité systemd --user.
exec /opt/athena/current/venv/bin/python -m client "$@"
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

    client_launcher_contents > "$WORK_DIR/athena-client"
    privileged "installation du lanceur bin/athena-client" \
        install -D -m 0755 "$WORK_DIR/athena-client" "$staging/bin/athena-client"

    # Une version déjà présente (re-run de la même version alors que le
    # service est arrêté, réinstallation d'une version conservée) est mise de
    # côté par un renommage, jamais supprimée avant que la nouvelle soit
    # complète. Si le venv ou le wheelhouse échoue, l'ancienne est restaurée :
    # `current` ne reste pas cassé.
    local backup="${RELEASES_DIR}/.previous-${RELEASE_VERSION}-$$"
    local had_previous=0
    if [[ -e "$target" ]]; then
        privileged "mise de côté de la version existante $RELEASE_VERSION" \
            mv -- "$target" "$backup"
        had_previous=1
    fi
    if ! privileged_status "bascule du répertoire final vers $target" \
        mv -- "$staging" "$target"; then
        if (( had_previous == 1 )); then
            privileged_soft "restauration de la version précédente $RELEASE_VERSION" \
                mv -- "$backup" "$target" || true
        fi
        die 2 "publication du répertoire de version $RELEASE_VERSION impossible."
    fi

    if ! privileged_status "création de l'environnement Python $target/venv (hors ligne)" \
        "$target/python/bin/python3.12" -m venv "$target/venv"; then
        privileged_soft "retrait du répertoire incomplet $target" \
            rm -rf -- "$target" || true
        if (( had_previous == 1 )); then
            privileged_soft "restauration de la version précédente $RELEASE_VERSION" \
                mv -- "$backup" "$target" || true
        fi
        die 2 "création du venv impossible (ensurepip absent de l'interpréteur autonome ?)."
    fi
    # `--ignore-requires-python` couvre `backports-strenum`, wheel purement
    # Python déclaré `< 3.11` par ai-edge-litert mais présent dans le lock 3.12.
    if ! privileged_status "installation du wheelhouse hors ligne (pip --no-index)" \
        "$target/venv/bin/python" -m pip install \
        --disable-pip-version-check --ignore-requires-python \
        --no-index --find-links "$target/wheelhouse" athena; then
        privileged_soft "retrait du répertoire incomplet $target" \
            rm -rf -- "$target" || true
        if (( had_previous == 1 )); then
            privileged_soft "restauration de la version précédente $RELEASE_VERSION" \
                mv -- "$backup" "$target" || true
        fi
        die 2 "installation du wheelhouse hors ligne impossible."
    fi
    privileged "retrait du wheelhouse après installation (le venv suffit)" \
        rm -rf -- "$target/wheelhouse"
    if (( had_previous == 1 )); then
        privileged "retrait de la version précédente mise de côté" \
            rm -rf -- "$backup"
    fi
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

# Template de l'unité utilisateur. Dupliqué à l'identique dans
# packaging/systemd/athena-client.service (testé) : l'archive ne contient que
# install.sh, pas le dossier packaging/.
client_unit_contents() {
    cat <<'ATHENA_CLIENT_UNIT'
[Unit]
Description=Athena — client desktop (micro, Veille, page de couplage)
PartOf=graphical-session.target
After=graphical-session.target

[Service]
Type=simple
WorkingDirectory=%t
ExecStart=/opt/athena/current/bin/athena-client
Environment=ATHENA_CLIENT_CONFIG=%h/.config/athena/client.json
Restart=always
RestartSec=2
UMask=0077
ProtectSystem=strict
ProtectHome=yes
BindPaths=-%h/.config/athena
ReadWritePaths=-%h/.config/athena
PrivateTmp=yes
NoNewPrivileges=yes
RestrictAddressFamilies=AF_UNIX AF_INET
SystemCallFilter=@system-service
RestrictNamespaces=yes
LockPersonality=yes

[Install]
WantedBy=graphical-session.target
ATHENA_CLIENT_UNIT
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
    local pending=0 coupling_note="(URL seule, aucun Jeton)"
    if installation_pending; then
        pending=1
    fi
    if [[ "$CLIENT_TOKEN_WRITTEN" -eq 1 ]]; then
        coupling_note="(URL et Jeton, jamais réaffiché)"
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

    if [[ "$CLIENT_INSTALLED" -eq 1 ]]; then
        cat <<EOF
Client desktop : ${CLIENT_SERVICE_NAME} (systemd --user)
Couplage       : ${HOME}/.config/athena/client.json ${coupling_note}
Page locale    : ${CLIENT_PAGE_URL}/
EOF
        if [[ "$CLIENT_STARTED" -eq 1 ]]; then
            cat <<EOF
État client    : démarré dans la session graphique courante
EOF
        else
            cat <<EOF
État client    : installé et activé ; démarrera à la prochaine ouverture de session
EOF
        fi
        if [[ "$CLIENT_TOKEN_WRITTEN" -ne 1 ]]; then
            cat <<EOF

Créer un Jeton : Console → Réglages → Jetons d'accès, puis collez-le dans la page.
EOF
        fi
        cat <<EOF
Commandes utiles :
  systemctl --user status athena-client
  journalctl --user -u athena-client -f

EOF
    fi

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

# Tronc commun du parcours normal et des no-op : santé, SPA, puis le mode
# choisi. Le mode Console est le défaut (#221) : il ouvre la Console avant
# toute installation du client, puis c'est `run_console_mode` qui installe le
# client retenu après l'attente. `--headless` (#222) fait toute l'Installation
# au terminal et ne passe jamais par `run_console_mode`.
finish_installation() {
    wait_for_health
    verify_spa
    if [[ $OPT_HEADLESS -eq 1 ]]; then
        local status=0
        run_headless_mode || status=$?
        print_summary
        exit "$status"
    fi
    run_console_mode
}

# --- Client desktop (#220) ------------------------------------------------

client_config_dir() {
    printf '%s\n' "$HOME/.config/athena"
}

client_unit_dir() {
    printf '%s\n' "$HOME/.config/systemd/user"
}

# Fichier de couplage du mode Console : l'URL seule. Le Jeton se colle depuis
# les Réglages (mode Console) ; `--headless` (#222) l'écrira lui-même.
client_coupling_contents() {
    cat <<EOF
{
  "server_url": "${CLIENT_SERVER_URL}"
}
EOF
}

# Crée le fichier de couplage privé (dossier 0700, fichier 0600). Un fichier
# déjà présent est conservé : un re-run ne doit pas effacer un Jeton collé.
write_client_coupling() {
    local dir file
    dir="$(client_config_dir)"
    file="$dir/client.json"

    if [[ -e "$file" ]]; then
        log "fichier de couplage déjà présent, conservé : $file"
        return 0
    fi

    atomic_private_file "$file" client_coupling_contents
    log "fichier de couplage créé (URL seule, aucun Jeton) : $file"
}

install_client_launcher() {
    local launcher="${CURRENT_LINK}/bin/athena-client"
    if [[ -x "$launcher" ]]; then
        log "lanceur bin/athena-client déjà présent"
        return 0
    fi
    client_launcher_contents > "$WORK_DIR/athena-client"
    privileged "installation du lanceur bin/athena-client" \
        install -D -m 0755 "$WORK_DIR/athena-client" "$launcher"
}

write_client_unit() {
    local dir temporary
    dir="$(client_unit_dir)"
    mkdir -p -- "$dir"
    temporary="$dir/.athena-client.service.$$"
    client_unit_contents > "$temporary"
    chmod 0644 "$temporary"
    mv -- "$temporary" "$dir/$CLIENT_SERVICE_NAME"
    log "unité client installée : $dir/$CLIENT_SERVICE_NAME"
}

# Active l'unité au prochain graphical-session.target. Quand le gestionnaire
# systemd --user n'est pas joignable, le lien symbolique équivalent est créé
# directement, pour que l'unité reste enabled sans session ouverte.
enable_client_unit() {
    local wants
    if systemctl --user daemon-reload >/dev/null 2>&1 \
        && systemctl --user enable "$CLIENT_SERVICE_NAME" >/dev/null 2>&1; then
        log "unité client activée sur graphical-session.target"
        return 0
    fi
    warn "systemctl --user indisponible : activation du client par lien symbolique."
    wants="$(client_unit_dir)/graphical-session.target.wants"
    mkdir -p -- "$wants"
    ln -sfn "../$CLIENT_SERVICE_NAME" "$wants/$CLIENT_SERVICE_NAME"
}

has_graphical_session() {
    [[ -n "${XDG_RUNTIME_DIR:-}" ]] || return 1
    [[ -n "${WAYLAND_DISPLAY:-}" || -n "${DISPLAY:-}" ]] || return 1
    local state
    state="$(systemctl --user is-system-running 2>/dev/null || true)"
    case "$state" in
        running|degraded) return 0 ;;
        *) return 1 ;;
    esac
}

# Un micro réel demande un nœud /dev/snd ET un serveur audio qui répond. Dans
# un conteneur, l'un ou l'autre manque : l'avertissement est alors attendu,
# sans refuser l'installation.
microphone_available() {
    [[ -d /dev/snd ]] || return 1
    if command -v pactl >/dev/null 2>&1 && pactl info >/dev/null 2>&1; then
        return 0
    fi
    if command -v wpctl >/dev/null 2>&1 && wpctl status >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

check_microphone() {
    if microphone_available; then
        log "micro détecté : Veille et push-to-talk disponibles"
        return 0
    fi
    warn "aucun micro utilisable détecté : la Veille sera indisponible ; le push-to-talk et la page de couplage restent utilisables."
    return 0
}

# Attend la page locale de couplage et signale l'absence de Jeton en mode
# Console. Un échec n'est pas fatal : l'unité reste installée et redémarre.
wait_for_client_page() {
    local deadline body
    deadline=$((SECONDS + 30))
    while (( SECONDS < deadline )); do
        body="$(http_get "${CLIENT_PAGE_URL}/api/state" 2>/dev/null || true)"
        if [[ -n "$body" ]]; then
            log "page de couplage saine : ${CLIENT_PAGE_URL}/"
            if printf '%s' "$body" | grep -Eq '"token_configured"[[:space:]]*:[[:space:]]*false'; then
                log "aucun Jeton configuré : il se colle depuis la Console (Réglages → Jetons d'accès)"
            fi
            return 0
        fi
        sleep 1
    done
    warn "la page de couplage n'a pas répondu sur ${CLIENT_PAGE_URL}/ en 30 s."
    return 1
}

install_client() {
    log "installation du client desktop de cette machine"
    install_client_launcher
    check_microphone
    write_client_coupling
    write_client_unit
    enable_client_unit

    CLIENT_INSTALLED=1
    CLIENT_STARTED=0

    if ! has_graphical_session; then
        log "aucune session graphique détectée : l'unité client est installée et activée ; elle démarrera à la prochaine ouverture de session."
        return 0
    fi

    log "session graphique détectée : démarrage de $CLIENT_SERVICE_NAME"
    if systemctl --user start "$CLIENT_SERVICE_NAME"; then
        CLIENT_STARTED=1
        wait_for_client_page || true
    else
        warn "démarrage de $CLIENT_SERVICE_NAME impossible ; il démarrera à la prochaine ouverture de session."
    fi
}

# --- Mode Console guidé (#221) --------------------------------------------

# Durées du mode Console. Les variables d'environnement existent pour que le
# harnais puisse exercer la boucle sans attendre trente minutes ; les valeurs
# par défaut sont le contrat : sondage toutes les 2 s, 30 min au plus.
console_timeout_seconds() {
    printf '%s\n' "${ATHENA_CONSOLE_TIMEOUT_SECONDS:-1800}"
}

console_poll_seconds() {
    printf '%s\n' "${ATHENA_CONSOLE_POLL_SECONDS:-2}"
}

# Ouvre une URL sans bloquer le script : xdg-open, puis $BROWSER, puis un
# simple message. Rend 1 quand aucun navigateur n'est disponible, pour que
# l'appelant puisse continuer quand même.
open_url() {
    local url="$1"
    if command -v xdg-open >/dev/null 2>&1; then
        xdg-open "$url" >/dev/null 2>&1 &
        disown 2>/dev/null || true
        log "navigateur : $url (xdg-open)"
        return 0
    fi
    if [[ -n "${BROWSER:-}" ]]; then
        # shellcheck disable=SC2086 # $BROWSER peut porter « programme --option ».
        $BROWSER "$url" >/dev/null 2>&1 &
        disown 2>/dev/null || true
        log "navigateur : $url (\$BROWSER)"
        return 0
    fi
    log "ouvrez cette adresse dans votre navigateur : $url"
    return 1
}

# Vrai si l'Installation applicative est complète (Compte + clé Gemini
# utilisable), d'après la route publique /api/session.
installation_complete() {
    local body
    body="$(http_get "${CONSOLE_URL}/api/session" 2>/dev/null || true)"
    printf '%s' "$body" | tr -d '\r\n' \
        | grep -Eq '"installation_complete"[[:space:]]*:[[:space:]]*true'
}

tty_available() {
    ( exec </dev/tty ) 2>/dev/null
}

# Lit une ligne sur /dev/tty sans bloquer plus longtemps que le pas de
# sondage. Rend 0 dès qu'Entrée (ou n'importe quelle ligne) est reçue.
console_enter_pressed() {
    local poll="${1:-$(console_poll_seconds)}"
    IFS= read -r -t "$poll" _ < /dev/tty
}

# Attend la fin de l'Installation : complète, Entrée sur /dev/tty, ou délai
# maximal. Rend 0 (complète ou passée explicitement) ou 3 (délai expiré).
wait_for_installation() {
    local timeout poll deadline minutes
    timeout="$(console_timeout_seconds)"
    poll="$(console_poll_seconds)"
    deadline=$((SECONDS + timeout))
    minutes=$((timeout / 60))
    if (( minutes < 1 )); then
        minutes=1
    fi

    if installation_complete; then
        log "Installation déjà complète : aucune attente."
        return 0
    fi

    log "attente de la fin de l'Installation (${minutes} min au plus) : terminez-la dans la Console, ou appuyez sur Entrée pour continuer sans attendre."

    while true; do
        if installation_complete; then
            log "Installation complète : la Console et la Conversation sont prêtes."
            return 0
        fi
        if (( SECONDS >= deadline )); then
            warn "l'Installation est incomplète après ${minutes} min : la clé Gemini manque sans doute. Le service reste actif."
            return 3
        fi
        if tty_available; then
            if console_enter_pressed "$poll"; then
                log "Entrée reçue : on continue sans attendre la fin de l'Installation."
                return 0
            fi
        else
            sleep "$poll"
        fi
    done
}

run_console_mode() {
    log "mode Console : la Console s'ouvre sur ${CONSOLE_BROWSER_URL}/"
    open_url "${CONSOLE_BROWSER_URL}/" || true

    if ! wait_for_installation; then
        die 3 "l'Installation n'est pas complète. Le service reste actif : reprenez l'Installation dans la Console ${CONSOLE_URL}/."
    fi

    # Le client ne retarde jamais l'ouverture de la Console : il s'installe
    # après l'attente, et seulement s'il est retenu et pas déjà présent (un
    # re-run répare ainsi un client manquant).
    if [[ "$WANT_CLIENT" -eq 1 && "$CLIENT_INSTALLED" -ne 1 ]]; then
        install_client
    fi

    if [[ "$CLIENT_INSTALLED" -eq 1 ]]; then
        open_url "${CLIENT_PAGE_URL}/" || true
        log "client desktop : ouvrez ${CLIENT_PAGE_URL}/ pour coupler le micro."
        log "créez un Jeton dans Console → Réglages → Jetons d'accès, puis collez-le dans la page du client."
    fi

    print_summary
}

# --- Installation --headless (#222) ---------------------------------------

# Le mode headless est un vrai client de l'API de la Console : cookie jar
# privé, Origin sur chaque mutation, corps JSON passés par fichier (jamais un
# secret en argument de commande), et lecture des réponses par le Python du
# release. Aucun navigateur n'est ouvert.

headless_cookie_jar() {
    printf '%s\n' "${WORK_DIR}/console-cookies"
}

require_curl_for_headless() {
    command -v curl >/dev/null 2>&1 \
        || die 2 "curl est requis pour l'Installation --headless (client HTTP de l'installateur introuvable)."
}

# Répertoire de travail (déjà créé par main) et cookie jar en 0600. Le jar est
# supprimé avec le répertoire par le trap cleanup.
prepare_headless_http() {
    if [[ -z "$WORK_DIR" ]]; then
        WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/athena-install.XXXXXX")" \
            || die 2 "impossible de créer un répertoire de travail temporaire."
    fi
    [[ -d "$WORK_DIR" ]] || mkdir -p -- "$WORK_DIR"
    local jar
    jar="$(headless_cookie_jar)"
    ( umask 077; : > "$jar" )
    chmod 0600 "$jar"
}

# api_request <méthode> <chemin> <fichier de réponse> [corps]
# Imprime le code HTTP (000 si curl a échoué). Le corps est toujours lu dans
# un fichier par --data-binary : aucun secret ne traverse les arguments.
api_request() {
    local method="$1"
    local path="$2"
    local response_file="$3"
    local body_file="${4:-}"
    local jar
    jar="$(headless_cookie_jar)"

    local -a arguments=(
        curl --silent --show-error --max-time 30
        --output "$response_file"
        --write-out '%{http_code}'
        -b "$jar"
        -c "$jar"
        --header "Origin: ${CONSOLE_URL}"
        --request "$method"
    )
    if [[ -n "$body_file" ]]; then
        arguments+=(--header 'Content-Type: application/json')
        arguments+=(--data-binary "@${body_file}")
    fi
    arguments+=("${CONSOLE_URL}${path}")

    local status
    if ! status="$("${arguments[@]}")"; then
        printf '000'
        return 0
    fi
    if [[ -f "$jar" ]]; then
        relax_cookie_jar "$jar"
    fi
    printf '%s' "$status"
}

# Le Ticket Console est posé « Secure ». Un navigateur l'accepte sur la boucle
# locale, mais curl refuse de renvoyer un cookie Secure en http. Le jar reste
# privé (0600) et temporaire : pour ces appels locaux, le drapeau est ramené à
# FALSE, comme le navigateur traite déjà 127.0.0.1 comme une origine sûre.
relax_cookie_jar() {
    local jar="$1"
    local temporary="${jar}.tmp"
    [[ -s "$jar" ]] || return 0
    awk -F '\t' 'BEGIN { OFS = "\t" } NF >= 7 { $4 = "FALSE" } { print }' \
        "$jar" > "$temporary"
    chmod 0600 "$temporary"
    mv -- "$temporary" "$jar"
}

# Interpréteur Python du release (venv de `current`), repli python3 de l'hôte.
# Imprime son chemin, rend 1 s'il n'y en a aucun.
release_python() {
    local python_bin="${CURRENT_LINK}/venv/bin/python"
    if [[ ! -x "$python_bin" ]]; then
        python_bin="$(command -v python3 2>/dev/null || true)"
    fi
    [[ -n "$python_bin" && -x "$python_bin" ]] || return 1
    printf '%s\n' "$python_bin"
}

# Lit un champ JSON avec le Python du release (repli python3, puis grep).
# Imprime true/false pour les booléens ; rend 1 si le champ est absent ou nul.
json_field() {
    local file="$1"
    local field="$2"
    local python_bin
    [[ -r "$file" ]] || return 1

    python_bin="$(release_python 2>/dev/null || true)"
    if [[ -n "$python_bin" ]]; then
        "$python_bin" - "$file" "$field" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
except (OSError, ValueError):
    raise SystemExit(1)
field = sys.argv[2]
if not isinstance(data, dict) or field not in data or data[field] is None:
    raise SystemExit(1)
value = data[field]
if isinstance(value, bool):
    print("true" if value else "false")
else:
    print(value)
PY
        return
    fi

    case "$field" in
        setup_required|authenticated|gemini_configured|installation_complete|restart_required|secrets_unreadable)
            if grep -Eq "\"${field}\"[[:space:]]*:[[:space:]]*true" "$file"; then
                printf 'true\n'
            elif grep -Eq "\"${field}\"[[:space:]]*:[[:space:]]*false" "$file"; then
                printf 'false\n'
            else
                return 1
            fi
            ;;
        *)
            local value
            value="$(grep -Eo "\"${field}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$file" \
                | head -n 1 | sed -E 's/.*"([^"]*)"$/\1/')"
            [[ -n "$value" ]] || return 1
            printf '%s\n' "$value"
            ;;
    esac
}

# Encode une valeur en chaîne JSON. La valeur arrive par stdin : elle n'est
# jamais un argument de processus.
json_encode_text() {
    local value="$1"
    local python_bin
    python_bin="$(release_python 2>/dev/null || true)"
    if [[ -n "$python_bin" ]]; then
        printf '%s' "$value" \
            | "$python_bin" -c 'import json, sys; sys.stdout.write(json.dumps(sys.stdin.read()))'
        return
    fi

    local escaped="$value"
    escaped="${escaped//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    escaped="${escaped//$'\n'/\\n}"
    escaped="${escaped//$'\r'/\\r}"
    escaped="${escaped//$'\t'/\\t}"
    printf '"%s"' "$escaped"
}

# atomic_private_file <fichier> <fonction-productrice> [arguments…]
# Crée le dossier à 0700, laisse la fonction écrire dans un temporaire privé,
# puis remplace la destination atomiquement (fichier final en 0600).
atomic_private_file() {
    local file="$1"
    shift
    local dir temporary
    dir="$(dirname -- "$file")"
    mkdir -p -- "$dir"
    chmod 0700 "$dir"
    temporary="$(mktemp "$dir/.$(basename -- "$file").XXXXXX")"
    "$@" > "$temporary"
    chmod 0600 "$temporary"
    mv -- "$temporary" "$file"
}

json_credentials_contents() {
    local username="$1"
    local password="$2"
    printf '{"username":'
    json_encode_text "$username"
    printf ',"password":'
    json_encode_text "$password"
    printf '}\n'
}

json_value_contents() {
    local value="$1"
    printf '{"value":'
    json_encode_text "$value"
    printf '}\n'
}

json_client_token_contents() {
    local name="$1"
    printf '{"name":'
    json_encode_text "$name"
    printf ',"kind":"client"}\n'
}

write_json_credentials() {
    atomic_private_file "$1" json_credentials_contents "$2" "$3"
}

write_json_value() {
    atomic_private_file "$1" json_value_contents "$2"
}

write_json_client_token() {
    atomic_private_file "$1" json_client_token_contents "$2"
}

prompt_username() {
    local username=""
    while true; do
        printf "Nom d'utilisateur : " > /dev/tty
        if ! IFS= read -r username < /dev/tty; then
            die 2 "lecture du nom d'utilisateur interrompue."
        fi
        username="${username#"${username%%[![:space:]]*}"}"
        username="${username%"${username##*[![:space:]]}"}"
        if [[ -n "$username" ]]; then
            printf '%s\n' "$username"
            return 0
        fi
        printf "Le nom d'utilisateur ne peut pas être vide.\n" > /dev/tty
    done
}

# Demande le mot de passe deux fois (read -s sur /dev/tty), boucle tant qu'il
# est trop court ou différent. Le mot de passe ne sort que par stdout, pour
# être capturé en variable : jamais affiché, jamais journalisé.
prompt_password() {
    local minimum="$1"
    local password=""
    local confirmation=""
    while true; do
        printf 'Mot de passe (au moins %s caractères) : ' "$minimum" > /dev/tty
        if ! IFS= read -r -s password < /dev/tty; then
            die 2 "lecture du mot de passe interrompue."
        fi
        printf '\n' > /dev/tty
        if (( ${#password} < minimum )); then
            printf 'Trop court : %s caractères minimum.\n' "$minimum" > /dev/tty
            continue
        fi
        printf 'Confirmez le mot de passe : ' > /dev/tty
        if ! IFS= read -r -s confirmation < /dev/tty; then
            die 2 "lecture de la confirmation interrompue."
        fi
        printf '\n' > /dev/tty
        if [[ "$password" != "$confirmation" ]]; then
            printf 'Les mots de passe ne correspondent pas. Recommencez.\n' > /dev/tty
            continue
        fi
        printf '%s\n' "$password"
        return 0
    done
}

# Un secret saisi une fois, sans écho, jamais journalisé.
prompt_secret_once() {
    local prompt="$1"
    local secret=""
    printf '%s' "$prompt" > /dev/tty
    if ! IFS= read -r -s secret < /dev/tty; then
        die 2 "lecture interrompue."
    fi
    printf '\n' > /dev/tty
    printf '%s\n' "$secret"
}

prompt_gemini_key() {
    prompt_secret_once 'Clé Gemini (Entrée pour passer) : '
}

confirm_enter() {
    local prompt="$1"
    printf '%s' "$prompt" > /dev/tty
    IFS= read -r _ < /dev/tty || true
}

# La clé maître n'est affichée qu'ici, une seule fois, sur /dev/tty : ni
# stdout (qui peut être journalisé), ni fichier, ni récapitulatif.
display_master_key_once() {
    local master_key="$1"
    {
        printf '\n'
        printf '=== Clé maître (affichée UNE SEULE FOIS) ===\n'
        printf '%s\n' "$master_key"
        printf 'Sauvegardez-la avec %s/settings.db ; elle ne sera plus jamais affichée.\n' "$STATE_DIR"
        printf '============================================\n'
    } > /dev/tty
}

fetch_session() {
    local destination="$1"
    local status
    status="$(api_request GET /api/session "$destination")"
    [[ "$status" == 200 ]] \
        || die 2 "GET /api/session a échoué (HTTP ${status}). Le service est-il sain ?"
}

# Crée le Compte sur une instance neuve. Rend 2 si un Compte existe déjà
# (409 inattendu) pour que l'appelant bascule sur la connexion.
headless_setup() {
    local session="$1"
    local minimum username password body response status
    minimum="$(json_field "$session" password_min_length 2>/dev/null || true)"
    [[ "$minimum" =~ ^[0-9]+$ ]] || minimum=12

    username="$(prompt_username)"
    password="$(prompt_password "$minimum")"
    body="${WORK_DIR}/setup-request.json"
    response="${WORK_DIR}/setup-response.json"
    write_json_credentials "$body" "$username" "$password"
    unset password

    status="$(api_request POST /api/setup "$response" "$body")"
    rm -f -- "$body"

    case "$status" in
        200) ;;
        409)
            warn "un Compte existe déjà sur cette instance : bascule sur la connexion."
            return 2
            ;;
        *)
            warn "création du Compte refusée (HTTP ${status}) : $(json_field "$response" message 2>/dev/null || printf 'réponse illisible')"
            return 1
            ;;
    esac

    local master_key
    if master_key="$(json_field "$response" master_key 2>/dev/null)"; then
        display_master_key_once "$master_key"
        confirm_enter 'Appuyez sur Entrée une fois la clé maître sauvegardée : '
    else
        warn "aucune clé maître rendue par cette Installation (elle existait déjà ?)."
    fi
    return 0
}

# Connexion à une instance existante : au plus trois tentatives, message
# lisible sur 401 (identifiants) et sur 429 (blocage temporaire).
headless_login() {
    local session="$1"
    local minimum attempt username password body response status message
    minimum="$(json_field "$session" password_min_length 2>/dev/null || true)"
    [[ "$minimum" =~ ^[0-9]+$ ]] || minimum=12

    for attempt in 1 2 3; do
        username="$(prompt_username)"
        password="$(prompt_secret_once 'Mot de passe : ')"
        body="${WORK_DIR}/login-request.json"
        response="${WORK_DIR}/login-response.json"
        write_json_credentials "$body" "$username" "$password"
        unset password

        status="$(api_request POST /api/login "$response" "$body")"
        rm -f -- "$body"
        case "$status" in
            200)
                log "connexion réussie en tant que ${username}"
                return 0
                ;;
            401)
                warn "identifiants incorrects (tentative ${attempt}/3)."
                ;;
            429)
                message="$(json_field "$response" message 2>/dev/null || true)"
                warn "connexion temporairement bloquée : ${message:-trop de tentatives, réessayez plus tard.}"
                return 1
                ;;
            *)
                message="$(json_field "$response" message 2>/dev/null || true)"
                warn "connexion refusée (HTTP ${status}) : ${message:-réponse illisible}."
                ;;
        esac
    done

    warn "connexion impossible après 3 tentatives. L'Installation reste incomplète."
    return 1
}

# Clé Gemini facultative : Entrée passe, sinon validation réelle par le
# Serveur. Un refus (400) n'est pas fatal mais rend l'Installation incomplète
# et se traduit par le code 3.
headless_submit_gemini() {
    local session="${1:-}"
    local key body response status message configured="false"
    if [[ -n "$session" ]]; then
        configured="$(json_field "$session" gemini_configured 2>/dev/null || printf 'false')"
    fi
    key="$(prompt_gemini_key)"
    if [[ -z "${key//[[:space:]]/}" ]]; then
        if [[ "$configured" == "true" ]]; then
            log "clé Gemini déjà effective : aucune saisie nécessaire."
        else
            log "clé Gemini passée : l'Installation restera incomplète tant qu'aucune clé n'est enregistrée."
        fi
        return 0
    fi

    body="${WORK_DIR}/gemini-request.json"
    response="${WORK_DIR}/gemini-response.json"
    write_json_value "$body" "$key"
    unset key

    status="$(api_request PUT /api/secrets/GEMINI_API_KEY "$response" "$body")"
    rm -f -- "$body"

    case "$status" in
        200)
            log "clé Gemini validée par un appel réel et enregistrée"
            return 0
            ;;
        400)
            message="$(json_field "$response" message 2>/dev/null || true)"
            warn "clé Gemini refusée : ${message:-la vérification a échoué.}"
            warn "l'Installation reste incomplète ; la Console permet de réessayer (Réglages → Secrets)."
            return 3
            ;;
        *)
            message="$(json_field "$response" message 2>/dev/null || true)"
            warn "clé Gemini refusée ou invérifiable (HTTP ${status}) : ${message:-réponse illisible}."
            warn "l'Installation reste incomplète tant qu'aucune clé Gemini utilisable n'est enregistrée."
            return 3
            ;;
    esac
}

# Identifiants des Jetons portant ce nom et non révoqués, un par ligne.
json_token_ids() {
    local file="$1"
    local name="$2"
    local python_bin
    python_bin="$(release_python 2>/dev/null || true)"
    [[ -n "$python_bin" && -x "$python_bin" ]] || return 1

    "$python_bin" - "$file" "$name" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
except (OSError, ValueError):
    raise SystemExit(1)
tokens = data.get("tokens", []) if isinstance(data, dict) else []
for token in tokens:
    if token.get("name") == sys.argv[2] and not token.get("revoked_at"):
        identifier = token.get("id")
        if identifier:
            print(identifier)
PY
}

# Révoque un Jeton existant du même nom, puis en forge un neuf : le Jeton
# stable ne s'accumule pas à chaque passage. Le secret part dans la variable
# CLIENT_ACCESS_TOKEN, jamais sur stdout.
forge_client_token() {
    local listing="${WORK_DIR}/tokens.json"
    local revoke="${WORK_DIR}/token-revoke.json"
    local body="${WORK_DIR}/token-request.json"
    local created="${WORK_DIR}/token-created.json"
    local status identifier secret

    status="$(api_request GET /api/tokens "$listing")"
    if [[ "$status" != 200 ]]; then
        warn "lecture des Jetons impossible (HTTP ${status})."
        return 1
    fi

    while IFS= read -r identifier; do
        [[ -n "$identifier" ]] || continue
        status="$(api_request DELETE "/api/tokens/${identifier}" "$revoke")"
        case "$status" in
            200|204)
                log "Jeton existant « ${CLIENT_TOKEN_NAME} » révoqué"
                ;;
            *)
                warn "révocation du Jeton ${identifier} impossible (HTTP ${status}) ; poursuite."
                ;;
        esac
    done < <(json_token_ids "$listing" "$CLIENT_TOKEN_NAME")

    write_json_client_token "$body" "$CLIENT_TOKEN_NAME"
    status="$(api_request POST /api/tokens "$created" "$body")"
    rm -f -- "$body"
    if [[ "$status" != 201 ]]; then
        warn "création du Jeton client refusée (HTTP ${status})."
        return 1
    fi

    if ! secret="$(json_field "$created" secret 2>/dev/null)"; then
        warn "réponse de création du Jeton sans secret."
        return 1
    fi
    CLIENT_ACCESS_TOKEN="$secret"
    return 0
}

# Écrit le fichier de couplage complet (URL + Jeton) : dossier 0700, fichier
# 0600, remplacement atomique. Le Jeton n'est jamais affiché.
client_coupling_with_token_contents() {
    local token="$1"
    printf '{\n  "server_url": '
    json_encode_text "$CLIENT_SERVER_URL"
    printf ',\n  "access_token": '
    json_encode_text "$token"
    printf '\n}\n'
}

write_client_coupling_with_token() {
    local token="$1"
    local file
    file="$(client_config_dir)/client.json"
    atomic_private_file "$file" client_coupling_with_token_contents "$token"
    log "fichier de couplage écrit (URL et Jeton) : $file"
}

client_connect_timeout_seconds() {
    printf '%s\n' "${ATHENA_HEADLESS_CLIENT_TIMEOUT_SECONDS:-60}"
}

# Attend que la page locale du client annonce « connected ». Un échec n'est
# pas fatal mais rend le parcours incomplet (code 3).
wait_for_client_connected() {
    local timeout deadline body
    timeout="$(client_connect_timeout_seconds)"
    deadline=$((SECONDS + timeout))
    log "attente de ${CLIENT_PAGE_URL}/api/state en « connected » (${timeout} s)"

    while (( SECONDS < deadline )); do
        body="$(http_get "${CLIENT_PAGE_URL}/api/state" 2>/dev/null || true)"
        if printf '%s' "$body" \
            | grep -Eq '"connection"[[:space:]]*:[[:space:]]*"connected"'; then
            log "client desktop connecté au Serveur"
            return 0
        fi
        sleep 1
    done

    warn "le client n'a pas atteint « connected » en ${timeout} s. L'unité reste installée et redémarre ; vérifiez « systemctl --user status ${CLIENT_SERVICE_NAME} »."
    if [[ -n "$body" ]]; then
        warn "dernier état de la page de couplage : ${body}"
    fi
    return 1
}

# Installe le client et le couple d'office : Jeton stable, fichier complet,
# démarrage dans la session graphique et attente de la connexion.
headless_install_client() {
    log "client desktop retenu : forge d'un Jeton stable « ${CLIENT_TOKEN_NAME} »"
    install_client_launcher
    check_microphone
    write_client_unit
    enable_client_unit
    CLIENT_INSTALLED=1
    CLIENT_STARTED=0

    CLIENT_ACCESS_TOKEN=""
    if ! forge_client_token; then
        warn "le Jeton du client local n'a pas pu être forgé ; le client reste installé mais non couplé."
        return 1
    fi
    if ! write_client_coupling_with_token "$CLIENT_ACCESS_TOKEN"; then
        unset CLIENT_ACCESS_TOKEN
        warn "le fichier de couplage du client n'a pas pu être écrit."
        return 1
    fi
    unset CLIENT_ACCESS_TOKEN
    CLIENT_TOKEN_WRITTEN=1

    if ! has_graphical_session; then
        log "aucune session graphique détectée : le client démarrera à la prochaine ouverture de session."
        return 0
    fi

    log "session graphique détectée : démarrage de ${CLIENT_SERVICE_NAME}"
    if ! systemctl --user restart "$CLIENT_SERVICE_NAME"; then
        warn "démarrage de ${CLIENT_SERVICE_NAME} impossible ; il redémarrera à la prochaine ouverture de session."
        return 1
    fi
    CLIENT_STARTED=1
    wait_for_client_connected || return 1
    return 0
}

run_headless_mode() {
    log "mode --headless : Installation au terminal, sans navigateur."
    require_curl_for_headless
    require_terminal
    prepare_headless_http

    local session="${WORK_DIR}/session.json"
    fetch_session "$session"

    local setup_required auth_status gemini_status client_status complete
    setup_required="$(json_field "$session" setup_required 2>/dev/null || printf 'false')"

    auth_status=0
    if [[ "$setup_required" == "true" ]]; then
        headless_setup "$session" || auth_status=$?
        if (( auth_status == 2 )); then
            if headless_login "$session"; then
                auth_status=0
            else
                auth_status=$?
            fi
        fi
    else
        headless_login "$session" || auth_status=$?
    fi

    if (( auth_status != 0 )); then
        warn "l'Installation au terminal n'a pas pu s'authentifier ; le service reste sain."
        return 3
    fi

    gemini_status=0
    headless_submit_gemini "$session" || gemini_status=$?

    client_status=0
    if (( WANT_CLIENT == 1 )); then
        headless_install_client || client_status=$?
    fi

    complete=0
    if installation_complete; then
        complete=1
    fi

    if (( gemini_status == 0 && client_status == 0 && complete == 1 )); then
        log "Installation --headless complète."
        return 0
    fi

    if (( complete == 0 )); then
        warn "l'Installation reste incomplète : aucune clé Gemini utilisable n'est active."
    fi
    if (( client_status != 0 )); then
        warn "le client desktop n'a pas pu être couplé ou démarré ; il reste installé."
    fi
    return 3
}

# --- Cycle de vie (#223) : mise à jour, désinstallation, purge ------------

client_unit_file() {
    printf '%s\n' "$(client_unit_dir)/$CLIENT_SERVICE_NAME"
}

client_unit_wants_link() {
    printf '%s\n' "$(client_unit_dir)/graphical-session.target.wants/$CLIENT_SERVICE_NAME"
}

# Arrêt et désactivation best-effort : une unité absente ne doit pas faire
# échouer une désinstallation déjà faite. L'unité client vit dans le
# gestionnaire systemd --user de l'utilisateur courant, sans sudo.
stop_services_for_uninstall() {
    if command -v systemctl >/dev/null 2>&1; then
        privileged_soft "arrêt de $SERVICE_NAME (s'il existe)" \
            systemctl stop "$SERVICE_NAME"
        privileged_soft "désactivation de $SERVICE_NAME (s'il existe)" \
            systemctl disable "$SERVICE_NAME"
        systemctl --user stop "$CLIENT_SERVICE_NAME" >/dev/null 2>&1 || true
        systemctl --user disable "$CLIENT_SERVICE_NAME" >/dev/null 2>&1 || true
        log "$CLIENT_SERVICE_NAME arrêté et désactivé pour l'utilisateur courant (s'il existait)"
    else
        warn "systemctl introuvable : les services ne peuvent pas être arrêtés proprement."
    fi
}

# Retire le programme, les unités et la configuration d'orchestration. L'état
# (/var/lib/athena), les journaux (/var/log/athena), le Compte système et le
# fichier de couplage du client restent volontairement en place.
remove_program_and_units() {
    privileged "retrait de l'unité système $UNIT_FILE" \
        rm -f -- "$UNIT_FILE"
    privileged "retrait des drop-ins de $SERVICE_NAME" \
        rm -rf -- "${UNIT_FILE}.d"

    rm -f -- "$(client_unit_file)"
    rm -f -- "$(client_unit_wants_link)"
    log "unité client retirée (s'il y en avait une) : $(client_unit_file)"

    privileged "retrait du programme $ATHENA_ROOT (releases et modèles)" \
        rm -rf -- "$ATHENA_ROOT"
    privileged "retrait de la configuration $CONFIG_DIR" \
        rm -rf -- "$CONFIG_DIR"
    privileged "retrait du cache $CACHE_DIR" \
        rm -rf -- "$CACHE_DIR"
}

reload_units_after_removal() {
    if command -v systemctl >/dev/null 2>&1; then
        privileged_soft "rechargement des unités systemd après retrait" \
            systemctl daemon-reload
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
}

print_uninstall_summary() {
    log "désinstallation terminée"
    cat <<EOF

Conservé intentionnellement :
  État            : ${STATE_DIR}
  Journaux        : ${LOG_DIR}
  Compte système  : ${SYSTEM_USER}
  Couplage client : $(client_config_dir)/client.json

Réinstaller : relancez install.sh ; les données existantes sont retrouvées
sans repasser par l'Installation applicative.
Tout effacer : install.sh --purge (confirmation tapée « PURGE »).
EOF
}

uninstall() {
    require_sudo
    log "désinstallation : programme et unités retirés ; état, journaux et Compte système conservés"

    stop_services_for_uninstall
    remove_program_and_units
    reload_units_after_removal
    print_uninstall_summary
}

# --- Purge ----------------------------------------------------------------

purge_confirmation_prompt() {
    cat > /dev/tty <<'EOF'
Purge d'Athena : TOUT sera supprimé — programme, unités, configuration,
état (/var/lib/athena), journaux (/var/log/athena), cache
(/var/cache/athena), le Compte système athena et ~/.config/athena.
Cette action est irréversible.
EOF
    printf 'Tapez PURGE en toutes lettres pour confirmer : ' > /dev/tty
}

# Rend 0 seulement si la ligne tapée est exactement « PURGE ». Toute autre
# réponse (ou une lecture interrompue) refuse : la purge est irréversible.
prompt_purge_confirmation() {
    purge_confirmation_prompt
    local response=""
    if ! IFS= read -r response < /dev/tty; then
        return 1
    fi
    [[ "$response" == "PURGE" ]]
}

purge() {
    require_terminal
    if ! prompt_purge_confirmation; then
        warn "purge annulée : la confirmation tapée n'était pas « PURGE ». Rien n'a été modifié."
        return 1
    fi

    # La désinstallation retire déjà programme, unités et cache, et conserve
    # l'état : la purge n'a plus qu'à effacer ce qui reste.
    uninstall

    privileged "retrait de l'état $STATE_DIR" \
        rm -rf -- "$STATE_DIR"
    privileged "retrait des journaux $LOG_DIR" \
        rm -rf -- "$LOG_DIR"
    privileged "retrait du cache $CACHE_DIR" \
        rm -rf -- "$CACHE_DIR"

    if getent passwd "$SYSTEM_USER" >/dev/null 2>&1; then
        privileged "suppression du compte système $SYSTEM_USER" \
            userdel "$SYSTEM_USER"
    else
        log "compte système $SYSTEM_USER déjà absent"
    fi
    if getent group "$SYSTEM_GROUP" >/dev/null 2>&1; then
        privileged "suppression du groupe système $SYSTEM_GROUP" \
            groupdel "$SYSTEM_GROUP"
    else
        log "groupe système $SYSTEM_GROUP déjà absent"
    fi

    rm -rf -- "$(client_config_dir)"
    log "purge terminée : rien d'Athena ne reste sur cette machine"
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
    # « latest » (insensible à la casse) n'est pas une version : c'est la
    # convention d'URL de GitHub Releases, comme l'absence de --version.
    if [[ -n "$OPT_VERSION" && "${OPT_VERSION,,}" != "latest" ]]; then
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

    # Le cycle de vie s'exécute avant les pré-vérifications lourdes : une
    # machine déjà démontée (distribution inconnue, ports libres, disque
    # plein) doit pouvoir être désinstallée ou purgée.
    if [[ $OPT_UNINSTALL -eq 1 ]]; then
        uninstall
        exit 0
    fi

    if [[ $OPT_PURGE -eq 1 ]]; then
        if ! purge; then
            exit 1
        fi
        exit 0
    fi

    preflight

    # Le menu précède toute écriture privilégiée : il ne reste que des
    # pré-vérifications avant ce point.
    choose_installation

    # Un répertoire de travail sert aussi au lanceur réparé d'un re-run.
    WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/athena-install.XXXXXX")" \
        || die 1 "impossible de créer un répertoire de travail temporaire."

    # No-op immédiat quand une version explicite est déjà active : inutile de
    # télécharger et d'extraire 500 Mo pour le constater.
    local requested current
    requested="$(requested_version)"
    current="$(current_version)"
    if [[ -n "$requested" && -n "$current" && "$requested" == "$current" ]] \
        && service_active; then
        RELEASE_VERSION="$current"
        log "version $RELEASE_VERSION déjà installée et active : rien à réinstaller"
        finish_installation
        exit 0
    fi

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
        finish_installation
        exit 0
    fi

    extract_archive
    read_version

    install_server
    finish_installation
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
