"""Tests légers de l'installateur serveur (#219), sans Docker.

Ces tests n'écrivent rien sur le système et ne lancent jamais l'installation :
ils observent le script par ses fonctions sourçables (`BASH_SOURCE` guard) et
lisent le template d'unité. Ils complètent ``packaging/tests`` (artefact) et le
harnais Docker de ``e2e/install/run.py``.

Lancement ::

    python -m pytest e2e/install/tests
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
INSTALL_SH = REPO_ROOT / "install.sh"
UNIT_FILE = REPO_ROOT / "packaging" / "systemd" / "athena.service"


def run_install(*args: str) -> subprocess.CompletedProcess[str]:
    """Exécute ``install.sh`` sans terminal de contrôle (comme un ``curl | bash``)."""
    return subprocess.run(
        ["bash", str(INSTALL_SH), *args],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        start_new_session=True,
        timeout=60,
        check=False,
    )


def source_bash(code: str, **extra_env: str) -> subprocess.CompletedProcess[str]:
    """Source ``install.sh`` puis exécute ``code`` (le ``main`` ne doit pas partir)."""
    env = os.environ.copy()
    env["INSTALL_SH"] = str(INSTALL_SH)
    env.update(extra_env)
    return subprocess.run(
        ["bash", "-c", 'source "$INSTALL_SH"\n' + code],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        env=env,
        timeout=30,
        check=False,
    )


# --- 1. Aide et syntaxe ---------------------------------------------------


def test_help_lists_every_documented_flag() -> None:
    result = run_install("--help")

    assert result.returncode == 0, result.stderr
    output = result.stdout + result.stderr
    for flag in ("--archive", "--version", "--uninstall", "--purge", "--headless"):
        assert flag in output


def test_install_script_is_valid_bash() -> None:
    result = subprocess.run(
        ["bash", "-n", str(INSTALL_SH)],
        capture_output=True,
        text=True,
        check=False,
    )

    assert result.returncode == 0, result.stderr


def test_install_script_is_guarded_for_sourcing() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")

    assert 'if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then' in text
    assert "main \"$@\"" in text


def test_script_runs_when_piped_like_curl_bash() -> None:
    """`curl … | bash` a BASH_SOURCE[0] vide : le main doit quand même partir."""
    result = subprocess.run(
        ["bash", "-s", "--", "--help"],
        input=INSTALL_SH.read_text(encoding="utf-8"),
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    assert "Usage" in result.stdout


# --- 2. Unité systemd -----------------------------------------------------


REQUIRED_UNIT_DIRECTIVES = (
    "User=athena",
    "Group=athena",
    "WorkingDirectory=/var/lib/athena",
    "ExecStart=/opt/athena/current/bin/athena-server",
    "StateDirectory=athena",
    "LogsDirectory=athena",
    "CacheDirectory=athena",
    "ProtectSystem=strict",
    "ProtectHome=yes",
    "PrivateTmp=yes",
    "PrivateDevices=yes",
    "NoNewPrivileges=yes",
    "ProtectKernelTunables=yes",
    "ProtectKernelModules=yes",
    "ProtectControlGroups=yes",
    "ProtectClock=yes",
    "ProtectHostname=yes",
    "RestrictSUIDSGID=yes",
    "RestrictRealtime=yes",
    "RestrictNamespaces=yes",
    "LockPersonality=yes",
    "RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6",
    "SystemCallFilter=@system-service",
    "UMask=0027",
    "TimeoutStopSec=30",
    "Restart=always",
    "RestartSec=5",
    "StartLimitIntervalSec=60",
    "StartLimitBurst=5",
    "After=network-online.target",
    "Wants=network-online.target",
)


@pytest.mark.parametrize("directive", REQUIRED_UNIT_DIRECTIVES)
def test_unit_template_declares_required_directive(directive: str) -> None:
    assert UNIT_FILE.is_file(), f"template absent : {UNIT_FILE}"
    text = UNIT_FILE.read_text(encoding="utf-8")

    assert directive in text


def _embedded_unit_template() -> str:
    """Extrait le heredoc ``ATHENA_UNIT`` du script pour le comparer au template."""
    text = INSTALL_SH.read_text(encoding="utf-8")
    marker = "<<'ATHENA_UNIT'"
    start = text.index(marker) + len(marker)
    start = text.index("\n", start) + 1
    end = text.index("\nATHENA_UNIT\n", start)
    return text[start:end] + "\n"


def test_embedded_unit_matches_the_packaging_template() -> None:
    """Le template publié et le heredoc du script ne doivent pas diverger."""
    assert UNIT_FILE.read_text(encoding="utf-8") == _embedded_unit_template()


# --- 3. Refus de root -----------------------------------------------------


def test_require_not_root_refuses_uid_zero() -> None:
    result = source_bash("require_not_root 0")

    assert result.returncode == 1, result.stdout + result.stderr
    assert "root" in (result.stdout + result.stderr)


def test_require_not_root_accepts_a_normal_user() -> None:
    result = source_bash("require_not_root 1000")

    assert result.returncode == 0, result.stdout + result.stderr


# --- 4. Détection de distribution ----------------------------------------

DISTRO_CASES = (
    ("distro-arch", "ID=arch\n", "arch"),
    ("distro-debian", 'ID=debian\nVERSION_ID="13"\n', "debian"),
    ("distro-ubuntu", 'ID=ubuntu\nVERSION_ID="24.04"\n', "debian"),
    # Dérivé Arch (Omarchy, Manjaro…) reconnu par ID_LIKE.
    ("distro-omarchy", "ID=omarchy\nID_LIKE=arch\n", "arch"),
    # Dérivé Debian reconnu par ID_LIKE.
    ("distro-mx", "ID=mx\nID_LIKE=\"debian\"\n", "debian"),
)


@pytest.mark.parametrize(("name", "content", "family"), DISTRO_CASES)
def test_detect_distro_accepts_supported_families(
    tmp_path: Path, name: str, content: str, family: str
) -> None:
    os_release = tmp_path / name
    os_release.write_text(content, encoding="utf-8")

    result = source_bash(
        f'detect_distro "{os_release}"\nprintf "family=%s\\n" "$DISTRO_FAMILY"'
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert f"family={family}" in result.stdout


def test_detect_distro_refuses_an_unknown_distribution(tmp_path: Path) -> None:
    os_release = tmp_path / "fedora"
    os_release.write_text("ID=fedora\n", encoding="utf-8")

    result = source_bash(f'detect_distro "{os_release}"')

    assert result.returncode == 1, result.stdout + result.stderr
    assert "distribution" in (result.stdout + result.stderr).lower()


# --- 5. Préflight : disque et ports ---------------------------------------


def test_check_disk_requires_three_gib_in_the_temporary_directory() -> None:
    """L'archive est extraite dans TMPDIR : 3 Gio y sont exigés en plus."""
    result = source_bash(
        'fs_device() { printf "/dev/sda1\\n"; }\n'
        'free_kib() { if [[ "$1" == "/tmp" ]]; then printf "%s\\n" $((2 * 1024 * 1024)); '
        'else printf "%s\\n" $((10 * 1024 * 1024)); fi; }\n'
        "TMPDIR=/tmp\n"
        "check_disk",
    )

    assert result.returncode == 1, result.stdout + result.stderr
    combined = result.stdout + result.stderr
    assert "/tmp" in combined
    assert "3 Gio" in combined
    assert "temporaire" in combined.lower()


def test_check_disk_refuses_a_missing_temporary_directory(tmp_path: Path) -> None:
    missing = tmp_path / "absent"
    result = source_bash(
        "check_disk",
        TMPDIR=str(missing),
    )

    assert result.returncode == 1, result.stdout + result.stderr
    combined = result.stdout + result.stderr
    assert str(missing) in combined
    assert "temporaire" in combined.lower()


def test_check_disk_accepts_enough_space_in_the_temporary_directory() -> None:
    result = source_bash(
        'fs_device() { printf "/dev/sda1\\n"; }\n'
        'free_kib() { printf "%s\\n" $((10 * 1024 * 1024)); }\n'
        "TMPDIR=/tmp\n"
        "check_disk",
    )

    assert result.returncode == 0, result.stdout + result.stderr


def test_check_disk_still_requires_two_gib_on_opt_and_var() -> None:
    result = source_bash(
        'fs_device() { if [[ "$1" == "/opt" ]]; then printf "/dev/sda1\\n"; '
        'else printf "/dev/sdb1\\n"; fi; }\n'
        'free_kib() { if [[ "$1" == "/opt" ]]; then printf "%s\\n" $((1 * 1024 * 1024)); '
        'else printf "%s\\n" $((10 * 1024 * 1024)); fi; }\n'
        "TMPDIR=/tmp\n"
        "check_disk",
    )

    assert result.returncode == 1, result.stdout + result.stderr
    combined = result.stdout + result.stderr
    assert "/opt" in combined
    assert "2 Gio" in combined


def test_check_ports_accepts_server_ports_when_athena_is_active() -> None:
    result = source_bash(
        'ss() { printf "State Recv-Q Send-Q Local Address:Port Peer Address:Port\\n"; '
        'printf "LISTEN 0 128 127.0.0.1:8765 0.0.0.0:*\\n"; }\n'
        'systemctl() { if [[ "$*" == *athena.service* ]]; then return 0; fi; return 1; }\n'
        "check_ports",
    )

    assert result.returncode == 0, result.stdout + result.stderr


def test_check_ports_refuses_8768_held_by_another_process_when_only_athena_is_active() -> (
    None
):
    """8768 appartient au client : un service Serveur actif ne le réserve pas."""
    result = source_bash(
        'ss() { printf "State Recv-Q Send-Q Local Address:Port Peer Address:Port\\n"; '
        'printf "LISTEN 0 128 127.0.0.1:8768 0.0.0.0:*\\n"; }\n'
        'systemctl() { if [[ "$*" == *athena.service* ]]; then return 0; fi; return 1; }\n'
        "check_ports",
    )

    assert result.returncode == 1, result.stdout + result.stderr
    assert "8768" in (result.stdout + result.stderr)


def test_check_ports_accepts_8768_when_the_client_unit_is_active() -> None:
    result = source_bash(
        'ss() { printf "State Recv-Q Send-Q Local Address:Port Peer Address:Port\\n"; '
        'printf "LISTEN 0 128 127.0.0.1:8768 0.0.0.0:*\\n"; }\n'
        "systemctl() { return 0; }\n"
        "check_ports",
    )

    assert result.returncode == 0, result.stdout + result.stderr


def test_check_ports_accepts_8768_held_by_the_users_client_without_user_systemd() -> (
    None
):
    """Mise à jour depuis un TTY/SSH : `systemctl --user` échoue mais 8768 reste ours."""
    result = source_bash(
        'ss() { printf "State Recv-Q Send-Q Local Address:Port Peer Address:Port\\n"; '
        'printf "LISTEN 0 128 127.0.0.1:8768 0.0.0.0:* users:(\\"python\\",pid=4242,fd=4)\\n"; }\n'
        "systemctl() { return 1; }\n"
        "id() { printf '1000\\n'; }\n"
        'ps() { if [[ "$*" == *"-o uid="* ]]; then printf "1000\\n"; '
        'else printf "/opt/athena/current/venv/bin/python -m client\\n"; fi; }\n'
        "check_ports",
    )

    assert result.returncode == 0, result.stdout + result.stderr


def test_check_ports_refuses_8768_held_by_another_users_process() -> None:
    result = source_bash(
        'ss() { printf "State Recv-Q Send-Q Local Address:Port Peer Address:Port\\n"; '
        'printf "LISTEN 0 128 127.0.0.1:8768 0.0.0.0:* users:(\\"python\\",pid=4242,fd=4)\\n"; }\n'
        "systemctl() { return 1; }\n"
        "id() { printf '1000\\n'; }\n"
        'ps() { if [[ "$*" == *"-o uid="* ]]; then printf "1001\\n"; '
        'else printf "python -m http.server 8768\\n"; fi; }\n'
        "check_ports",
    )

    assert result.returncode == 1, result.stdout + result.stderr
    assert "8768" in (result.stdout + result.stderr)


# --- 6. Version demandée --------------------------------------------------


@pytest.mark.parametrize(
    ("version", "expected"),
    (
        ("", "/releases/latest/download/athena-linux-x86_64.tar.gz"),
        ("latest", "/releases/latest/download/athena-linux-x86_64.tar.gz"),
        ("LATEST", "/releases/latest/download/athena-linux-x86_64.tar.gz"),
        ("v0.2.0", "/releases/download/v0.2.0/athena-linux-x86_64.tar.gz"),
    ),
)
def test_default_archive_url_treats_latest_as_no_version(
    version: str, expected: str
) -> None:
    result = source_bash(
        f'OPT_VERSION="{version}"\ndefault_archive_url',
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.strip().endswith(expected)


@pytest.mark.parametrize(
    ("requested", "actual", "matches"),
    (
        ("v1.2.3", "1.2.3", True),
        ("1.2.3", "1.2.3", True),
        ("latest", "9.9.9", True),
        ("", "9.9.9", True),
        ("1.2.3", "1.2.4", False),
    ),
)
def test_version_matches_requested_tag(
    requested: str, actual: str, matches: bool
) -> None:
    result = source_bash(
        f'if version_matches "{requested}" "{actual}"; then echo oui; else echo non; fi'
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.strip() == ("oui" if matches else "non")


# --- 6. Fichier d'environnement ------------------------------------------

REQUIRED_ENV = (
    "WS_HOST=127.0.0.1",
    "WS_PORT=8765",
    "ATHENA_WEBHOOK_HOST=127.0.0.1",
    "ATHENA_WEBHOOK_PORT=8766",
    "ATHENA_CONSOLE_HOST=127.0.0.1",
    "ATHENA_CONSOLE_PORT=8767",
    "ATHENA_CONSOLE_STATIC_DIR=/opt/athena/current/web/dist",
    "ATHENA_PLUGINS_DIR=/opt/athena/current/plugins",
    "ATHENA_PLUGINS_STATE=/var/lib/athena/plugins.json",
    "ATHENA_AUTH_DB=/var/lib/athena/auth.db",
    "ATHENA_MEMORY_DB=/var/lib/athena/athena_memory.db",
    "ATHENA_SETTINGS_DB=/var/lib/athena/settings.db",
    "ATHENA_MASTER_KEY_FILE=/var/lib/athena/master.key",
    "ATHENA_LOG_DIR=/var/log/athena",
    "ATHENA_RESTART_ON_APPLY=1",
    "ATHENA_RESTART_COMMAND=systemctl restart athena",
    "HF_HOME=/opt/athena/models",
    "HF_HUB_OFFLINE=1",
    "HOME=/var/lib/athena",
    "XDG_CACHE_HOME=/var/cache/athena",
    "PYTHONUNBUFFERED=1",
    "PYTHONDONTWRITEBYTECODE=1",
)


@pytest.mark.parametrize("line", REQUIRED_ENV)
def test_env_contents_contains_required_variable(line: str) -> None:
    result = source_bash("env_contents")

    assert result.returncode == 0, result.stderr
    assert line in result.stdout


def test_env_contents_pins_a_timezone() -> None:
    result = source_bash("env_contents")

    timezone_lines = [
        line for line in result.stdout.splitlines() if line.startswith("TZ=")
    ]
    assert timezone_lines, result.stdout
    assert timezone_lines[0] != "TZ="


# --- 8. Contrat documentaire ----------------------------------------------


def test_deployment_contract_documents_the_initial_curl_command() -> None:
    doc = (REPO_ROOT / "docs" / "deploiement-local.md").read_text(encoding="utf-8")

    assert "releases/latest/download/install.sh" in doc
    assert "| bash" in doc
    assert "| bash -s -- --version" in doc
    assert "| bash -s -- --archive" in doc
    assert "/dev/tty" in doc


def test_deployment_contract_nuances_the_offline_claim_and_packages() -> None:
    doc = (REPO_ROOT / "docs" / "deploiement-local.md").read_text(encoding="utf-8")

    assert "entièrement hors ligne" in doc
    assert "dépôt de la" in doc
    assert "distribution" in doc
    assert "ca-certificates" in doc
    assert "tzdata" in doc
    assert "portaudio" in doc.lower()


def test_deployment_contract_documents_the_tmpdir_disk_requirement() -> None:
    doc = (REPO_ROOT / "docs" / "deploiement-local.md").read_text(encoding="utf-8")

    assert "3 Gio" in doc
    assert "TMPDIR" in doc
    assert "2 Gio" in doc
