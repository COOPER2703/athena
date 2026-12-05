#!/usr/bin/env python3
"""Harnais d'installation en conteneur systemd jetable (#219).

Construit ``e2e/install/Dockerfile.debian``, lance un conteneur privilégié avec
systemd, y exécute les scénarios de ``run-in-container.sh`` sur une archive
**réelle** (``--archive`` ou ``ATHENA_E2E_ARCHIVE``), simule un redémarrage de
la machine, puis nettoie.

Sans archive réelle, le harnais s'arrête avec un message clair : il ne fabrique
jamais un faux succès. Il n'exécute aucun scénario réseau externe.

Usage :
    python3 e2e/install/run.py --archive dist/athena-linux-x86_64.tar.gz
    ATHENA_E2E_ARCHIVE=dist/athena-linux-x86_64.tar.gz python3 e2e/install/run.py

Codes de sortie : 0 succès, 1 argument ou prérequis invalide, 2 scénario en
échec.
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import NoReturn

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
DOCKERFILE = HERE / "Dockerfile.debian"
RUN_IN_CONTAINER = HERE / "run-in-container.sh"
EXPECT_DIR = HERE / "expect"
INSTALL_SH = REPO_ROOT / "install.sh"
DEFAULT_ARCHIVE = REPO_ROOT / "dist" / "athena-linux-x86_64.tar.gz"

IMAGE = "athena-install-e2e:debian"
CONTAINER = "athena-install-e2e-debian"
DISK_CONTAINER = "athena-install-e2e-debian-disk"


def log(message: str) -> None:
    print(f"==> {message}", flush=True)


def fail(message: str, code: int = 1) -> NoReturn:
    print(f"Erreur : {message}", file=sys.stderr)
    raise SystemExit(code)


def run(
    command: list[str],
    *,
    check: bool = True,
    capture: bool = False,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        check=check,
        text=True,
        capture_output=capture,
    )


def docker(
    *args: str,
    check: bool = True,
    capture: bool = False,
) -> subprocess.CompletedProcess[str]:
    return run(["docker", *args], check=check, capture=capture)


def require_docker() -> None:
    if shutil.which("docker") is None:
        fail(
            "Docker est introuvable. Installez Docker puis relancez ce harnais "
            "(aucun build Docker lourd n'est lancé ici sans archive)."
        )
    if docker("info", check=False, capture=True).returncode != 0:
        fail("le démon Docker ne répond pas. Démarrez-le puis relancez.")


def resolve_archive(argument: str | None) -> Path:
    candidate = argument or os.environ.get("ATHENA_E2E_ARCHIVE") or str(DEFAULT_ARCHIVE)
    archive = Path(candidate).expanduser()
    if not archive.is_file():
        fail(
            f"archive introuvable : {archive}\n"
            "Le harnais exige une archive de release réelle ; il ne fabrique "
            "pas de faux succès.\n"
            "Construisez-la d'abord :\n"
            "  bash packaging/build-release.sh --version <tag> --out dist\n"
            "puis relancez :\n"
            "  python3 e2e/install/run.py --archive dist/athena-linux-x86_64.tar.gz"
        )
    return archive.resolve()


def build_image() -> None:
    log(f"construction de l'image {IMAGE}")
    docker("build", "--tag", IMAGE, "--file", str(DOCKERFILE), str(HERE))


def require_image() -> None:
    if docker("image", "inspect", IMAGE, check=False, capture=True).returncode != 0:
        fail(
            f"image {IMAGE} absente : lancez sans --no-build pour la construire."
        )


def remove_container(name: str) -> None:
    subprocess.run(
        ["docker", "rm", "--force", name],
        capture_output=True,
        text=True,
        check=False,
    )


def start_container(name: str, extra: tuple[str, ...] = ()) -> None:
    remove_container(name)
    log(f"démarrage du conteneur systemd {name}")
    docker(
        "run",
        "--detach",
        "--name",
        name,
        "--privileged",
        "--cgroupns=host",
        "--volume",
        "/sys/fs/cgroup:/sys/fs/cgroup:rw",
        "--tmpfs",
        "/run",
        "--tmpfs",
        "/run/lock",
        *extra,
        IMAGE,
    )


def wait_systemd(name: str, timeout: int = 90) -> None:
    log("attente de systemd")
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        probe = subprocess.run(
            ["docker", "exec", name, "systemctl", "is-system-running"],
            capture_output=True,
            text=True,
            check=False,
        )
        state = (probe.stdout or "").strip()
        if state in {"running", "degraded"}:
            return
        time.sleep(1)

    logs = subprocess.run(
        ["docker", "logs", "--tail", "50", name],
        capture_output=True,
        text=True,
        check=False,
    )
    fail(
        f"systemd n'a pas démarré dans {name} en {timeout} s.\n"
        f"--- docker logs ---\n{logs.stdout}{logs.stderr}"
    )


def copy_harness(name: str, archive: Path) -> None:
    log("copie de l'archive et du harnais dans le conteneur")
    docker("exec", name, "mkdir", "-p", "/work")
    docker("cp", str(archive), f"{name}:/work/archive.tar.gz")
    docker("cp", str(RUN_IN_CONTAINER), f"{name}:/work/run-in-container.sh")
    docker("cp", str(EXPECT_DIR), f"{name}:/work/expect")
    docker("exec", name, "chmod", "0755", "/work/run-in-container.sh")


def run_main_scenario(name: str) -> None:
    log(
        "scénarios : refus, installation, loopback, Compte, mode Console, "
        "seconde passe, client"
    )
    docker("exec", name, "bash", "/work/run-in-container.sh")


def assert_service_after_boot(name: str) -> None:
    log("redémarrage du conteneur (le service doit remonter seul)")
    docker("restart", name)
    wait_systemd(name)

    active = docker(
        "exec", name, "systemctl", "is-active", "athena", check=False, capture=True
    )
    if (active.stdout or "").strip() != "active":
        logs = docker(
            "exec", name, "journalctl", "-u", "athena", "-n", "80", "--no-pager",
            check=False, capture=True,
        )
        fail(
            "après redémarrage, athena n'est pas active "
            f"({(active.stdout or '').strip() or 'inconnu'}).\n{logs.stdout}{logs.stderr}"
        )

    health = docker(
        "exec", name, "curl", "-fsS", "--max-time", "10",
        "http://127.0.0.1:8767/healthz",
        check=False, capture=True,
    )
    if health.returncode != 0 or '"status"' not in (health.stdout or ""):
        fail(f"après redémarrage, /healthz ne répond pas correctement.\n{health.stdout}{health.stderr}")

    log("service remonté seul après redémarrage")


def run_disk_refusal(keep: bool) -> None:
    log("refus d'un espace disque insuffisant (conteneur séparé, /opt = 1 Mio)")
    start_container(DISK_CONTAINER, extra=("--tmpfs", "/opt:size=1m"))
    try:
        wait_systemd(DISK_CONTAINER)
        docker("exec", DISK_CONTAINER, "mkdir", "-p", "/work")
        docker("cp", str(INSTALL_SH), f"{DISK_CONTAINER}:/work/install.sh")
        docker("exec", DISK_CONTAINER, "chmod", "0755", "/work/install.sh")

        result = subprocess.run(
            ["docker", "exec", "-u", "tester", DISK_CONTAINER, "bash", "/work/install.sh"],
            capture_output=True,
            text=True,
            check=False,
        )
        output = (result.stdout or "") + (result.stderr or "")
        if result.returncode != 1:
            fail(
                "un espace disque insuffisant devrait être refusé avec le code 1 "
                f"(obtenu {result.returncode}).\n{output}"
            )
        if "espace disque" not in output.lower():
            fail(f"le refus ne mentionne pas l'espace disque.\n{output}")
        log("refus disque vérifié")
    finally:
        if not keep:
            remove_container(DISK_CONTAINER)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Harnais d'installation Athena en conteneur systemd Debian (#219).",
    )
    parser.add_argument(
        "--archive",
        default=None,
        help="archive athena-linux-x86_64.tar.gz (ou ATHENA_E2E_ARCHIVE).",
    )
    parser.add_argument(
        "--distro",
        default="debian",
        choices=("debian",),
        help="distribution du conteneur (Arch arrive avec #224).",
    )
    parser.add_argument(
        "--keep",
        action="store_true",
        help="conserver le conteneur principal pour inspection.",
    )
    parser.add_argument(
        "--no-build",
        action="store_true",
        help="réutiliser l'image existante au lieu de la reconstruire.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    require_docker()
    archive = resolve_archive(args.archive)
    log(f"archive : {archive}")

    if args.no_build:
        require_image()
    else:
        build_image()

    try:
        start_container(CONTAINER)
        wait_systemd(CONTAINER)
        copy_harness(CONTAINER, archive)
        run_main_scenario(CONTAINER)
        run_disk_refusal(keep=args.keep)
        assert_service_after_boot(CONTAINER)
    except subprocess.CalledProcessError as error:
        fail(f"commande en échec : {' '.join(error.cmd)} (code {error.returncode})", 2)
    finally:
        if args.keep:
            log(f"conteneur conservé pour inspection : docker exec -it {CONTAINER} bash")
        else:
            remove_container(CONTAINER)
            remove_container(DISK_CONTAINER)

    log("OK : harnais d'installation Debian au vert")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
