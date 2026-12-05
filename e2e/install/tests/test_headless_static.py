"""Tests légers du mode ``--headless`` (#222), sans Docker.

Ils observent l'installateur par ses fonctions sourçables (guard
``BASH_SOURCE``) : ordre des prompts, repli ``already_installed``, refus d'une
clé Gemini (code 3), fichier de couplage privé avec Jeton, et client HTTP de
l'installateur (Origin, cookie jar, corps passé par fichier). Aucun navigateur
n'est lancé et rien n'est écrit hors de ``tmp_path``.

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


def function_section(name: str, next_name: str) -> str:
    text = INSTALL_SH.read_text(encoding="utf-8")
    start = text.index(f"{name}()")
    end = text.index(f"{next_name}()", start)
    return text[start:end]


# --- 1. Intégration au flux ------------------------------------------------


def test_headless_mode_is_implemented() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")

    assert "run_headless_mode()" in text
    assert "le mode --headless n'est pas encore disponible (ticket #222)" not in text


def test_finish_installation_branches_to_headless_and_never_console() -> None:
    section = function_section("finish_installation", "client_config_dir")

    assert "if [[ $OPT_HEADLESS -eq 1 ]]" in section
    headless = section.index("run_headless_mode")
    console = section.index("run_console_mode")
    assert headless < console


def test_headless_section_never_calls_open_url() -> None:
    section = function_section("run_headless_mode", "uninstall")

    assert "open_url" not in section


def test_headless_mode_does_not_open_a_browser(tmp_path: Path) -> None:
    marker = tmp_path / "opened"
    result = source_bash(
        'require_curl_for_headless() { :; }\n'
        'require_terminal() { :; }\n'
        'prepare_headless_http() { WORK_DIR="$(mktemp -d "$TMPDIR/athena-XXXXXX")"; }\n'
        'fetch_session() { printf \'{"setup_required":false}\\n\' > "$1"; }\n'
        'headless_login() { return 0; }\n'
        'headless_submit_gemini() { return 0; }\n'
        'installation_complete() { return 0; }\n'
        'open_url() { printf "BROWSER\\n" >> "$MARKER"; return 0; }\n'
        "WANT_CLIENT=0\n"
        'run_headless_mode; printf "rc=%s\\n" "$?"',
        MARKER=str(marker),
        TMPDIR=str(tmp_path),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    assert not marker.exists(), "le mode --headless ne doit jamais ouvrir de navigateur"


# --- 2. Nouvelle instance : setup -> clé maître -> confirmation -----------


def test_setup_shows_the_master_key_once_then_confirms(tmp_path: Path) -> None:
    marker = tmp_path / "order"
    result = source_bash(
        'prompt_username() { printf "alice\\n"; }\n'
        'prompt_password() { printf "correct-horse-battery\\n"; }\n'
        "WORK_DIR=$(mktemp -d \"$TMPDIR/athena-XXXXXX\")\n"
        'api_request() { printf \'{"master_key":"MASTER-KEY-VALUE"}\\n\' > "$3"; printf "200"; }\n'
        'display_master_key_once() { printf "master\\n" >> "$MARKER"; }\n'
        'confirm_enter() { printf "confirm\\n" >> "$MARKER"; }\n'
        'json_field() { printf "12\\n"; }\n'
        'headless_setup /dev/null; printf "rc=%s\\n" "$?"\n'
        'cat "$MARKER"',
        MARKER=str(marker),
        TMPDIR=str(tmp_path),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    assert result.stdout.splitlines()[-2:] == ["master", "confirm"]


def test_setup_falls_back_to_login_on_unexpected_already_installed(
    tmp_path: Path,
) -> None:
    marker = tmp_path / "marker"
    result = source_bash(
        'require_curl_for_headless() { :; }\n'
        'require_terminal() { :; }\n'
        'prepare_headless_http() { WORK_DIR="$(mktemp -d "$TMPDIR/athena-XXXXXX")"; }\n'
        'fetch_session() { printf \'{"setup_required":true}\\n\' > "$1"; }\n'
        'headless_setup() { printf "setup\\n" >> "$MARKER"; return 2; }\n'
        'headless_login() { printf "login\\n" >> "$MARKER"; return 0; }\n'
        'headless_submit_gemini() { return 0; }\n'
        'installation_complete() { return 0; }\n'
        "WANT_CLIENT=0\n"
        'if run_headless_mode; then echo rc=0; else echo rc=$?; fi\n'
        'cat "$MARKER"',
        MARKER=str(marker),
        TMPDIR=str(tmp_path),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    assert result.stdout.splitlines()[-2:] == ["setup", "login"]


# --- 3. Instance existante : login, jamais setup ---------------------------


def test_existing_instance_asks_for_login_and_never_setup(tmp_path: Path) -> None:
    marker = tmp_path / "marker"
    result = source_bash(
        'require_curl_for_headless() { :; }\n'
        'require_terminal() { :; }\n'
        'prepare_headless_http() { WORK_DIR="$(mktemp -d "$TMPDIR/athena-XXXXXX")"; }\n'
        'fetch_session() { printf \'{"setup_required":false}\\n\' > "$1"; }\n'
        'headless_setup() { printf "setup\\n" >> "$MARKER"; return 0; }\n'
        'headless_login() { printf "login\\n" >> "$MARKER"; return 0; }\n'
        'headless_submit_gemini() { return 0; }\n'
        'installation_complete() { return 0; }\n'
        "WANT_CLIENT=0\n"
        'if run_headless_mode; then echo rc=0; else echo rc=$?; fi\n'
        'cat "$MARKER"',
        MARKER=str(marker),
        TMPDIR=str(tmp_path),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    assert "login" in result.stdout
    assert "setup" not in result.stdout


def test_login_is_bounded_to_three_attempts(tmp_path: Path) -> None:
    marker = tmp_path / "calls"
    result = source_bash(
        'prompt_username() { printf "alice\\n"; }\n'
        'prompt_secret_once() { printf "wrong-password\\n"; }\n'
        'write_auth_body() { :; }\n'
        'api_request() { printf "call\\n" >> "$MARKER"; printf "401"; }\n'
        'json_field() { printf "Identifiants incorrects.\\n"; }\n'
        "WORK_DIR=$(mktemp -d \"$TMPDIR/athena-XXXXXX\")\n"
        "SESSION=/dev/null\n"
        'if headless_login "$SESSION"; then echo rc=0; else echo rc=$?; fi',
        MARKER=str(marker),
        TMPDIR=str(tmp_path),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=1" in result.stdout
    assert len(marker.read_text(encoding="utf-8").splitlines()) == 3


# --- 4. Clé Gemini facultative et refus ------------------------------------


def test_gemini_enter_skips_without_a_request(tmp_path: Path) -> None:
    marker = tmp_path / "calls"
    result = source_bash(
        'prompt_gemini_key() { printf "\\n"; }\n'
        'api_request() { printf "call\\n" >> "$MARKER"; printf "200"; }\n'
        "WORK_DIR=$(mktemp -d \"$TMPDIR/athena-XXXXXX\")\n"
        'headless_submit_gemini; printf "rc=%s\\n" "$?"',
        MARKER=str(marker),
        TMPDIR=str(tmp_path),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    assert not marker.exists()


def test_a_rejected_gemini_key_is_readable_and_incomplete(tmp_path: Path) -> None:
    result = source_bash(
        'prompt_gemini_key() { printf "not-a-real-key\\n"; }\n'
        'api_request() { printf "400"; }\n'
        'json_field() { printf "La vérification du Secret a échoué.\\n"; }\n'
        "WORK_DIR=$(mktemp -d \"$TMPDIR/athena-XXXXXX\")\n"
        'if headless_submit_gemini; then echo rc=0; else echo rc=$?; fi',
        TMPDIR=str(tmp_path),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=3" in result.stdout
    combined = (result.stdout + result.stderr).lower()
    assert "refus" in combined
    assert "incompl" in combined


def test_setup_prompts_the_password_twice_with_the_server_minimum() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")
    setup = function_section("headless_setup", "headless_login")
    prompt = function_section("prompt_password", "prompt_secret_once")

    assert 'json_field "$session" password_min_length' in setup
    assert 'prompt_password "$minimum"' in setup
    assert "read -r -s password < /dev/tty" in prompt
    assert "read -r -s confirmation < /dev/tty" in prompt
    assert "Trop court" in prompt
    assert "ne correspondent pas" in prompt


def test_headless_flow_orders_setup_master_key_confirmation_then_gemini() -> None:
    run = function_section("run_headless_mode", "uninstall")
    setup = function_section("headless_setup", "headless_login")

    assert run.index("headless_setup") < run.index("headless_submit_gemini")
    assert setup.index("api_request POST /api/setup") < setup.index(
        "display_master_key_once"
    )
    assert setup.index("display_master_key_once") < setup.index("confirm_enter")


def test_gemini_refusal_makes_the_whole_headless_run_exit_three(
    tmp_path: Path,
) -> None:
    result = source_bash(
        'require_curl_for_headless() { :; }\n'
        'require_terminal() { :; }\n'
        'prepare_headless_http() { WORK_DIR="$(mktemp -d "$TMPDIR/athena-XXXXXX")"; }\n'
        'fetch_session() { printf \'{"setup_required":false}\\n\' > "$1"; }\n'
        'headless_login() { return 0; }\n'
        'headless_submit_gemini() { return 3; }\n'
        'installation_complete() { return 1; }\n'
        "WANT_CLIENT=0\n"
        'if run_headless_mode; then echo rc=0; else echo rc=$?; fi',
        TMPDIR=str(tmp_path),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=3" in result.stdout


# --- 5. Corps JSON privés ---------------------------------------------------


def test_json_request_writers_create_private_valid_bodies(tmp_path: Path) -> None:
    work = tmp_path / "work"
    work.mkdir()

    result = source_bash(
        f'WORK_DIR="{work}"\n'
        "trap - EXIT\n"
        'write_json_credentials "$WORK_DIR/credentials.json" "alice" "correct-horse"\n'
        'write_json_value "$WORK_DIR/value.json" "secret-value"\n'
        'write_json_client_token "$WORK_DIR/token.json" "athena-local-client"\n'
        'for file in credentials.json value.json token.json; do\n'
        '    printf "%s %s\\n" "$(stat -c "%a" "$WORK_DIR/$file")" "$file"\n'
        "done",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    for line in result.stdout.splitlines():
        mode, _name = line.split()
        assert mode == "600", line

    assert json.loads((work / "credentials.json").read_text(encoding="utf-8")) == {
        "username": "alice",
        "password": "correct-horse",
    }
    assert json.loads((work / "value.json").read_text(encoding="utf-8")) == {
        "value": "secret-value"
    }
    assert json.loads((work / "token.json").read_text(encoding="utf-8")) == {
        "name": "athena-local-client",
        "kind": "client",
    }


# --- 6. Fichier de couplage avec Jeton -------------------------------------


def test_client_coupling_with_token_is_private_and_never_printed(
    tmp_path: Path,
) -> None:
    home = tmp_path / "home"
    home.mkdir()
    token = "ath_0123456789abcdef"

    result = source_bash(
        f'write_client_coupling_with_token "{token}"',
        HOME=str(home),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    config = home / ".config" / "athena" / "client.json"
    assert config.is_file(), result.stdout
    assert stat.S_IMODE(config.parent.stat().st_mode) == 0o700
    assert stat.S_IMODE(config.stat().st_mode) == 0o600
    stored = json.loads(config.read_text(encoding="utf-8"))
    assert stored == {
        "server_url": "ws://127.0.0.1:8765",
        "access_token": token,
    }
    assert token not in result.stdout + result.stderr


def test_client_coupling_with_token_overwrites_a_url_only_file(
    tmp_path: Path,
) -> None:
    home = tmp_path / "home"
    config_dir = home / ".config" / "athena"
    config_dir.mkdir(parents=True)
    config = config_dir / "client.json"
    config.write_text('{"server_url":"ws://127.0.0.1:8765"}\n', encoding="utf-8")
    config.chmod(0o600)

    result = source_bash(
        'write_client_coupling_with_token "ath_neuf"',
        HOME=str(home),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert json.loads(config.read_text(encoding="utf-8")) == {
        "server_url": "ws://127.0.0.1:8765",
        "access_token": "ath_neuf",
    }
    assert stat.S_IMODE(config.stat().st_mode) == 0o600


# --- 6. Harnais ------------------------------------------------------------


def test_headless_harness_drives_the_real_prompts() -> None:
    exp = (REPO_ROOT / "e2e" / "install" / "expect" / "headless.exp").read_text(
        encoding="utf-8"
    )
    runner = (REPO_ROOT / "e2e" / "install" / "run-in-container.sh").read_text(
        encoding="utf-8"
    )

    assert "spawn bash /work/install.sh --archive $archive --headless" in exp
    assert "Nom d'utilisateur : " in exp
    assert "Mot de passe \\(au moins" in exp
    assert "Confirmez le mot de passe : " in exp
    assert "Appuyez sur Entr" in exp
    assert "Clé Gemini \\(Entrée pour passer\\) : " in exp
    assert "log_file\n" in exp
    assert "log_file -a $logfile" in exp
    assert "log_user" not in exp
    assert "headless.exp" in runner
    assert "run_headless_scenarios" in runner
    assert "athena-e2e-invalid-key" in exp
    assert "assert_no_master_key_in_home" in runner
    assert "assert_token_not_persisted_in_logs" in runner


def test_headless_login_harness_reuses_an_existing_instance() -> None:
    exp = (REPO_ROOT / "e2e" / "install" / "expect" / "headless-login.exp").read_text(
        encoding="utf-8"
    )
    runner = (REPO_ROOT / "e2e" / "install" / "run-in-container.sh").read_text(
        encoding="utf-8"
    )

    assert "spawn bash /work/install.sh --archive $archive --headless" in exp
    assert "Nom d'utilisateur : " in exp
    assert "Mot de passe : " in exp
    assert "Confirmez le mot de passe : " not in exp
    assert "headless-login.exp" in runner
    assert "run_headless_login_scenario" in runner
    assert "connexion réussie" in runner
    assert "already_installed" in runner


# --- 7. Client HTTP : Origin, cookie jar, corps par fichier ----------------


def test_api_mutation_sends_origin_cookie_jar_and_body_file(
    tmp_path: Path,
) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    record = tmp_path / "curl-args"
    write_executable(
        bin_dir / "curl",
        f'#!/bin/sh\nprintf "%s\\n" "$@" > "{record}"\nprintf "200"\n',
    )
    work = tmp_path / "work"
    work.mkdir()
    body = tmp_path / "body.json"
    secret = "correct-horse-battery"
    body.write_text(json.dumps({"password": secret}), encoding="utf-8")

    result = source_bash(
        f'WORK_DIR="{work}"\n'
        'api_request PUT /api/secrets/GEMINI_API_KEY "$OUT" "$BODY"',
        PATH=f"{bin_dir}:{os.environ['PATH']}",
        OUT=str(tmp_path / "response.json"),
        BODY=str(body),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    recorded = record.read_text(encoding="utf-8").splitlines()
    assert "-b" in recorded and "-c" in recorded
    assert str(work / "console-cookies") in recorded
    assert "Origin: http://127.0.0.1:8767" in recorded
    assert "--data-binary" in recorded
    assert f"@{body}" in recorded
    assert "PUT" in recorded
    assert secret not in "\n".join(recorded), "aucun secret en argument de commande"


def test_api_request_relaxes_a_secure_ticket_cookie_for_loopback(
    tmp_path: Path,
) -> None:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    work = tmp_path / "work"
    work.mkdir()
    jar = work / "console-cookies"
    write_executable(
        bin_dir / "curl",
        f'#!/bin/sh\nprintf "#HttpOnly_127.0.0.1\\tFALSE\\t/\\tTRUE\\t0\\tathena_ticket\\tabc\\n" > "{jar}"\nprintf "200"\n',
    )

    result = source_bash(
        f'WORK_DIR="{work}"\n'
        'status="$(api_request GET /api/session "$OUT")"\n'
        'printf "status=%s\\n" "$status"\n'
        'awk -F "\\t" \'{ print $4, $6 }\' "$(headless_cookie_jar)"',
        PATH=f"{bin_dir}:{os.environ['PATH']}",
        OUT=str(tmp_path / "response.json"),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "status=200" in result.stdout
    assert "FALSE athena_ticket" in result.stdout


def test_cookie_jar_is_private_and_cleaned_with_the_work_dir(
    tmp_path: Path,
) -> None:
    work = tmp_path / "work"
    result = source_bash(
        f'WORK_DIR="{work}"\n'
        'mkdir -p "$WORK_DIR"\n'
        "prepare_headless_http\n"
        'printf "%s\\n" "$(stat -c "%a" "$(headless_cookie_jar)")"\n'
        "cleanup\n"
        'if [[ -e "$WORK_DIR" ]]; then echo present; else echo gone; fi',
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert result.stdout.splitlines()[0] == "600"
    assert result.stdout.splitlines()[-1] == "gone"


# --- 7. Aide et documentation ---------------------------------------------


def test_help_no_longer_calls_headless_upcoming() -> None:
    result = subprocess.run(
        ["bash", str(INSTALL_SH), "--help"],
        capture_output=True,
        text=True,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    help_text = result.stdout
    line = next(line for line in help_text.splitlines() if "--headless" in line)
    assert "à venir" not in line
    assert "terminal" in line.lower()


def test_deployment_contract_has_a_headless_section() -> None:
    doc = (REPO_ROOT / "docs" / "deploiement-local.md").read_text(encoding="utf-8")

    assert "Installation `--headless`" in doc
    assert "clé maître" in doc
    assert "athena-local-client" in doc
    assert "code 3" in doc or "code **3**" in doc
