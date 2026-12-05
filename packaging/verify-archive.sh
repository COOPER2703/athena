#!/usr/bin/env bash
#
# Vérifie une archive de release (#218) dans un conteneur propre : Debian 13
# minimal, sans compilateur, sans Node et sans git. C'est le contrat de
# l'artefact : après le téléchargement, l'installation ne dépend ni de PyPI ni
# de Hugging Face.
#
# Usage :
#   packaging/verify-archive.sh --archive <chemin> [--image <image>]
#
# Variables :
#   ATHENA_VERIFY_IMAGE   image de vérification (défaut : debian:trixie-slim)
#
# Ce que le conteneur prouve :
#   * la somme SHA-256 interne (`SHA256SUMS`) est exacte ;
#   * le CPython 3.12 autonome crée le venv et installe le wheelhouse hors ligne ;
#   * `pyaudio` s'importe et `libportaudio` est chargeable ;
#   * aucun paquet de la pile CUDA n'est présent ;
#   * le protobuf généré, les plugins et le modèle d'embedding sont dans l'archive ;
#   * `python -m server` démarre sur un état temporaire avec HF_HUB_OFFLINE=1 ;
#   * `/healthz` répond 200 et la SPA est servie.
#
# Codes de sortie : 0 succès, 1 prérequis/argument invalide, 2 vérification en
# échec.

set -Eeuo pipefail

readonly ASSET_NAME="athena-linux-x86_64.tar.gz"
readonly DEFAULT_IMAGE="debian:trixie-slim"
readonly CONTAINER_ARCHIVE="/archive/${ASSET_NAME}"

ARCHIVE=""
IMAGE="${ATHENA_VERIFY_IMAGE:-$DEFAULT_IMAGE}"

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
Usage : packaging/verify-archive.sh --archive <chemin> [--image <image>]

Extrait l'archive dans un conteneur Debian propre, crée le venv, installe le
wheelhouse hors ligne, démarre le Serveur sur un état temporaire et vérifie
/healthz, la SPA, pyaudio, l'absence de CUDA, les plugins, le protobuf et le
modèle d'embedding.

Options :
  --archive <chemin>   Archive athena-linux-x86_64.tar.gz à vérifier.
  --image <image>      Image Docker de vérification (défaut : $ATHENA_VERIFY_IMAGE
                       ou debian:trixie-slim). Elle doit être basée Debian et
                       fournir bash, tar, sha256sum et apt-get.
  --help               Afficher cette aide.
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --archive)
                [[ $# -ge 2 ]] || die 1 "--archive exige une valeur."
                ARCHIVE="$2"
                shift
                ;;
            --archive=*)
                ARCHIVE="${1#*=}"
                ;;
            --image)
                [[ $# -ge 2 ]] || die 1 "--image exige une valeur."
                IMAGE="$2"
                shift
                ;;
            --image=*)
                IMAGE="${1#*=}"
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

    [[ -n "$ARCHIVE" ]] || die 1 "--archive est obligatoire."
    [[ -n "$IMAGE" ]] || die 1 "image de vérification vide."
    [[ -f "$ARCHIVE" ]] || die 1 "archive introuvable : $ARCHIVE"
    [[ -r "$ARCHIVE" ]] || die 1 "archive illisible : $ARCHIVE"
}

require_docker() {
    command -v docker >/dev/null 2>&1 \
        || die 1 "Docker est introuvable. La vérification exige un démon Docker (ou utilisez --no-verify en build local)."
    docker info >/dev/null 2>&1 \
        || die 1 "le démon Docker ne répond pas. Démarrez-le puis relancez."
}

run_verification() {
    local archive_abs
    archive_abs="$(cd -- "$(dirname -- "$ARCHIVE")" && pwd)/$(basename -- "$ARCHIVE")"

    log "vérification de $(basename -- "$ARCHIVE") dans $IMAGE"
    log "aucun compilateur, Node ni git dans le conteneur : l'archive doit suffire"

    docker run --rm -i \
        --volume "${archive_abs}:${CONTAINER_ARCHIVE}:ro" \
        --env "ATHENA_VERIFY_ARCHIVE=${CONTAINER_ARCHIVE}" \
        "$IMAGE" \
        bash -s <<'INNER' || die 2 "la vérification de l'archive a échoué dans le conteneur."
set -Eeuo pipefail

readonly archive="${ATHENA_VERIFY_ARCHIVE}"
work="$(mktemp -d)"
server_pid=""

fail() {
    printf 'ECHEC : %s\n' "$*" >&2
    exit 1
}

cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n "$server_pid" ]] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    if [[ $status -ne 0 && -f "$work/server.log" ]]; then
        printf '\n--- journal du serveur ---\n' >&2
        tail -n 200 "$work/server.log" >&2 || true
    fi
    rm -rf -- "$work"
    exit "$status"
}
trap cleanup EXIT

step() {
    printf '\n== %s\n' "$*"
}

step "outils du conteneur : aucun compilateur, Node ni git"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends libportaudio2 >/dev/null
for forbidden in gcc cc g++ clang node npm git; do
    if command -v "$forbidden" >/dev/null 2>&1; then
        fail "l'outil « $forbidden » est présent : le conteneur n'est pas propre."
    fi
done

step "extraction et sommes internes"
tar -xzf "$archive" -C "$work"
release="$work/athena"
[[ -d "$release" ]] || fail "racine athena/ absente de l'archive."
[[ -f "$release/VERSION" ]] || fail "VERSION absente."
[[ -x "$release/install.sh" ]] || fail "install.sh absent ou non exécutable."
[[ -x "$release/python/bin/python3.12" ]] || fail "python/bin/python3.12 absent ou non exécutable."
[[ -f "$release/SHA256SUMS" ]] || fail "SHA256SUMS interne absent."
( cd "$release" && sha256sum --check --quiet SHA256SUMS ) \
    || fail "les sommes internes de l'archive ne correspondent pas."
printf 'VERSION = %s\n' "$(cat "$release/VERSION")"

step "layout de l'archive"
[[ -d "$release/wheelhouse" ]] || fail "wheelhouse/ absent."
[[ -d "$release/web/dist" ]] || fail "web/dist/ absent."
[[ -f "$release/web/dist/index.html" ]] || fail "web/dist/index.html absent."
[[ -d "$release/plugins/homeassistant" ]] || fail "plugins/homeassistant absent."
[[ -d "$release/plugins/websearch" ]] || fail "plugins/websearch absent."
find "$release/models" -type d -iname '*all-MiniLM-L6-v2*' -print -quit | grep -q . \
    || fail "le cache du modèle all-MiniLM-L6-v2 est absent."
ls "$release/wheelhouse"/athena-*.whl >/dev/null 2>&1 \
    || fail "le wheel athena n'est pas dans le wheelhouse."
if ls "$release/wheelhouse" | grep -Eiq '^(nvidia|cuda|triton)'; then
    fail "un wheel de la pile CUDA est présent dans le wheelhouse."
fi

step "interpréteur CPython 3.12 autonome"
python312="$release/python/bin/python3.12"
"$python312" --version | grep -q '^Python 3\.12' \
    || fail "python/bin/python3.12 n'est pas un CPython 3.12."

step "venv et installation hors ligne"
"$python312" -m venv "$release/venv" \
    || fail "création du venv impossible (ensurepip absent de l'interpréteur autonome ?)."
"$release/venv/bin/python" -m pip install \
    --ignore-requires-python \
    --no-index --find-links "$release/wheelhouse" athena \
    || fail "installation du wheelhouse hors ligne impossible."
"$release/venv/bin/python" - <<'PY' || fail "vérification des imports en échec."
import ctypes.util
import importlib.metadata as metadata

import protocol.generated.messages_pb2  # protobuf généré, embarqué dans le wheel
import plugin_api  # noqa: F401
import server  # noqa: F401
import client  # noqa: F401
import pyaudio

assert ctypes.util.find_library("portaudio"), "libportaudio introuvable"
assert pyaudio.paInt16 == 8

names = {dist.metadata["Name"].lower() for dist in metadata.distributions()}
forbidden = sorted(
    name
    for name in names
    if name.startswith(("nvidia-", "nvidia_", "cuda-", "cuda_"))
    or name in {"triton", "cuda-toolkit"}
)
assert not forbidden, f"pile CUDA présente : {forbidden}"
print("imports OK, pyaudio + libportaudio OK, aucune pile CUDA")
PY

step "démarrage du Serveur sur un état temporaire"
state="$work/state"
mkdir -p "$state/data" "$state/logs" "$state/cache"

export HF_HOME="$release/models"
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1
export HOME="$state/data"
export XDG_CACHE_HOME="$state/cache"
export PYTHONUNBUFFERED=1
export PYTHONDONTWRITEBYTECODE=1
export ATHENA_AUTH_DB="$state/data/auth.db"
export ATHENA_MEMORY_DB="$state/data/athena_memory.db"
export ATHENA_SETTINGS_DB="$state/data/settings.db"
export ATHENA_MASTER_KEY_FILE="$state/data/master.key"
export ATHENA_LOG_DIR="$state/logs"
export ATHENA_PLUGINS_STATE="$state/data/plugins.json"
export ATHENA_PLUGINS_DIR="$release/plugins"
export ATHENA_CONSOLE_ENABLED=1
export ATHENA_CONSOLE_HOST=127.0.0.1
export ATHENA_CONSOLE_PORT=8767
export ATHENA_CONSOLE_STATIC_DIR="$release/web/dist"
export WS_HOST=127.0.0.1
export WS_PORT=8765
export ATHENA_WEBHOOK_ENABLED=0
export ATHENA_WEBHOOK_HOST=127.0.0.1
export ATHENA_WEBHOOK_PORT=8766

cd "$state"
"$release/venv/bin/python" -m server >"$work/server.log" 2>&1 &
server_pid=$!

deadline=$((SECONDS + 240))
until "$release/venv/bin/python" -c \
    "import urllib.request; raise SystemExit(0 if urllib.request.urlopen('http://127.0.0.1:8767/healthz', timeout=2).status == 200 else 1)" \
    >/dev/null 2>&1; do
    if ! kill -0 "$server_pid" 2>/dev/null; then
        fail "le Serveur s'est arrêté avant de répondre (voir le journal ci-dessous)."
    fi
    if (( SECONDS >= deadline )); then
        fail "délai dépassé en attendant /healthz (240 s)."
    fi
    sleep 2
done

"$release/venv/bin/python" - <<'PY' || fail "/healthz ou la SPA ne répond pas correctement."
import json
import urllib.request

base = "http://127.0.0.1:8767"
with urllib.request.urlopen(base + "/healthz", timeout=5) as response:
    assert response.status == 200
    assert json.load(response) == {"status": "ok"}, "corps /healthz inattendu"

with urllib.request.urlopen(base + "/", timeout=5) as response:
    body = response.read().decode("utf-8", "replace")
    assert response.status == 200
    assert '<div id="root">' in body, "la SPA n'est pas servie sur /"
print("/healthz 200, SPA servie")
PY

printf '\nOK : archive autonome vérifiée (démarrage hors ligne, CUDA absent, pyaudio et modèle présents).\n'
INNER
}

main() {
    parse_args "$@"
    require_docker
    run_verification
}

main "$@"
