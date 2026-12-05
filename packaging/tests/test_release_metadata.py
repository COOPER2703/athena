"""Tests légers de l'artefact de release (#218), sans Docker.

Ils couvrent le squelette d'`install.sh` : l'aide, le refus de `--purge` sans
terminal, et la vérification SHA-256 d'une archive locale. Depuis #219, le
script installe réellement le serveur : les fonctions d'archive sont testées
par sourcing, sans sudo ni écriture système. Le build et la vérification en
conteneur propre vivent dans `packaging/verify-archive.sh` et ne sont pas
exécutés ici (pas de dépendance Docker dans `make test`).

Lancement : ``python -m pytest packaging/tests``.
"""

from __future__ import annotations

import hashlib
import io
import os
import subprocess
import tarfile
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SH = REPO_ROOT / "install.sh"
ASSET_NAME = "athena-linux-x86_64.tar.gz"


def run_install(*args: str) -> subprocess.CompletedProcess[str]:
    """Exécute `install.sh` sans terminal de contrôle (comme un `curl | bash`)."""
    return subprocess.run(
        ["bash", str(INSTALL_SH), *args],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        start_new_session=True,
        timeout=60,
        check=False,
    )


def make_archive(directory: Path, version: str = "1.2.3") -> Path:
    """Construit une archive factice au layout attendu (racine `athena/`)."""
    archive = directory / ASSET_NAME
    payload = (version + "\n").encode("utf-8")
    info = tarfile.TarInfo("athena/VERSION")
    info.size = len(payload)
    info.mode = 0o644
    with tarfile.open(archive, "w:gz") as tar:
        tar.addfile(info, io.BytesIO(payload))
    return archive


def write_sha256sums(archive: Path, digest: str | None = None) -> None:
    if digest is None:
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (archive.parent / "SHA256SUMS").write_text(
        f"{digest}  {archive.name}\n", encoding="utf-8"
    )


def test_help_lists_the_documented_flags() -> None:
    result = run_install("--help")

    assert result.returncode == 0, result.stderr
    output = result.stdout + result.stderr
    for flag in (
        "--headless",
        "--version",
        "--archive",
        "--uninstall",
        "--purge",
    ):
        assert flag in output
    # Depuis #219 le script installe le serveur ; le squelette ne s'arrête plus
    # après extraction.
    assert "serveur" in output.lower()


def test_release_build_verifies_the_pyaudio_manylinux_tag() -> None:
    """PyAudio doit être réparé/vérifié manylinux_2_28, pas seulement compilé."""
    text = (REPO_ROOT / "packaging" / "Dockerfile.release").read_text(
        encoding="utf-8"
    )

    assert "auditwheel" in text
    assert "manylinux_2_28_x86_64" in text
    assert "[Pp]y[Aa]udio-" in text


@pytest.mark.skipif(os.geteuid() == 0, reason="le script refuse root par conception")
def test_purge_without_a_terminal_is_refused_cleanly() -> None:
    result = run_install("--purge")

    assert result.returncode == 1
    output = (result.stdout + result.stderr).lower()
    assert "terminal" in output
    assert "traceback" not in output


@pytest.mark.skipif(os.geteuid() == 0, reason="le script refuse root par conception")
def test_valid_archive_passes_checksum_and_reads_version(tmp_path: Path) -> None:
    archive = make_archive(tmp_path, version="1.2.3")
    write_sha256sums(archive)

    # #219 fait de l'installation un vrai déploiement : on teste les fonctions
    # d'archive par sourcing, sans toucher au système ni passer par sudo.
    env = os.environ.copy()
    env["INSTALL_SH"] = str(INSTALL_SH)
    code = (
        'source "$INSTALL_SH"\n'
        'WORK_DIR="$(mktemp -d)"\n'
        f'ARCHIVE_PATH="{archive}"\n'
        f'MANIFEST_PATH="{tmp_path / "SHA256SUMS"}"\n'
        "verify_sha256\n"
        "extract_archive\n"
        "read_version\n"
        'printf "version=%s\\n" "$RELEASE_VERSION"\n'
    )
    result = subprocess.run(
        ["bash", "-c", code],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        env=env,
        timeout=60,
        check=False,
    )

    output = result.stdout + result.stderr
    assert result.returncode == 0, output
    assert "version=1.2.3" in output


@pytest.mark.skipif(os.geteuid() == 0, reason="le script refuse root par conception")
def test_a_lying_sha256sums_is_refused(tmp_path: Path) -> None:
    archive = make_archive(tmp_path)
    write_sha256sums(archive, digest="0" * 64)

    # Depuis #217/#220 le menu refuse sans /dev/tty : on exerce la vérification
    # par la fonction sourcée, comme le test de l'archive valide.
    env = os.environ.copy()
    env["INSTALL_SH"] = str(INSTALL_SH)
    code = (
        'source "$INSTALL_SH"\n'
        f'ARCHIVE_PATH="{archive}"\n'
        f'MANIFEST_PATH="{tmp_path / "SHA256SUMS"}"\n'
        "verify_sha256\n"
    )
    result = subprocess.run(
        ["bash", "-c", code],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        env=env,
        timeout=60,
        check=False,
    )

    output = (result.stdout + result.stderr).lower()
    assert result.returncode == 1, output
    assert "sha-256" in output
    assert "invalide" in output


def test_wheelhouse_tolere_backports_strenum_en_python_312() -> None:
    """Le wheel `backports-strenum` est déclaré `< 3.11` mais fonctionne en 3.12.

    Sans `--ignore-requires-python`, l'installation hors ligne du wheelhouse
    échoue sur ce paquet purement Python que le lock inclut pour Linux.
    """
    dockerfile = (REPO_ROOT / "packaging" / "Dockerfile.release").read_text(
        encoding="utf-8"
    )
    installer = INSTALL_SH.read_text(encoding="utf-8")
    verifier = (REPO_ROOT / "packaging" / "verify-archive.sh").read_text(
        encoding="utf-8"
    )

    assert "backports-strenum" in dockerfile
    assert dockerfile.count("--ignore-requires-python") >= 2  # build + modèle
    assert "--ignore-requires-python" in installer
    assert "--ignore-requires-python" in verifier
