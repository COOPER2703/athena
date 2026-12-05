#!/usr/bin/env python3
"""Harnais d'installation en conteneur systemd jetable (#219/#224).

Construit l'image de la distribution demandée (Debian 13 ou Arch), lance un
conteneur privilégié avec systemd, y exécute les scénarios de
``run-in-container.sh`` sur une archive **réelle** (``--archive`` ou
``ATHENA_E2E_ARCHIVE``), simule un redémarrage de la machine, puis nettoie.
Les scénarios couvrent l'installation, le mode Console, le client desktop,
l'Installation ``--headless`` (#222), la connexion ``--headless`` sur une
instance existante, la mise à jour vers une seconde version et le cycle de vie
(#223) : ``--uninstall``, réinstallation sans nouvelle Installation, ``--purge``
refusée puis confirmée.

Les deux distributions passent **exactement les mêmes assertions** : seul
l'image et les noms de conteneurs changent. ``--distro both`` exécute Debian
puis Arch et nomme la distribution dans chaque échec.

Sans archive réelle, le harnais s'arrête avec un message clair : il ne fabrique
jamais un faux succès. Il n'exécute aucun scénario réseau externe.

Usage :
    python3 e2e/install/run.py --archive dist/athena-linux-x86_64.tar.gz
    python3 e2e/install/run.py --distro arch --archive dist/athena-linux-x86_64.tar.gz
    python3 e2e/install/run.py --distro both --archive dist/athena-linux-x86_64.tar.gz

Codes de sortie : 0 succès, 1 argument ou prérequis invalide, 2 scénario en
échec (pour au moins une distribution demandée).
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import NoReturn

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
RUN_IN_CONTAINER = HERE / "run-in-container.sh"
EXPECT_DIR = HERE / "expect"
INSTALL_SH = REPO_ROOT / "install.sh"
DEFAULT_ARCHIVE = REPO_ROOT / "dist" / "athena-linux-x86_64.tar.gz"


@dataclass(frozen=True)
class Distro:
    """Tout ce qui doit changer d'une distribution à l'autre."""

    name: str
    dockerfile: Path
    image: str
    container: str
    disk_container: str


DISTROS: dict[str, Distro] = {
    "debian": Distro(
        name="debian",
        dockerfile=HERE / "Dockerfile.debian",
        image="athena-install-e2e:debian",
        container="athena-install-e2e-debian",
        disk_container="athena-install-e2e-debian-disk",
    ),
    "arch": Distro(
        name="arch",
        dockerfile=HERE / "Dockerfile.arch",
        image="athena-install-e2e:arch",
        container="athena-install-e2e-arch",
        disk_container="athena-install-e2e-arch-disk",
    ),
}


class HarnessError(Exception):
    """Échec attribuable à une distribution (ou au harnais lui-même)."""

    def __init__(self, message: str, *, code: int = 2, distro: Distro | None = None):
        super().__init__(message)
        self.message = message
        self.code = code
        self.distro = distro


def log(message: str, distro: Distro | None = None) -> None:
    prefix = f"[{distro.name}] " if distro else ""
    print(f"==> {prefix}{message}", flush=True)


def fail(
    message: str,
    code: int = 1,
    *,
    distro: Distro | None = None,
) -> NoReturn:
    label = f"[{distro.name}] " if distro else ""
    print(f"Erreur : {label}{message}", file=sys.stderr)
    raise HarnessError(message, code=code, distro=distro)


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


def build_image(distro: Distro) -> None:
    log(f"construction de l'image {distro.image} ({distro.dockerfile.name})", distro)
    docker("build", "--tag", distro.image, "--file", str(distro.dockerfile), str(HERE))


def require_image(distro: Distro) -> None:
    if docker("image", "inspect", distro.image, check=False, capture=True).returncode != 0:
        fail(
            f"image {distro.image} absente : lancez sans --no-build pour la construire.",
            distro=distro,
        )


def remove_container(name: str) -> None:
    subprocess.run(
        ["docker", "rm", "--force", name],
        capture_output=True,
        text=True,
        check=False,
    )


def start_container(distro: Distro, name: str | None = None, extra: tuple[str, ...] = ()) -> None:
    container = name or distro.container
    remove_container(container)
    log(f"démarrage du conteneur systemd {container}", distro)
    docker(
        "run",
        "--detach",
        "--name",
        container,
        "--privileged",
        "--cgroupns=host",
        "--volume",
        "/sys/fs/cgroup:/sys/fs/cgroup:rw",
        "--tmpfs",
        "/run",
        "--tmpfs",
        "/run/lock",
        *extra,
        distro.image,
    )


def wait_systemd(
    distro: Distro,
    name: str | None = None,
    timeout: int = 120,
    *,
    allow_starting: bool = False,
) -> None:
    container = name or distro.container
    log("attente de systemd", distro)
    deadline = time.monotonic() + timeout
    wanted = {"running", "degraded"}
    if allow_starting:
        # Après un reboot, `starting` prouve déjà que PID 1 et D-Bus répondent :
        # le test de service qui suit attend le vrai démarrage d'Athena.
        wanted.add("starting")
    state = ""
    while time.monotonic() < deadline:
        probe = subprocess.run(
            ["docker", "exec", container, "systemctl", "is-system-running"],
            capture_output=True,
            text=True,
            check=False,
        )
        state = (probe.stdout or "").strip()
        if state in wanted:
            return
        time.sleep(1)

    def inside(*command: str) -> str:
        result = subprocess.run(
            ["docker", "exec", container, *command],
            capture_output=True,
            text=True,
            check=False,
        )
        return (result.stdout or "") + (result.stderr or "")

    logs = subprocess.run(
        ["docker", "logs", "--tail", "50", container],
        capture_output=True,
        text=True,
        check=False,
    )
    docker_state = subprocess.run(
        [
            "docker",
            "inspect",
            "--format",
            "{{.State.Status}} exit={{.State.ExitCode}} error={{.State.Error}}",
            container,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    fail(
        f"systemd n'a pas démarré dans {container} en {timeout} s "
        f"(dernier état : {state or 'inconnu'}).\n"
        f"état Docker : {(docker_state.stdout or '').strip() or 'inconnu'}\n"
        f"--- jobs systemd ---\n{inside('systemctl', 'list-jobs', '--no-pager')}"
        f"--- unités en échec ---\n{inside('systemctl', '--failed', '--no-pager')}"
        f"--- journal du boot ---\n"
        f"{inside('journalctl', '-b', '-n', '80', '--no-pager')}"
        f"--- docker logs ---\n{logs.stdout}{logs.stderr}",
        distro=distro,
    )


def copy_harness(distro: Distro, archive: Path) -> None:
    log("copie de l'archive et du harnais dans le conteneur", distro)
    docker("exec", distro.container, "mkdir", "-p", "/work")
    docker("cp", str(archive), f"{distro.container}:/work/archive.tar.gz")
    docker("cp", str(RUN_IN_CONTAINER), f"{distro.container}:/work/run-in-container.sh")
    docker("cp", str(EXPECT_DIR), f"{distro.container}:/work/expect")
    docker("exec", distro.container, "chmod", "0755", "/work/run-in-container.sh")


def run_main_scenario(distro: Distro) -> None:
    log(
        "scénarios : refus, installation, loopback, Compte, mode Console, "
        "seconde passe, client, --headless, connexion existante, mise à jour",
        distro,
    )
    docker("exec", distro.container, "bash", "/work/run-in-container.sh")


def assert_service_after_boot(distro: Distro) -> None:
    log("redémarrage du conteneur (le service doit remonter seul)", distro)
    docker("restart", distro.container)
    # Arch peut rester `starting` plus longtemps que Debian après le reboot :
    # l'important est que PID 1 réponde, puis qu'Athena soit sain.
    wait_systemd(distro, timeout=300, allow_starting=True)

    # Le service peut être `active` avant d'avoir lié ses ports : on attend
    # qu'il réponde réellement, comme le fait le harnais en cours d'installation.
    # Arch sous CI met parfois près de deux minutes à démarrer Athena après le
    # reboot : 5 minutes couvrent le boot lent sans masquer un vrai échec.
    deadline = time.monotonic() + 300
    active = ""
    last_health = ""
    while time.monotonic() < deadline:
        active_result = docker(
            "exec",
            distro.container,
            "systemctl",
            "is-active",
            "athena",
            check=False,
            capture=True,
        )
        active = (active_result.stdout or "").strip()
        if active == "active":
            health = docker(
                "exec",
                distro.container,
                "curl",
                "-fsS",
                "--max-time",
                "5",
                "http://127.0.0.1:8767/healthz",
                check=False,
                capture=True,
            )
            if health.returncode == 0 and '"status"' in (health.stdout or ""):
                log("service remonté seul après redémarrage", distro)
                return
            last_health = (health.stdout or "") + (health.stderr or "")
        time.sleep(1)

    logs = docker(
        "exec",
        distro.container,
        "journalctl",
        "-u",
        "athena",
        "-n",
        "80",
        "--no-pager",
        check=False,
        capture=True,
    )
    fail(
        f"après redémarrage, athena ne remonte pas (état : {active or 'inconnu'}).\n"
        f"--- /healthz ---\n{last_health.strip() or 'aucune réponse'}\n"
        f"--- journal athena ---\n{logs.stdout}{logs.stderr}",
        distro=distro,
    )


def run_lifecycle_scenario(distro: Distro) -> None:
    """Exécute --uninstall, la réinstallation et --purge après le test de boot."""
    log(
        "scénario cycle de vie : --uninstall, réinstallation sans Installation, "
        "--purge refusée puis confirmée",
        distro,
    )
    docker(
        "exec",
        distro.container,
        "bash",
        "/work/run-in-container.sh",
        "lifecycle",
    )


def run_disk_refusal(distro: Distro) -> None:
    log("refus d'un espace disque insuffisant (conteneur séparé, /opt = 1 Mio)", distro)
    start_container(distro, name=distro.disk_container, extra=("--tmpfs", "/opt:size=1m"))
    wait_systemd(distro, name=distro.disk_container)
    docker("exec", distro.disk_container, "mkdir", "-p", "/work")
    docker("cp", str(INSTALL_SH), f"{distro.disk_container}:/work/install.sh")
    docker("exec", distro.disk_container, "chmod", "0755", "/work/install.sh")

    result = subprocess.run(
        [
            "docker",
            "exec",
            "-u",
            "tester",
            distro.disk_container,
            "bash",
            "/work/install.sh",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    output = (result.stdout or "") + (result.stderr or "")
    if result.returncode != 1:
        fail(
            "un espace disque insuffisant devrait être refusé avec le code 1 "
            f"(obtenu {result.returncode}).\n{output}",
            distro=distro,
        )
    if "espace disque" not in output.lower():
        fail(
            f"le refus ne mentionne pas l'espace disque.\n{output}",
            distro=distro,
        )
    log("refus disque vérifié", distro)


def run_distro(
    distro: Distro,
    archive: Path,
    *,
    keep: bool,
    no_build: bool,
) -> None:
    """Exécute tout le harnais pour une distribution, puis nettoie."""
    try:
        if no_build:
            require_image(distro)
        else:
            build_image(distro)

        start_container(distro)
        wait_systemd(distro)
        copy_harness(distro, archive)
        run_main_scenario(distro)
        run_disk_refusal(distro)
        # Le test de disque a rempli son rôle : son conteneur systemd n'a plus
        # à partager le cgroup de l'hôte pendant le redémarrage du conteneur
        # principal, ce qui rend le boot plus fiable et plus rapide.
        remove_container(distro.disk_container)
        assert_service_after_boot(distro)
        run_lifecycle_scenario(distro)
    finally:
        if keep:
            log(
                f"conteneurs conservés pour inspection : docker exec -it {distro.container} bash",
                distro,
            )
        else:
            remove_container(distro.container)
            remove_container(distro.disk_container)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Harnais d'installation Athena en conteneur systemd jetable "
            "(Debian 13 et Arch, #219/#224)."
        ),
    )
    parser.add_argument(
        "--archive",
        default=None,
        help="archive athena-linux-x86_64.tar.gz (ou ATHENA_E2E_ARCHIVE).",
    )
    parser.add_argument(
        "--distro",
        default="debian",
        choices=("debian", "arch", "both"),
        help="distribution du conteneur, ou « both » pour la matrice complète.",
    )
    parser.add_argument(
        "--keep",
        action="store_true",
        help="conserver les conteneurs pour inspection.",
    )
    parser.add_argument(
        "--no-build",
        action="store_true",
        help="réutiliser les images existantes au lieu de les reconstruire.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    selected = tuple(DISTROS) if args.distro == "both" else (args.distro,)

    try:
        require_docker()
        archive = resolve_archive(args.archive)
    except HarnessError as error:
        return error.code

    log(f"archive : {archive}")
    log(f"distributions : {', '.join(selected)}")

    codes: dict[str, int] = {}
    for name in selected:
        distro = DISTROS[name]
        log(f"début de la distribution {name}", distro)
        try:
            run_distro(
                distro,
                archive,
                keep=args.keep,
                no_build=args.no_build,
            )
        except HarnessError as error:
            # fail() a déjà imprimé un message qui nomme la distribution.
            codes[name] = error.code
        except subprocess.CalledProcessError as error:
            print(
                f"Erreur : [{name}] commande en échec : "
                f"{' '.join(error.cmd)} (code {error.returncode})",
                file=sys.stderr,
            )
            codes[name] = 2
        else:
            codes[name] = 0
            log("OK : distribution au vert", distro)

    failed = [name for name, code in codes.items() if code != 0]
    if failed:
        log(f"échec de la matrice pour : {', '.join(failed)}")
        return max(codes[name] for name in failed)

    log(f"OK : harnais d'installation au vert sur {', '.join(selected)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
