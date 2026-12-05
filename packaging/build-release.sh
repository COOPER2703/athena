#!/usr/bin/env bash
#
# Construit l'artefact de release autonome (#218) et, par défaut, le vérifie
# dans un conteneur propre.
#
# Usage :
#   packaging/build-release.sh --version <tag> [--out <dir>] [--no-verify]
#
# Produit dans <dir> (défaut : dist/) :
#   athena-linux-x86_64.tar.gz   archive autonome (racine athena/)
#   install.sh                   script d'installation publié à côté
#   SHA256SUMS                   somme du tarball, vérifiée par install.sh
#
# Prérequis : Docker avec BuildKit/buildx, accès réseau (torch CPU, dépendances
# du lock, modèle Hugging Face), et assez de cache disque (plusieurs centaines
# de Mo). Sur Ubuntu, `docker/setup-buildx-action` suffit en CI.
#
# Codes de sortie : 0 succès, 1 prérequis/argument invalide, 2 build ou
# vérification en échec.

set -Eeuo pipefail

readonly ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ASSET_NAME="athena-linux-x86_64.tar.gz"
readonly DEFAULT_OUT="${ROOT_DIR}/dist"

VERSION=""
OUT_DIR=""
DO_VERIFY=1
EXPORT_DIR=""

log() {
    printf '==> %s\n' "$*"
}

die() {
    local code="$1"
    shift
    printf 'Erreur : %s\n' "$*" >&2
    exit "$code"
}

usage() {
    cat <<'EOF'
Usage : packaging/build-release.sh --version <tag> [options]

Construit l'archive de release autonome d'Athena (Linux x86_64) et la vérifie
par défaut dans un conteneur Debian propre.

Options :
  --version <tag>   Version exacte inscrite dans athena/VERSION (obligatoire).
  --out <dir>       Répertoire de sortie (défaut : dist/).
  --no-verify       Ne pas lancer packaging/verify-archive.sh après le build.
  --help            Afficher cette aide.

Variables :
  SOURCE_DATE_EPOCH  Horodatage des fichiers de l'archive (défaut : date du
                     dernier commit Git, sinon 2024-01-01T00:00:00Z).
EOF
}

cleanup() {
    if [[ -n "$EXPORT_DIR" && -d "$EXPORT_DIR" ]]; then
        rm -rf -- "$EXPORT_DIR"
    fi
}

trap cleanup EXIT

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --version)
                [[ $# -ge 2 ]] || die 1 "--version exige une valeur."
                VERSION="$2"
                shift
                ;;
            --version=*)
                VERSION="${1#*=}"
                ;;
            --out)
                [[ $# -ge 2 ]] || die 1 "--out exige une valeur."
                OUT_DIR="$2"
                shift
                ;;
            --out=*)
                OUT_DIR="${1#*=}"
                ;;
            --no-verify)
                DO_VERIFY=0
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

    [[ -n "$VERSION" ]] \
        || die 1 "--version est obligatoire : l'archive ne doit jamais figer « latest »."
    [[ "$VERSION" =~ ^[A-Za-z0-9._+-]+$ ]] \
        || die 1 "version invalide : « $VERSION » (lettres, chiffres, . _ + - attendus)."

    if [[ -z "$OUT_DIR" ]]; then
        OUT_DIR="$DEFAULT_OUT"
    fi
}

require_docker() {
    command -v docker >/dev/null 2>&1 \
        || die 1 "Docker est introuvable. Installez Docker (avec BuildKit/buildx) pour construire l'archive."

    docker buildx version >/dev/null 2>&1 \
        || die 1 "docker buildx est indisponible. Activez BuildKit (Docker 23+) puis relancez."

    docker info >/dev/null 2>&1 \
        || die 1 "le démon Docker ne répond pas. Démarrez-le puis relancez."
}

source_date_epoch() {
    if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
        printf '%s\n' "$SOURCE_DATE_EPOCH"
        return
    fi
    if command -v git >/dev/null 2>&1 \
        && git -C "$ROOT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        git -C "$ROOT_DIR" log -1 --format=%ct 2>/dev/null || printf '1704067200\n'
        return
    fi
    printf '1704067200\n'
}

main() {
    parse_args "$@"
    require_docker

    mkdir -p -- "$OUT_DIR"
    OUT_DIR="$(cd -- "$OUT_DIR" && pwd)"

    local epoch
    epoch="$(source_date_epoch)"
    [[ "$epoch" =~ ^[0-9]+$ ]] || die 1 "SOURCE_DATE_EPOCH invalide : $epoch"

    EXPORT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/athena-release.XXXXXX")" \
        || die 1 "impossible de créer un répertoire temporaire."

    log "construction de l'archive (version ${VERSION}, SOURCE_DATE_EPOCH=${epoch})"
    docker buildx build \
        --file "$ROOT_DIR/packaging/Dockerfile.release" \
        --target artifact \
        --build-arg "VERSION=${VERSION}" \
        --build-arg "SOURCE_DATE_EPOCH=${epoch}" \
        --output "type=local,dest=${EXPORT_DIR}" \
        "$ROOT_DIR" \
        || die 2 "le build de l'archive a échoué."

    local built_tarball="${EXPORT_DIR}/${ASSET_NAME}"
    [[ -f "$built_tarball" ]] \
        || die 2 "le build n'a pas produit ${ASSET_NAME} (contenu exporté : $(ls -A "$EXPORT_DIR" 2>/dev/null | tr '\n' ' '))."

    install -m 0644 -- "$built_tarball" "${OUT_DIR}/${ASSET_NAME}"
    install -m 0755 -- "$ROOT_DIR/install.sh" "${OUT_DIR}/install.sh"

    log "calcul de ${OUT_DIR}/SHA256SUMS"
    ( cd -- "$OUT_DIR" && sha256sum -- "$ASSET_NAME" > SHA256SUMS )

    if [[ "$DO_VERIFY" -eq 1 ]]; then
        log "vérification de l'archive dans un conteneur propre"
        bash "$ROOT_DIR/packaging/verify-archive.sh" \
            --archive "${OUT_DIR}/${ASSET_NAME}" \
            || die 2 "la vérification de l'archive a échoué."
    else
        log "vérification ignorée (--no-verify)"
    fi

    log "artefacts prêts :"
    printf '    %s\n' \
        "${OUT_DIR}/${ASSET_NAME}" \
        "${OUT_DIR}/install.sh" \
        "${OUT_DIR}/SHA256SUMS"
}

main "$@"
