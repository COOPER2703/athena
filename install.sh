#!/usr/bin/env bash
#
# Installateur d'Athena — Déploiement local.
#
# Ce fichier est un SQUELETTE (ticket #218). Il sait déjà :
#   * analyser les options et afficher l'aide ;
#   * refuser root et un `--purge` sans terminal interactif ;
#   * télécharger une archive (ou prendre un chemin local) ;
#   * vérifier sa somme SHA-256 contre le `SHA256SUMS` voisin ;
#   * l'extraire et lire son `VERSION`.
# L'installation elle-même (Compte système, unités systemd, Installation de
# l'application, client desktop, cycle de vie) appartient aux tickets #219 à
# #224. Arrivé à ce point, le script s'arrête avec un message explicite.
#
# Codes de sortie (décision figée du déploiement local) :
#   0    succès (service sain, Installation complète ou explicitement passée)
#   1    pré-vérification refusée (root, terminal, archive, somme, distribution,
#        ports, disque, systemd)
#   2    échec d'installation (extraction, venv, unité, démarrage) — et, tant
#        que #219 n'est pas livré, « installation non encore implémentée »
#   3    Installation incomplète mais service sain (clé Gemini refusée ou
#        absente, attente Console expirée)
#   130  interruption Ctrl-C (services laissés actifs, annoncé)
#
# Toute invite future sera lue sur /dev/tty : le script peut arriver par un
# tube (`curl … | bash`).

set -Eeuo pipefail

readonly PROGRAM_NAME="install.sh"
readonly ASSET_NAME="athena-linux-x86_64.tar.gz"
readonly RELEASE_ASSET_NAME="install.sh"
readonly MANIFEST_NAME="SHA256SUMS"
readonly RELEASES_BASE_URL="${ATHENA_RELEASES_BASE_URL:-https://github.com/COOPER2703/athena/releases}"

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

Options :
  --headless             Tout faire dans le terminal, sans navigateur.
  --version <tag>        Version à installer (asset fixe sous releases/download/<tag>).
  --archive <chemin|url> Archive de release locale ou URL (sinon : dernière release).
  --uninstall            Désinstaller en conservant l'état (ticket #223).
  --purge                Tout supprimer après confirmation explicite (ticket #223).
  --help                 Afficher cette aide et quitter.

Sans --archive, l'archive est téléchargée depuis :
  https://github.com/COOPER2703/athena/releases/latest/download/athena-linux-x86_64.tar.gz
`ATHENA_RELEASES_BASE_URL` surcharge la base des releases (utile en miroir).

La somme SHA-256 de l'archive est vérifiée contre le fichier SHA256SUMS placé à
côté d'elle avant toute extraction. Un `curl … | bash` ne peut pas vérifier sa
propre intégrité : téléchargez et inspectez `install.sh` séparément si besoin.

État actuel : squelette (#218). Le téléchargement, la vérification SHA-256,
l'extraction et la lecture de VERSION sont utilisables ; l'installation
elle-même n'est pas encore implémentée (#219-#224) et s'arrête avec le code 2.

Codes de sortie :
  0    succès
  1    pré-vérification refusée (root, terminal, archive, somme)
  2    échec d'installation (y compris « installation non encore implémentée »)
  3    Installation incomplète mais service sain
  130  interruption Ctrl-C
EOF
}

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}

trap cleanup EXIT

require_not_root() {
    local uid="${EUID:-$(id -u)}"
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

main() {
    parse_args "$@"

    if [[ $OPT_HELP -eq 1 ]]; then
        usage
        exit 0
    fi

    require_not_root

    if [[ $OPT_UNINSTALL -eq 1 || $OPT_PURGE -eq 1 ]]; then
        if [[ $OPT_PURGE -eq 1 ]]; then
            require_terminal
        fi
        die 2 "la désinstallation (« --uninstall » / « --purge ») n'est pas encore implémentée (ticket #223). Rien n'a été modifié."
    fi

    WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/athena-install.XXXXXX")" \
        || die 1 "impossible de créer un répertoire de travail temporaire."

    resolve_archive
    verify_sha256
    log "somme SHA-256 vérifiée : $(basename -- "$ARCHIVE_PATH")"

    extract_archive
    read_version

    log "archive prête (mode $([[ $OPT_HEADLESS -eq 1 ]] && echo headless || echo console))"
    die 2 "installation non encore implémentée (ticket #219). L'archive a été vérifiée et extraite sans rien installer ; aucun fichier système n'a été modifié."
}

main "$@"
