"""Tests légers du client desktop local (#220), sans Docker.

Ils observent l'installateur par ses fonctions sourçables (guard
``BASH_SOURCE``), le template d'unité publié et les fichiers générés dans un
home temporaire. Aucun privilège n'est requis et rien n'est écrit hors de
``tmp_path``.

Lancement ::

    python -m pytest e2e/install/tests
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
INSTALL_SH = REPO_ROOT / "install.sh"
UNIT_FILE = REPO_ROOT / "packaging" / "systemd" / "athena-client.service"


def source_bash(code: str, **extra_env: str) -> subprocess.CompletedProcess[str]:
    """Source ``install.sh`` puis exécute ``code`` (le ``main`` ne part pas)."""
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


# --- 1. Unité systemd --user ---------------------------------------------


REQUIRED_CLIENT_UNIT_DIRECTIVES = (
    "PartOf=graphical-session.target",
    "After=graphical-session.target",
    "WantedBy=graphical-session.target",
    "ExecStart=/opt/athena/current/bin/athena-client",
    "Environment=ATHENA_CLIENT_CONFIG=%h/.config/athena/client.json",
    "Restart=always",
    "RestartSec=2",
    "ProtectSystem=strict",
    "ProtectHome=yes",
    "BindPaths=-%h/.config/athena",
    "ReadWritePaths=-%h/.config/athena",
    "PrivateTmp=yes",
    "NoNewPrivileges=yes",
    "RestrictAddressFamilies=AF_UNIX AF_INET",
    "SystemCallFilter=@system-service",
    "RestrictNamespaces=yes",
    "LockPersonality=yes",
    "UMask=0077",
)


@pytest.mark.parametrize("directive", REQUIRED_CLIENT_UNIT_DIRECTIVES)
def test_client_unit_template_declares_required_directive(directive: str) -> None:
    assert UNIT_FILE.is_file(), f"template absent : {UNIT_FILE}"
    text = UNIT_FILE.read_text(encoding="utf-8")

    assert directive in text


def test_client_unit_does_not_pin_url_or_token() -> None:
    """L'URL et le Jeton restent dans le fichier de couplage, pas dans l'unité."""
    text = UNIT_FILE.read_text(encoding="utf-8")

    for forbidden in (
        "WS_SERVER_URL",
        "ATHENA_ACCESS_TOKEN",
        "server_url",
        "access_token",
        "ath_",
    ):
        assert forbidden not in text


def _embedded_client_unit() -> str:
    """Extrait le heredoc ``ATHENA_CLIENT_UNIT`` du script pour le comparer."""
    text = INSTALL_SH.read_text(encoding="utf-8")
    marker = "<<'ATHENA_CLIENT_UNIT'"
    start = text.index(marker) + len(marker)
    start = text.index("\n", start) + 1
    end = text.index("\nATHENA_CLIENT_UNIT\n", start)
    return text[start:end] + "\n"


def test_embedded_client_unit_matches_the_packaging_template() -> None:
    """Le template publié et le heredoc du script ne doivent pas diverger."""
    assert UNIT_FILE.read_text(encoding="utf-8") == _embedded_client_unit()


# --- 2. Menu initial ------------------------------------------------------


def test_menu_offers_exactly_two_numbered_choices() -> None:
    result = source_bash("menu_contents")

    assert result.returncode == 0, result.stdout + result.stderr
    numbered = [
        line.strip()
        for line in result.stdout.splitlines()
        if line.strip()[:1].isdigit() and ")" in line
    ]
    assert len(numbered) == 2, result.stdout

    choices = {line.split(")", 1)[0] for line in numbered}
    assert choices == {"1", "2"}
    assert "Serveur seul" in result.stdout
    assert "client desktop" in result.stdout


@pytest.mark.parametrize(
    ("response", "expected"),
    (
        ("", "0"),
        ("1", "0"),
        ("2", "1"),
        (" 2 ", "1"),
    ),
)
def test_menu_choice_to_client(response: str, expected: str) -> None:
    result = source_bash(f"menu_choice_to_client {json.dumps(response)}")

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.strip() == expected


@pytest.mark.parametrize("response", ("3", "0", "abc", "oui"))
def test_menu_choice_rejects_invalid_response(response: str) -> None:
    result = source_bash(f"menu_choice_to_client {json.dumps(response)}")

    assert result.returncode == 1


def test_choose_installation_refuses_without_a_terminal() -> None:
    """Pas de défaut silencieux : sans /dev/tty, le menu refuse (code 1)."""
    env = os.environ.copy()
    env["INSTALL_SH"] = str(INSTALL_SH)
    result = subprocess.run(
        ["bash", "-c", 'source "$INSTALL_SH"\nchoose_installation'],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        # Une nouvelle session n'a pas de terminal de contrôle : /dev/tty
        # reste impossible à ouvrir, comme sous `curl … | bash`.
        start_new_session=True,
        env=env,
        timeout=30,
        check=False,
    )

    assert result.returncode == 1, result.stdout + result.stderr
    combined = result.stdout + result.stderr
    assert "terminal" in combined.lower()
    assert "aucune installation n'a été modifiée" in combined


def test_preflight_refusals_happen_before_the_menu() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")
    start = text.index("main() {")
    section = text[start:]

    root = section.index("require_not_root")
    preflight = section.index("preflight\n")
    menu = section.index("choose_installation\n")
    assert root < preflight < menu


# --- 3. Fichier de couplage ----------------------------------------------


def test_client_coupling_contents_has_url_without_token() -> None:
    result = source_bash("client_coupling_contents")

    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == {"server_url": "ws://127.0.0.1:8765"}
    assert "access_token" not in result.stdout


def test_write_client_coupling_creates_a_private_url_only_file(
    tmp_path: Path,
) -> None:
    home = tmp_path / "home"
    home.mkdir()

    result = source_bash("write_client_coupling", HOME=str(home))

    assert result.returncode == 0, result.stdout + result.stderr
    config = home / ".config" / "athena" / "client.json"
    assert config.is_file(), result.stdout
    assert stat.S_IMODE(config.parent.stat().st_mode) == 0o700
    assert stat.S_IMODE(config.stat().st_mode) == 0o600
    assert json.loads(config.read_text(encoding="utf-8")) == {
        "server_url": "ws://127.0.0.1:8765"
    }


def test_write_client_coupling_preserves_an_existing_token(tmp_path: Path) -> None:
    """Un re-run en mode Console ne doit pas effacer un Jeton déjà collé."""
    home = tmp_path / "home"
    config_dir = home / ".config" / "athena"
    config_dir.mkdir(parents=True)
    config = config_dir / "client.json"
    config.write_text(
        json.dumps(
            {"server_url": "ws://127.0.0.1:8765", "access_token": "ath_essai"}
        ),
        encoding="utf-8",
    )
    config.chmod(0o600)

    result = source_bash("write_client_coupling", HOME=str(home))

    assert result.returncode == 0, result.stdout + result.stderr
    stored = json.loads(config.read_text(encoding="utf-8"))
    assert stored["access_token"] == "ath_essai"


# --- 4. Lanceur -----------------------------------------------------------


def test_client_launcher_points_to_the_client_module() -> None:
    result = source_bash("client_launcher_contents")

    assert result.returncode == 0, result.stderr
    assert "/opt/athena/current/venv/bin/python" in result.stdout
    assert "-m client" in result.stdout


def test_install_release_writes_the_client_launcher() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")

    assert 'client_launcher_contents > "$WORK_DIR/athena-client"' in text
    assert (
        'install -D -m 0755 "$WORK_DIR/athena-client" '
        '"$staging/bin/athena-client"' in text
    )


# --- 5. Intégration au flux principal ------------------------------------


def test_install_client_is_implemented_and_called() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")

    assert "install_client()" in text
    assert "pas encore disponible (ticket #220)" not in text
    assert "install_client\n" in text


def test_menu_runs_before_the_server_is_installed() -> None:
    """Le choix est demandé avant toute étape privilégiée."""
    text = INSTALL_SH.read_text(encoding="utf-8")

    assert text.index("choose_installation\n") < text.index("install_server\n")
