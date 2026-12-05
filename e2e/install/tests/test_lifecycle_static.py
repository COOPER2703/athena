"""Tests légers du cycle de vie (#223), sans Docker.

Ils observent l'installateur par ses fonctions sourçables (guard
``BASH_SOURCE``) : ``uninstall`` retire le programme et les unités sans toucher
à l'état ni aux journaux, ``purge`` refuse tant que le mot ``PURGE`` n'est pas
tapé, et la bascule de ``current`` reste atomique. Aucun privilège n'est
requis et rien n'est écrit hors de ``tmp_path``.

Lancement ::

    python -m pytest e2e/install/tests
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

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


def run_install(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", str(INSTALL_SH), *args],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        start_new_session=True,
        timeout=60,
        check=False,
    )


def lifecycle_grep(result: subprocess.CompletedProcess[str], needle: str) -> bool:
    return needle in (result.stdout + result.stderr)


# --- 1. `--uninstall` : retire programme et unités, conserve l'état -------


def prepare_client_files(home: Path) -> tuple[Path, Path, Path]:
    """Crée l'unité utilisateur et le fichier de couplage d'un faux home."""
    unit_dir = home / ".config" / "systemd" / "user"
    unit_dir.mkdir(parents=True)
    unit = unit_dir / "athena-client.service"
    unit.write_text("[Unit]\n", encoding="utf-8")
    wants = unit_dir / "graphical-session.target.wants"
    wants.mkdir()
    (wants / "athena-client.service").symlink_to("../athena-client.service")

    coupling_dir = home / ".config" / "athena"
    coupling_dir.mkdir(parents=True)
    coupling = coupling_dir / "client.json"
    coupling.write_text('{"server_url": "ws://127.0.0.1:8765"}\n', encoding="utf-8")
    return unit, wants / "athena-client.service", coupling


def test_uninstall_removes_program_and_units_but_keeps_state(
    tmp_path: Path,
) -> None:
    home = tmp_path / "home"
    home.mkdir()
    unit, wants_link, coupling = prepare_client_files(home)
    steps = tmp_path / "steps"

    result = source_bash(
        "log() { :; }\n"
        "warn() { :; }\n"
        "require_sudo() { :; }\n"
        "systemctl() { printf 'systemctl %s\\n' \"$*\" >> \"$STEPS\"; return 0; }\n"
        "privileged() { local d=\"$1\"; shift; "
        "printf 'priv %s :: %s\\n' \"$d\" \"$*\" >> \"$STEPS\"; }\n"
        "privileged_soft() { local d=\"$1\"; shift; "
        "printf 'soft %s :: %s\\n' \"$d\" \"$*\" >> \"$STEPS\"; }\n"
        "uninstall\n"
        'printf "rc=0\\n"',
        HOME=str(home),
        STEPS=str(steps),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    log = steps.read_text(encoding="utf-8")

    # Arrêt et désactivation des deux unités, puis rechargement.
    assert "systemctl stop athena.service" in log
    assert "systemctl disable athena.service" in log
    assert "systemctl --user stop athena-client.service" in log
    assert "systemctl --user disable athena-client.service" in log
    assert "systemctl daemon-reload" in log

    # Programme, unité et configuration d'orchestration retirés.
    assert "/etc/systemd/system/athena.service" in log
    assert "/opt/athena" in log
    assert "/etc/athena" in log
    assert "/var/cache/athena" in log

    # État, journaux, Compte système et couplage client conservés.
    assert 'rm -rf -- "/var/lib/athena"' not in log
    assert 'rm -rf -- "/var/log/athena"' not in log
    assert "userdel" not in log
    assert "groupdel" not in log
    assert coupling.is_file(), "client.json doit survivre à --uninstall"

    # Les fichiers d'unité utilisateur sont partis.
    assert not unit.exists()
    assert not wants_link.exists()


def test_uninstall_never_removes_state_or_logs() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")
    section = text[
        text.index("remove_program_and_units() {") : text.index(
            "reload_units_after_removal() {"
        )
    ]

    assert "$STATE_DIR" not in section
    assert "$LOG_DIR" not in section
    assert "userdel" not in section
    assert "groupdel" not in section


def test_uninstall_summary_lists_what_remains(tmp_path: Path) -> None:
    home = tmp_path / "home"
    home.mkdir()
    result = source_bash(
        "require_sudo() { :; }\n"
        "systemctl() { return 0; }\n"
        "privileged() { :; }\n"
        "privileged_soft() { :; }\n"
        "uninstall",
        HOME=str(home),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    for remaining in (
        "/var/lib/athena",
        "/var/log/athena",
        "athena",
        "client.json",
    ):
        assert remaining in result.stdout, result.stdout


# --- 2. `--purge` : refus sans le mot tapé --------------------------------


def test_purge_refuses_without_the_typed_word_and_changes_nothing(
    tmp_path: Path,
) -> None:
    home = tmp_path / "home"
    config_dir = home / ".config" / "athena"
    config_dir.mkdir(parents=True)
    (config_dir / "client.json").write_text("{}\n", encoding="utf-8")
    steps = tmp_path / "steps"

    result = source_bash(
        "require_terminal() { :; }\n"
        "prompt_purge_confirmation() { return 1; }\n"
        "privileged() { printf 'priv %s\\n' \"$*\" >> \"$STEPS\"; }\n"
        "uninstall() { printf 'uninstall\\n' >> \"$STEPS\"; }\n"
        "purge\n"
        'printf "rc=0\\n"',
        HOME=str(home),
        STEPS=str(steps),
    )

    assert result.returncode == 1, result.stdout + result.stderr
    assert "rc=0" not in result.stdout
    assert not steps.exists() or steps.read_text(encoding="utf-8") == ""
    assert config_dir.is_dir(), "un refus de purge ne doit rien supprimer"
    assert lifecycle_grep(result, "annulée")


def test_purge_confirmation_asks_for_the_word_purge() -> None:
    # L'invite part sur /dev/tty (indisponible sous pytest) : on observe le
    # texte de la fonction, pas son exécution.
    text = INSTALL_SH.read_text(encoding="utf-8")
    assert "Tapez PURGE en toutes lettres" in text
    assert "purge_confirmation_prompt" in text


# --- 3. `--purge` : ordre des suppressions --------------------------------


def test_purge_with_confirmation_removes_everything_in_order(
    tmp_path: Path,
) -> None:
    home = tmp_path / "home"
    config_dir = home / ".config" / "athena"
    config_dir.mkdir(parents=True)
    (config_dir / "client.json").write_text("{}\n", encoding="utf-8")
    steps = tmp_path / "steps"

    result = source_bash(
        "require_terminal() { :; }\n"
        "prompt_purge_confirmation() { return 0; }\n"
        "uninstall() { printf 'uninstall\\n' >> \"$STEPS\"; }\n"
        "privileged() { printf 'priv %s\\n' \"$*\" >> \"$STEPS\"; }\n"
        "getent() { return 0; }\n"
        "purge\n"
        'printf "rc=0\\n"',
        HOME=str(home),
        STEPS=str(steps),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "rc=0" in result.stdout
    order = steps.read_text(encoding="utf-8").splitlines()

    assert order[0] == "uninstall"
    joined = "\n".join(order)
    positions = {
        "state": joined.index("/var/lib/athena"),
        "logs": joined.index("/var/log/athena"),
        "cache": joined.index("/var/cache/athena"),
        "user": joined.index("userdel athena"),
        "group": joined.index("groupdel athena"),
    }
    assert positions["state"] < positions["logs"] < positions["cache"]
    assert positions["cache"] < positions["user"] < positions["group"]
    assert not config_dir.exists(), "~/.config/athena doit être supprimé par --purge"


def test_purge_is_idempotent_when_account_is_already_gone(tmp_path: Path) -> None:
    home = tmp_path / "home"
    home.mkdir()
    steps = tmp_path / "steps"

    result = source_bash(
        "require_terminal() { :; }\n"
        "prompt_purge_confirmation() { return 0; }\n"
        "uninstall() { :; }\n"
        "privileged() { printf 'priv %s\\n' \"$*\" >> \"$STEPS\"; }\n"
        "getent() { return 1; }\n"
        "purge",
        HOME=str(home),
        STEPS=str(steps),
    )

    assert result.returncode == 0, result.stdout + result.stderr
    log = steps.read_text(encoding="utf-8")
    assert "userdel" not in log
    assert "groupdel" not in log


# --- 4. Mise à jour : bascule atomique de `current` -----------------------


def test_switch_current_points_to_the_new_release_and_keeps_the_old(
    tmp_path: Path,
) -> None:
    sandbox = tmp_path / "sandbox"
    releases = sandbox / "opt" / "athena" / "releases"
    old = releases / "1.0.0"
    new = releases / "2.0.0"
    old.mkdir(parents=True)
    new.mkdir(parents=True)
    current = sandbox / "opt" / "athena" / "current"
    current.symlink_to(old, target_is_directory=True)

    code = (
        "privileged() {\n"
        '    local d="$1"; shift\n'
        '    local -a translated=()\n'
        '    local arg\n'
        '    for arg in "$@"; do\n'
        '        arg="${arg//\\/opt\\/athena/$SANDBOX/opt/athena}"\n'
        '        translated+=("$arg")\n'
        "    done\n"
        '    "${translated[@]}"\n'
        "}\n"
        'RELEASE_VERSION="2.0.0"\n'
        "switch_current\n"
    )
    result = source_bash(code, SANDBOX=str(sandbox))

    assert result.returncode == 0, result.stdout + result.stderr
    assert current.resolve() == new.resolve()
    assert old.is_dir(), "l'ancienne version doit être conservée"


def test_update_harness_builds_a_second_archive_and_switches_current() -> None:
    runner = (REPO_ROOT / "e2e" / "install" / "run-in-container.sh").read_text(
        encoding="utf-8"
    )

    assert "run_update_scenario" in runner
    assert "make_next_archive" in runner
    assert "-next" in runner
    assert "SHA256SUMS" in runner
    # La version de l'archive fait foi, et l'ancienne reste dans releases/.
    assert "/opt/athena/releases/" in runner
    assert "readlink -f /opt/athena/current" in runner
    assert "assert_setup_required_false" in runner


def test_install_release_keeps_or_restores_an_existing_version() -> None:
    """Une version déjà installée est mise de côté, jamais supprimée d'emblée."""
    text = INSTALL_SH.read_text(encoding="utf-8")
    section = text[text.index("install_release() {"):text.index("switch_current() {")]

    assert 'local backup="${RELEASES_DIR}/.previous-${RELEASE_VERSION}-$$"' in section
    assert 'mv -- "$target" "$backup"' in section
    assert "had_previous=1" in section
    # En cas d'échec du venv ou du wheelhouse, l'ancienne version revient. Le
    # secours reste une étape privilégiée annoncée, jamais un sudo muet.
    assert 'privileged_soft "restauration de la version précédente' in section
    assert 'mv -- "$backup" "$target"' in section
    assert 'privileged_soft "retrait du répertoire incomplet' in section
    assert 'privileged "publication du répertoire de version' not in section


def test_install_server_switches_current_before_restarting() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")
    section = text[text.index("install_server()"):text.index("finish_installation()")]

    install = section.index("install_release\n")
    switch = section.index("switch_current\n")
    env = section.index("write_env_file\n")
    unit = section.index("write_unit_file\n")
    restart = section.index("enable_and_start_service\n")
    assert install < switch < env < unit < restart


# --- 5. Entrée, aide et documentation ------------------------------------


def test_uninstall_and_purge_do_not_fall_through_to_preflight() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")
    start = text.index("main() {")
    section = text[start:]

    uninstall_branch = section.index("if [[ $OPT_UNINSTALL -eq 1 ]]")
    purge_branch = section.index("if [[ $OPT_PURGE -eq 1 ]]")
    preflight = section.index("preflight\n")
    assert uninstall_branch < preflight
    assert purge_branch < preflight
    assert "exit 0" in section[uninstall_branch:purge_branch]
    assert "exit 0" in section[purge_branch:preflight]


def test_main_dispatches_uninstall_without_preflight() -> None:
    result = source_bash(
        "require_not_root() { :; }\n"
        "preflight() { echo preflight; }\n"
        "uninstall() { echo uninstall; }\n"
        "main --uninstall",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "uninstall" in result.stdout
    assert "preflight" not in result.stdout


def test_main_dispatches_purge_without_preflight() -> None:
    result = source_bash(
        "require_not_root() { :; }\n"
        "preflight() { echo preflight; }\n"
        "purge() { echo purge; }\n"
        "main --purge",
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "purge" in result.stdout
    assert "preflight" not in result.stdout


def test_main_maps_a_refused_purge_to_code_one() -> None:
    result = source_bash(
        "require_not_root() { :; }\n"
        "preflight() { echo preflight; }\n"
        "purge() { echo purge; return 1; }\n"
        "main --purge",
    )

    assert result.returncode == 1, result.stdout + result.stderr
    assert "preflight" not in result.stdout


def test_help_no_longer_calls_uninstall_or_purge_upcoming() -> None:
    result = run_install("--help")

    assert result.returncode == 0, result.stderr
    help_text = result.stdout
    uninstall_line = next(line for line in help_text.splitlines() if "--uninstall" in line)
    purge_line = next(line for line in help_text.splitlines() if "--purge" in line)
    assert "à venir" not in uninstall_line
    assert "à venir" not in purge_line
    assert "conserv" in uninstall_line.lower()
    assert "supprimer" in purge_line.lower()
    # Le refus explicite d'une purge non confirmée est documenté (code 1).
    assert "PURGE" in help_text
    assert "purge refusée" in help_text.lower()


def test_header_no_longer_calls_the_lifecycle_upcoming() -> None:
    text = INSTALL_SH.read_text(encoding="utf-8")
    header = text[: text.index("set -Eeuo pipefail")]

    assert "reste à livrer" not in header
    assert "n'est pas encore implémentée" not in text


def test_deployment_contract_has_a_complete_lifecycle_section() -> None:
    doc = (REPO_ROOT / "docs" / "deploiement-local.md").read_text(encoding="utf-8")
    start = doc.index("## 6. Cycle de vie")
    section = doc[start : doc.index("## 7. Dépannage", start)]

    assert "À remplir" not in section
    for expected in (
        "mise à jour",
        "--uninstall",
        "--purge",
        "PURGE",
        "/var/lib/athena",
        "/var/log/athena",
        "Retour arrière",
        "code 1",
    ):
        assert expected in section, f"« {expected} » absent de la section cycle de vie"


def test_agents_mentions_the_lifecycle_is_delivered() -> None:
    agents = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")

    assert "Le cycle\nde vie arrive par le ticket #223." not in agents
    assert "#223" in agents
