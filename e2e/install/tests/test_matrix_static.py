"""Tests légers de la matrice Arch/Debian et du passage nocturne (#224), sans Docker.

Ils vérifient la structure du harnais (``Dockerfile.arch``, ``run.py``) et les
déclencheurs du workflow GitHub Actions. Aucun conteneur n'est construit ni
lancé : les tests doivent rester rapides et hors réseau.

Lancement ::

    python -m pytest e2e/install/tests/test_matrix_static.py
"""

from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path
from types import ModuleType

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parents[3]
INSTALL_DIR = REPO_ROOT / "e2e" / "install"
ARCH_DOCKERFILE = INSTALL_DIR / "Dockerfile.arch"
DEBIAN_DOCKERFILE = INSTALL_DIR / "Dockerfile.debian"
RUN_PY = INSTALL_DIR / "run.py"
RUN_IN_CONTAINER = INSTALL_DIR / "run-in-container.sh"
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "install-e2e.yml"

# Fichiers dont un changement doit relancer la matrice sur la PR.
PACKAGING_PATHS = {
    "install.sh",
    "packaging/**",
    "e2e/install/**",
    "pyproject.toml",
    "uv.lock",
    "Dockerfile",
    ".github/workflows/install-e2e.yml",
}


# --- 1. Image Arch -------------------------------------------------------


def test_arch_dockerfile_exists() -> None:
    assert ARCH_DOCKERFILE.is_file(), f"image Arch absente : {ARCH_DOCKERFILE}"


@pytest.mark.parametrize(
    "token",
    (
        "FROM archlinux:latest",
        "systemd",
        "expect",
        "sudo",
        "curl",
        "ca-certificates",
        "iproute2",
        "procps-ng",
        "util-linux",
        "openbsd-netcat",
        'CMD ["/usr/lib/systemd/systemd"]',
        "STOPSIGNAL SIGRTMIN+3",
    ),
)
def test_arch_dockerfile_declares_required_piece(token: str) -> None:
    text = ARCH_DOCKERFILE.read_text(encoding="utf-8")

    assert token in text


def test_arch_dockerfile_creates_a_sudoer_uid_1000() -> None:
    text = ARCH_DOCKERFILE.read_text(encoding="utf-8")

    assert "useradd" in text
    assert "1000" in text
    assert "NOPASSWD" in text


def test_arch_dockerfile_uses_arch_package_names() -> None:
    text = ARCH_DOCKERFILE.read_text(encoding="utf-8")
    # Les commentaires peuvent citer les noms Debian pour expliquer l'écart ;
    # seules les instructions Docker comptent.
    code = "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )

    assert "pacman" in code
    for debian_only in ("libpam-systemd", "dbus-user-session", "netcat-openbsd"):
        assert debian_only not in code


def test_both_distributions_have_a_dockerfile() -> None:
    assert DEBIAN_DOCKERFILE.is_file()
    assert ARCH_DOCKERFILE.is_file()
    assert DEBIAN_DOCKERFILE != ARCH_DOCKERFILE


# --- 2. Driver Python ----------------------------------------------------


def load_run_module() -> ModuleType:
    """Charge ``run.py`` sans lancer ``main`` ni exiger Docker."""
    spec = importlib.util.spec_from_file_location("athena_install_run_matrix", RUN_PY)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    # Les dataclasses résolvent leurs annotations via `sys.modules` : enregistrer
    # le module avant de l'exécuter, sinon l'import échoue.
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


@pytest.mark.parametrize("distro", ("arch", "debian", "both"))
def test_run_accepts_each_distro_choice(distro: str) -> None:
    module = load_run_module()

    args = module.parse_args(["--distro", distro, "--no-build"])

    assert args.distro == distro


def test_run_rejects_an_unknown_distro() -> None:
    module = load_run_module()

    with pytest.raises(SystemExit):
        module.parse_args(["--distro", "fedora", "--no-build"])


def test_run_maps_distributions_to_distinct_images_and_containers() -> None:
    module = load_run_module()

    assert {"arch", "debian"} <= set(module.DISTROS)
    arch = module.DISTROS["arch"]
    debian = module.DISTROS["debian"]

    assert arch.dockerfile.name == "Dockerfile.arch"
    assert debian.dockerfile.name == "Dockerfile.debian"
    assert arch.image != debian.image
    assert arch.container != debian.container


def test_missing_archive_returns_a_prerequisite_code(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """Une archive absente doit rendre 1 proprement, sans traceback."""
    module = load_run_module()
    monkeypatch.setattr(module, "require_docker", lambda: None)

    code = module.main(["--archive", str(tmp_path / "absente.tar.gz")])

    assert code == 1


def test_run_both_driver_module_compiles() -> None:
    result = subprocess.run(
        [sys.executable, "-m", "py_compile", str(RUN_PY)],
        capture_output=True,
        text=True,
        check=False,
    )

    assert result.returncode == 0, result.stderr


def test_container_harness_avoids_debian_only_packages() -> None:
    text = RUN_IN_CONTAINER.read_text(encoding="utf-8")

    for forbidden in ("apt-get", "dpkg", "libpam-systemd", "dbus-user-session"):
        assert forbidden not in text


# --- 3. Workflow GitHub Actions ------------------------------------------


def load_workflow() -> tuple[dict, dict]:
    """Charge le workflow ; PyYAML lit ``on`` comme le booléen ``True``."""
    data = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    triggers = data.get("on")
    if triggers is None:
        triggers = data.get(True)
    assert isinstance(triggers, dict), f"déclencheurs illisibles : {triggers!r}"
    return data, triggers


def test_workflow_exists() -> None:
    assert WORKFLOW.is_file(), f"workflow absent : {WORKFLOW}"


def test_workflow_runs_on_dispatch_and_every_night() -> None:
    _, triggers = load_workflow()

    assert "workflow_dispatch" in triggers
    assert "schedule" in triggers
    crons = {entry.get("cron") for entry in triggers["schedule"]}
    assert "0 3 * * *" in crons, crons


def test_workflow_pull_request_is_limited_to_packaging_paths() -> None:
    _, triggers = load_workflow()

    pull_request = triggers.get("pull_request")
    assert pull_request, "pull_request doit exister pour la matrice ciblée"
    paths = set(pull_request.get("paths") or [])
    assert paths, "pull_request sans paths tournerait sur chaque PR"
    assert PACKAGING_PATHS <= paths, PACKAGING_PATHS - paths


def test_workflow_does_not_run_on_every_push() -> None:
    _, triggers = load_workflow()

    assert "push" not in triggers


def test_workflow_builds_the_archive_before_installing() -> None:
    data, _ = load_workflow()
    jobs = data["jobs"]

    assert {"archive", "install"} <= set(jobs)
    archive = jobs["archive"]
    uses = [step.get("uses", "") for step in archive["steps"]]
    run_text = "\n".join(step.get("run", "") for step in archive["steps"])

    assert any("docker/setup-buildx-action" in use for use in uses)
    assert "packaging/build-release.sh" in run_text
    assert any("actions/upload-artifact" in use for use in uses)


def test_workflow_install_job_depends_on_archive_and_uses_a_matrix() -> None:
    data, _ = load_workflow()
    install = data["jobs"]["install"]

    assert install["needs"] == "archive"
    strategy = install["strategy"]
    assert strategy["fail-fast"] is False
    assert set(strategy["matrix"]["distro"]) >= {"debian", "arch"}


def test_workflow_install_job_downloads_archive_and_runs_the_same_harness() -> None:
    data, _ = load_workflow()
    steps = data["jobs"]["install"]["steps"]
    uses = [step.get("uses", "") for step in steps]
    run_text = "\n".join(step.get("run", "") for step in steps)

    assert any("actions/download-artifact" in use for use in uses)
    assert "e2e/install/run.py" in run_text
    assert "--distro" in run_text
    assert "${{ matrix.distro }}" in run_text


def test_workflow_keeps_logs_per_distribution_on_failure() -> None:
    data, _ = load_workflow()
    steps = data["jobs"]["install"]["steps"]

    uploads = [
        step for step in steps if "actions/upload-artifact" in step.get("uses", "")
    ]
    assert uploads, "les journaux d'échec doivent être téléversés"
    for upload in uploads:
        assert "${{ matrix.distro }}" in upload["with"]["name"]
        assert "failure()" in upload.get("if", "")
