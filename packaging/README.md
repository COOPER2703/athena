# Packaging de release

Outils du mainteneur pour l'artefact du **Déploiement local** (#218). Le contrat
utilisateur est `docs/deploiement-local.md` ; la décision est l'ADR-0028. L'Image Docker
(`Dockerfile`, à la racine) reste un artefact distinct.

## Prérequis

- Docker 23+ avec BuildKit et `buildx` (ou `docker/setup-buildx-action` en CI).
- Accès réseau : PyPI, l'index CPU de PyTorch, le dépôt Git d'openWakeWord et Hugging Face.
- De la place dans le cache Docker : plusieurs centaines de Mo (torch CPU, modèle).
- Pour la vérification : le démon Docker et l'image `debian:trixie-slim` (ou
  `ATHENA_VERIFY_IMAGE`).

Node, `uv` et un compilateur ne sont **pas** requis sur l'hôte : ils vivent dans les images
de build.

## Construire

```sh
bash packaging/build-release.sh --version 0.2.0 --out dist
# ou
make release-archive RELEASE_VERSION=0.2.0
```

Le script :

1. construit la SPA (`node:24-bookworm-slim`) ;
2. génère le protobuf, puis le wheel `athena` et tout le wheelhouse sur
   `quay.io/pypa/manylinux_2_28_x86_64` (CUDA retiré, torch CPU) ; PyAudio, compilé
   depuis les sources, est réparé par `auditwheel repair` puis vérifié : le build
   **échoue** si son wheel n'est pas tagué `manylinux_2_28_x86_64`, car il serait
   alors ininstallable sur Debian 13 ou Ubuntu 24.04. Le wheelhouse et son
   installation utilisent `--ignore-requires-python` pour `backports-strenum`
   (wheel purement Python déclaré `< 3.11` par `ai-edge-litert`, mais présent dans
   le lock 3.12) ; le reste du wheelhouse vient du lock figé ;
3. installe CPython 3.12 autonome et le normalise en `python/bin/python3.12` ;
4. préchauffe `all-MiniLM-L6-v2` dans `models/` depuis le wheelhouse, hors ligne ;
5. assemble `athena/`, écrit `VERSION` et le `SHA256SUMS` interne, puis le tarball ;
6. copie `athena-linux-x86_64.tar.gz`, `install.sh` et `SHA256SUMS` dans `dist/` ;
7. lance `packaging/verify-archive.sh` sauf avec `--no-verify`.

`--version` est obligatoire : l'archive ne doit jamais figer `latest`. `SOURCE_DATE_EPOCH`
(défaut : date du dernier commit) rend les mtimes reproductibles.

## Vérifier

```sh
bash packaging/verify-archive.sh --archive dist/athena-linux-x86_64.tar.gz
# ou
make release-verify
```

La vérification tourne dans un conteneur Debian 13 minimal, sans compilateur, Node ni git :

- `sha256sum -c` sur le `SHA256SUMS` interne ;
- création du venv et installation du wheelhouse **hors ligne** ;
- import de `pyaudio` et chargement de `libportaudio` ;
- absence de paquets `nvidia-*`, `cuda-*`, `triton` ;
- protobuf généré, plugins et modèle présents ;
- démarrage de `python -m server` sur un état temporaire, `HF_HUB_OFFLINE=1` ;
- `/healthz` répond 200 et la SPA est servie sur `/`.

`ATHENA_VERIFY_IMAGE` (ou `--image`) choisit une autre image de base, à condition qu'elle
soit basée Debian et fournisse `bash`, `tar`, `sha256sum` et `apt-get`.

## Tester sans Docker

Les tests légers du squelette `install.sh` (aide, refus de `--purge` sans terminal, somme
SHA-256 d'une archive factice, refus d'un `SHA256SUMS` menteur) tournent avec n'importe quel
Python disposant de pytest :

```sh
python -m pytest packaging/tests
```

Ils ne sont volontairement pas dans `testpaths` de `pyproject.toml` : `make test` doit rester
sans dépendance Docker.

## Publier

`.github/workflows/release.yml` construit, vérifie et publie sur un tag `v*`, ou à la demande
(`workflow_dispatch` avec une version). Les noms d'artefacts sont fixes et le workflow n'utilise
que le `GITHUB_TOKEN` du dépôt (`contents: write`).

```sh
git tag v0.2.0 && git push origin v0.2.0
gh workflow run release.yml -f version=0.2.0
```
