"""Tests légers du mode Console guidé (#221), sans Docker.

Ils observent l'installateur par ses fonctions sourçables (guard
``BASH_SOURCE``) : ouverture du navigateur, attente de l'Installation,
rappel du Jeton et interruption. La boucle d'attente est testée avec des
durées réduites par les variables d'environnement documentées
``ATHENA_CONSOLE_TIMEOUT_SECONDS`` et ``ATHENA_CONSOLE_POLL_SECONDS``.

Lancement ::

    python -m pytest e2e/install/tests
"""

from __future__ import annotations

import os
import shutil
import subprocess
import time
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
INSTALL_SH = REPO_ROOT / "install.sh"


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


def write_executable(path: Path, contents: str) -> Path:
    path.write_text(contents, encoding="utf-8")
    path.chmod(0o755)
    return path


def isolated_path(directory: Path) -> str:
    """PATH minimal qui contient ``bash`` mais pas le ``xdg-open`` du système."""
    bash = shutil.which("bash")
    assert bash is not None
    (directory / "bash").symlink_to(bash)
    return str(directory)


# --- 1. Intégration au flux par défaut -----------------------------------


def test_run_console_mode_is_implemented() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")

    assert "run_console_mode()" in text
    assert "pas encore disponible (ticket #221)" not in text


def test_default_flow_reaches_the_console_mode() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")

    assert "run_console_mode\n" in text
    # Les deux no-op (version explicite, latest) et le parcours normal passent
    # par le même finish_installation : définitions + trois appels.
    assert text.count("finish_installation") >= 4


def test_console_mode_is_not_the_headless_branch() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")

    headless = text.index("if [[ $OPT_HEADLESS -eq 1 ]]")
    default = text.index("run_console_mode\n")
    assert default > headless


def test_finish_installation_does_not_install_the_client_before_the_console() -> None:
    """La Console s'ouvre avant que le client ne soit installé (#221)."""
    text = INSTALL_SH.read_text(encoding="utf-8")
    start = text.index("finish_installation() {")
    section = text[start : text.index("client_config_dir()", start)]

    assert "install_client" not in section
    assert section.index("if [[ $OPT_HEADLESS -eq 1 ]]") < section.index(
        "run_console_mode"
    )


# --- 2. Ouverture du navigateur ------------------------------------------


def test_open_url_uses_xdg_open_when_available(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    record = tmp_path / "opened"
    write_executable(
        bin_dir / "xdg-open",
        f"#!/bin/sh\nprintf '%s\\n' \"$1\" >> {record}\n",
    )

    result = source_bash(
        'open_url "http://127.0.0.1:8767/"',
        PATH=isolated_path(bin_dir),
    )
    for _ in range(100):
        if record.exists() and record.read_text(encoding="utf-8").strip():
            break
        time.sleep(0.02)

    assert result.returncode == 0, result.stdout + result.stderr
    assert record.read_text(encoding="utf-8").strip() == "http://127.0.0.1:8767/"


def test_open_url_falls_back_to_browser(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    record = tmp_path / "opened"
    write_executable(
        bin_dir / "navigateur",
        f"#!/bin/sh\nprintf '%s\\n' \"$1\" >> {record}\n",
    )

    result = source_bash(
        'open_url "http://127.0.0.1:8768/"',
        PATH=isolated_path(bin_dir),
        BROWSER=str(bin_dir / "navigateur"),
    )
    for _ in range(100):
        if record.exists() and record.read_text(encoding="utf-8").strip():
            break
        time.sleep(0.02)

    assert result.returncode == 0, result.stdout + result.stderr
    assert record.read_text(encoding="utf-8").strip() == "http://127.0.0.1:8768/"


def test_open_url_prints_the_url_when_no_browser_exists(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()

    result = source_bash(
        'if open_url "http://127.0.0.1:8767/"; then echo rc=0; '
        'else echo rc=$?; fi',
        PATH=isolated_path(bin_dir),
        BROWSER="",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=1" in result.stdout
    assert "http://127.0.0.1:8767/" in (result.stdout + result.stderr)
    assert "navigateur" in (result.stdout + result.stderr).lower()


# --- 3. Lecture de l'état d'Installation ----------------------------------


@pytest.mark.parametrize(
    ("body", "complete"),
    (
        ('{"installation_complete": true}', True),
        ('{"installation_complete"\n: true}', True),
        ('{"installation_complete": false}', False),
        ("", False),
    ),
)
def test_installation_complete_reads_the_session_flag(body: str, complete: bool) -> None:
    result = source_bash(
        "http_get() { printf '%s' \"$BODY\"; }\n"
        'if installation_complete; then echo oui; else echo non; fi',
        BODY=body,
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.strip() == ("oui" if complete else "non")


# --- 4. Attente : complète, Entrée, délai ---------------------------------


def test_wait_returns_immediately_when_already_complete() -> None:
    result = source_bash(
        "installation_complete() { return 0; }\n"
        "ATHENA_CONSOLE_TIMEOUT_SECONDS=60\n"
        "ATHENA_CONSOLE_POLL_SECONDS=60\n"
        "if wait_for_installation; then echo rc=0; else echo rc=$?; fi",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    assert "déjà complète" in (result.stdout + result.stderr)


def test_wait_returns_on_enter() -> None:
    result = source_bash(
        "installation_complete() { return 1; }\n"
        "tty_available() { return 0; }\n"
        "console_enter_pressed() { return 0; }\n"
        "ATHENA_CONSOLE_TIMEOUT_SECONDS=60\n"
        "ATHENA_CONSOLE_POLL_SECONDS=1\n"
        "if wait_for_installation; then echo rc=0; else echo rc=$?; fi",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    assert "Entrée" in (result.stdout + result.stderr)


def test_wait_times_out_with_exit_code_three() -> None:
    result = source_bash(
        "installation_complete() { return 1; }\n"
        "tty_available() { return 1; }\n"
        "ATHENA_CONSOLE_TIMEOUT_SECONDS=1\n"
        "ATHENA_CONSOLE_POLL_SECONDS=1\n"
        "if wait_for_installation; then echo rc=0; else echo rc=$?; fi",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=3" in result.stdout
    assert "incomplète" in (result.stdout + result.stderr).lower()


def test_console_timeout_defaults_to_thirty_minutes() -> None:
    result = source_bash("console_timeout_seconds")

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.strip() == "1800"


def test_console_timeout_is_overridable_for_tests() -> None:
    result = source_bash(
        "console_timeout_seconds", ATHENA_CONSOLE_TIMEOUT_SECONDS="7"
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.strip() == "7"


def test_console_poll_defaults_to_two_seconds() -> None:
    result = source_bash("console_poll_seconds")

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.strip() == "2"


# --- 5. Rappel du Jeton et ordre des ouvertures ---------------------------


def test_run_console_mode_opens_then_waits_then_opens_client() -> None:
    result = source_bash(
        'calls=""\n'
        "CALL_N=0\n"
        "installation_complete() { CALL_N=$((CALL_N + 1)); (( CALL_N >= 2 )); }\n"
        'open_url() { calls="$calls open:$1"; return 0; }\n'
        'print_summary() { calls="$calls summary"; }\n'
        "log() { :; }\n"
        "tty_available() { return 1; }\n"
        "CLIENT_INSTALLED=1\n"
        "ATHENA_CONSOLE_TIMEOUT_SECONDS=60\n"
        "ATHENA_CONSOLE_POLL_SECONDS=1\n"
        "run_console_mode\n"
        'printf "%s\\n" "$calls"',
    )

    assert result.returncode == 0, result.stdout + result.stderr
    order = result.stdout.strip().split()
    assert order == [
        "open:http://localhost:8767/",
        "open:http://127.0.0.1:8768/",
        "summary",
    ], order


def test_run_console_mode_installs_the_client_after_the_installation() -> None:
    """Le client s'installe après l'attente, jamais avant l'ouverture Console."""
    result = source_bash(
        'calls=""\n'
        "wait_for_installation() { calls=\"$calls wait\"; return 0; }\n"
        'open_url() { calls="$calls open:$1"; return 0; }\n'
        'install_client() { calls="$calls install"; CLIENT_INSTALLED=1; }\n'
        'print_summary() { calls="$calls summary"; }\n'
        "log() { :; }\n"
        "WANT_CLIENT=1\n"
        "CLIENT_INSTALLED=0\n"
        "run_console_mode\n"
        'printf "%s\\n" "$calls"',
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.strip().split() == [
        "open:http://localhost:8767/",
        "wait",
        "install",
        "open:http://127.0.0.1:8768/",
        "summary",
    ]


def test_run_console_mode_times_out_with_die_three() -> None:
    result = source_bash(
        "http_get() { printf '%s' '{\"installation_complete\": false}'; }\n"
        "open_url() { return 0; }\n"
        "log() { :; }\n"
        "tty_available() { return 1; }\n"
        "CLIENT_INSTALLED=0\n"
        "ATHENA_CONSOLE_TIMEOUT_SECONDS=1\n"
        "ATHENA_CONSOLE_POLL_SECONDS=1\n"
        "run_console_mode",
    )

    assert result.returncode == 3, result.stdout + result.stderr
    assert "Erreur" in result.stderr


def test_console_mode_reminds_where_to_create_the_token() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")
    start = text.index("run_console_mode()")
    section = text[start : text.index("run_headless_mode()", start)]

    assert "Réglages" in section
    assert "Jeton" in section
    assert "collez" in section


def test_console_mode_opens_console_then_client_page() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")
    start = text.index("run_console_mode()")
    section = text[start : text.index("run_headless_mode()", start)]

    console = section.index("open_url \"${CONSOLE_BROWSER_URL}/\"")
    client = section.index("open_url \"${CLIENT_PAGE_URL}/\"")
    summary = section.index("print_summary")
    assert console < client < summary


# --- 6. Interruption ------------------------------------------------------


def test_interrupt_trap_announces_services_stay_active_with_code_130() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")

    assert "trap on_interrupt INT" in text
    assert "exit 130" in text
    assert "restent actifs" in text
