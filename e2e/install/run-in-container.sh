#!/usr/bin/env bash
#
# Scénarios exécutés DANS le conteneur systemd Debian ou Arch (#219/#220/#224).
#
# `run.py` copie l'archive réelle et ce script dans /work, puis lance :
#   * refus root, port occupé, distribution inconnue (avant toute écriture) ;
#   * installation réelle via `expect` en tant que `tester` ;
#   * assertions service/santé/SPA/loopback/propriétaires/modes ;
#   * création du Compte, drop-in GEMINI_API_KEY factice pour ouvrir 8765/8766,
#     second passage idempotent sans perte de données ;
#   * client desktop (#220) : menu 2, fichier 0600/0700 sans Jeton, unité
#     `systemd --user` activée, page `/api/state`, puis scénario sans session
#     graphique (unité non démarrée) ;
#   * mode --headless (#222) : instance neuve, clé Gemini invalide (code 3),
#     puis clé effective par drop-in, Jeton forgé, client connecté.
#   * cycle de vie (#223), relancé en mode `lifecycle` après le test de boot :
#     --uninstall conserve l'état et retire programme/unités, réinstallation
#     de la même archive sans nouvelle Installation, --purge refusée (rien)
#     puis confirmée (tout effacé, Compte système absent).
#
# Le redémarrage du conteneur (boot) est piloté par run.py.

set -Eeuo pipefail

readonly ARCHIVE="/work/archive.tar.gz"
readonly INSTALL="/work/install.sh"
readonly EXPECT_SCRIPT="/work/expect/server-ok.exp"
readonly CLIENT_EXPECT_SCRIPT="/work/expect/client.exp"
readonly CONSOLE_EXPECT_SCRIPT="/work/expect/console.exp"
readonly HEADLESS_EXPECT_SCRIPT="/work/expect/headless.exp"
readonly HEADLESS_LOGIN_EXPECT_SCRIPT="/work/expect/headless-login.exp"
readonly LOG="/tmp/install.log"
readonly CLIENT_LOG="/tmp/client.log"
readonly CLIENT_LOG_NOGUI="/tmp/client-nogui.log"
readonly CONSOLE_LOG="/tmp/console.log"
readonly HEADLESS_LOG="/tmp/headless-invalid.log"
readonly HEADLESS_LOG_COMPLETE="/tmp/headless-complete.log"
readonly HEADLESS_LOGIN_LOG="/tmp/headless-login.log"
readonly UPDATE_LOG="/tmp/update.log"
readonly LIFECYCLE_EXPECT_SCRIPT="/work/expect/lifecycle.exp"
readonly PURGE_EXPECT_SCRIPT="/work/expect/purge.exp"
readonly LIFECYCLE_LOG="/tmp/lifecycle-uninstall.log"
readonly REINSTALL_LOG="/tmp/lifecycle-reinstall.log"
readonly PURGE_WRONG_LOG="/tmp/purge-wrong.log"
readonly PURGE_LOG="/tmp/purge.log"

# `all` exécute l'installation et ses modes ; `lifecycle` (relancé par run.py
# après le test de boot) exécute uniquement le cycle de vie.
readonly SCENARIO_MODE="${1:-all}"

fail() {
    printf 'ÉCHEC : %s\n' "$*" >&2
    if [[ -f "$LOG" ]]; then
        printf "\n--- sortie de l'installateur ---\n" >&2
        tail -n 120 "$LOG" >&2 || true
    fi
    exit 1
}

log() {
    printf '\n== %s\n' "$*"
}

wait_health() {
    local attempt
    for attempt in $(seq 1 120); do
        if curl -fsS --max-time 2 "http://127.0.0.1:8767/healthz" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

assert_active() {
    local state
    state="$(systemctl is-active athena 2>/dev/null || true)"
    [[ "$state" == "active" ]] || fail "athena n'est pas active (état : ${state:-inconnu})."
}

assert_health() {
    wait_health || fail "http://127.0.0.1:8767/healthz ne répond pas 200."
}

assert_spa() {
    local body
    body="$(curl -fsS --max-time 5 "http://127.0.0.1:8767/" || true)"
    [[ "$body" == *'id="root"'* ]] || fail "la SPA n'est pas servie sur /."
}

assert_paths() {
    local dir owner link_target shell

    getent passwd athena >/dev/null 2>&1 || fail "le compte système athena est absent."
    getent group athena >/dev/null 2>&1 || fail "le groupe système athena est absent."
    shell="$(getent passwd athena | cut -d: -f7)"
    # Le chemin de nologin varie (Debian: /usr/sbin, Arch: /usr/bin derrière
    # /sbin) : c'est le shell réellement enregistré qui doit exister.
    [[ -n "$shell" && -x "$shell" ]] \
        || fail "le shell du compte athena est introuvable ou non exécutable : ${shell:-vide}."

    for dir in /var/lib/athena /var/log/athena /var/cache/athena; do
        [[ -d "$dir" ]] || fail "$dir absent."
        owner="$(stat -c '%U:%G' "$dir")"
        [[ "$owner" == "athena:athena" ]] || fail "$dir appartient à $owner, athena:athena attendu."
        if find "$dir" -maxdepth 0 -perm /022 -print -quit | grep -q .; then
            fail "$dir est accessible en écriture au groupe ou aux autres."
        fi
    done

    [[ "$(stat -c '%a %U:%G' /etc/athena/athena.env)" == "640 root:athena" ]] \
        || fail "/etc/athena/athena.env doit être 640 root:athena, obtenu $(stat -c '%a %U:%G' /etc/athena/athena.env)."

    [[ -L /opt/athena/current ]] || fail "/opt/athena/current n'est pas un lien symbolique."
    link_target="$(readlink -f /opt/athena/current)"
    case "$link_target" in
        /opt/athena/releases/*) ;;
        *) fail "/opt/athena/current ne pointe pas dans releases/ (${link_target})." ;;
    esac
    [[ -x "$link_target/venv/bin/python" ]] || fail "venv absent du lien current."
    [[ -x "$link_target/bin/athena-server" ]] || fail "bin/athena-server absent du lien current."
    [[ -f "$link_target/web/dist/index.html" ]] || fail "web/dist/index.html absent du lien current."
    [[ -d "$link_target/plugins" ]] || fail "plugins/ absent du lien current."
}

assert_loopback() {
    local port addresses address suffix attempt all

    # Les trois surfaces peuvent s'ouvrir juste après /healthz : on laisse
    # jusqu'à 60 s au transport et au Webhook pour se lier.
    for attempt in $(seq 1 60); do
        all=1
        for port in 8765 8766 8767; do
            suffix=":${port}"
            addresses="$(ss -ltnH | awk -v suffix="$suffix" 'substr($4, length($4) - length(suffix) + 1) == suffix { print $4 }')"
            [[ -n "$addresses" ]] || all=0
        done
        if [[ "$all" -eq 1 ]]; then
            break
        fi
        sleep 1
    done

    for port in 8765 8766 8767; do
        suffix=":${port}"
        addresses="$(ss -ltnH | awk -v suffix="$suffix" 'substr($4, length($4) - length(suffix) + 1) == suffix { print $4 }')"
        [[ -n "$addresses" ]] || fail "le port $port n'est lié par aucune surface."
        while IFS= read -r address; do
            [[ -n "$address" ]] || continue
            case "$address" in
                127.0.0.1:"$port"|"[::1]:$port") ;;
                *) fail "le port $port est lié hors loopback : $address" ;;
            esac
        done <<<"$addresses"
    done
}

assert_setup_required_false() {
    local session
    session="$(curl -fsS --max-time 5 "http://127.0.0.1:8767/api/session")"
    if ! grep -Eq '"setup_required"[[:space:]]*:[[:space:]]*false' <<<"$session"; then
        fail "setup_required n'est pas false après création du Compte : $session"
    fi
}

assert_setup_required_true() {
    local session
    session="$(curl -fsS --max-time 5 "http://127.0.0.1:8767/api/session")"
    if ! grep -Eq '"setup_required"[[:space:]]*:[[:space:]]*true' <<<"$session"; then
        fail "setup_required devrait être true sur une instance neuve : $session"
    fi
}

assert_session_flag() {
    local flag="$1"
    local expected="$2"
    local session
    session="$(curl -fsS --max-time 5 "http://127.0.0.1:8767/api/session")"
    if ! grep -Eq "\"${flag}\"[[:space:]]*:[[:space:]]*${expected}" <<<"$session"; then
        fail "${flag} devrait valoir ${expected} : $session"
    fi
}

# --- Client desktop (#220) ------------------------------------------------

# Environnement commun au gestionnaire systemd --user de `tester`. Le home est
# explicite : `runuser` sans `--login` ne le remplace pas.
as_tester() {
    runuser -u tester -- env \
        HOME=/home/tester \
        XDG_RUNTIME_DIR=/run/user/1000 \
        DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
        "$@"
}

# Même environnement, sans session graphique simulée.
as_tester_nodisplay() {
    runuser -u tester -- env \
        -u DISPLAY \
        -u WAYLAND_DISPLAY \
        HOME=/home/tester \
        XDG_RUNTIME_DIR=/run/user/1000 \
        DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
        "$@"
}

start_user_manager() {
    log "démarrage du gestionnaire systemd --user de tester (user@1000.service)"
    loginctl enable-linger tester >/dev/null 2>&1 || true
    install -d -o tester -g tester -m 0700 /run/user/1000
    systemctl start user@1000.service || true

    local attempt state
    for attempt in $(seq 1 30); do
        state="$(as_tester systemctl --user is-system-running 2>/dev/null || true)"
        case "$state" in
            running|degraded) return 0 ;;
        esac
        sleep 1
    done
    fail "le gestionnaire systemd --user de tester n'a pas démarré (état : ${state:-inconnu})."
}

client_unit_state() {
    as_tester systemctl --user "$1" athena-client 2>/dev/null | tr -d '[:space:]' || true
}

run_client_scenarios() {
    local config config_dir unit body attempt state

    start_user_manager

    log "scénario client : menu 2, session graphique simulée"
    as_tester env DISPLAY=:0 expect -f "$CLIENT_EXPECT_SCRIPT" "$ARCHIVE" "$CLIENT_LOG" \
        || fail "le scénario client (menu 2, session graphique) a échoué."

    grep -q "choix : Serveur + client desktop" "$CLIENT_LOG" \
        || fail "le menu n'a pas enregistré le choix « Serveur + client desktop »."
    log "scénario client : sans micro (avertissement, page vivante)"
    grep -qi "micro\|Veille" "$CLIENT_LOG" \
        || fail "l'avertissement micro/Veille est absent du journal client."
    grep -q "rien à réinstaller" "$CLIENT_LOG" \
        || fail "le scénario client aurait dû être un no-op serveur (même version)."

    config_dir="/home/tester/.config/athena"
    config="$config_dir/client.json"
    [[ -d "$config_dir" ]] || fail "dossier de couplage absent : $config_dir."
    [[ "$(stat -c '%a' "$config_dir")" == "700" ]] \
        || fail "$config_dir doit être 0700, obtenu $(stat -c '%a' "$config_dir")."
    [[ -f "$config" ]] || fail "fichier de couplage absent : $config."
    [[ "$(stat -c '%a' "$config")" == "600" ]] \
        || fail "$config doit être 0600, obtenu $(stat -c '%a' "$config")."
    grep -q '"server_url"[[:space:]]*:[[:space:]]*"ws://127.0.0.1:8765"' "$config" \
        || fail "server_url attendu dans $config : $(cat "$config")"
    if grep -qi "access_token" "$config"; then
        fail "le mode Console ne doit écrire aucun Jeton dans $config."
    fi

    unit="/home/tester/.config/systemd/user/athena-client.service"
    [[ -f "$unit" ]] || fail "unité client absente : $unit."
    state="$(client_unit_state is-enabled)"
    [[ "$state" == "enabled" ]] \
        || fail "athena-client devrait être enabled (état : ${state:-inconnu})."
    state="$(client_unit_state is-active)"
    [[ "$state" == "active" ]] || fail "athena-client devrait être actif en session graphique simulée (état : ${state:-inconnu}).
$(as_tester journalctl --user -u athena-client -n 40 --no-pager 2>&1 || true)"

    log "assertion GET /api/state (aucun Jeton en mode Console)"
    body=""
    for attempt in $(seq 1 30); do
        body="$(curl -fsS --max-time 2 "http://127.0.0.1:8768/api/state" 2>/dev/null || true)"
        [[ -n "$body" ]] && break
        sleep 1
    done
    [[ -n "$body" ]] || fail "GET http://127.0.0.1:8768/api/state ne répond pas."
    grep -Eq '"token_configured"[[:space:]]*:[[:space:]]*false' <<<"$body" \
        || fail "token_configured devrait être false en mode Console : $body"

    log "scénario client : sans session graphique (unité installée, non démarrée)"
    as_tester systemctl --user stop athena-client >/dev/null 2>&1 || true
    as_tester_nodisplay expect -f "$CLIENT_EXPECT_SCRIPT" "$ARCHIVE" "$CLIENT_LOG_NOGUI" \
        || fail "le scénario client sans session graphique a échoué."
    grep -q "prochaine ouverture de session" "$CLIENT_LOG_NOGUI" \
        || fail "le message « prochaine ouverture de session » est absent."
    state="$(client_unit_state is-enabled)"
    [[ "$state" == "enabled" ]] \
        || fail "sans session graphique, l'unité doit rester enabled (état : ${state:-inconnu})."
    state="$(client_unit_state is-active)"
    [[ "$state" != "active" ]] \
        || fail "sans session graphique, athena-client ne doit pas être démarré."
}

# --- Mode --headless (#222) ----------------------------------------------

remove_gemini_dropin() {
    rm -f /etc/systemd/system/athena.service.d/e2e.conf
    systemctl daemon-reload
}

install_gemini_dropin() {
    install -d -m 0755 /etc/systemd/system/athena.service.d
    cat >/etc/systemd/system/athena.service.d/e2e.conf <<'EOF'
[Service]
# Clé factice : elle ouvre le transport et le Webhook sans appel réseau.
# Le validateur réel n'est pas sollicité tant qu'aucune Session ne démarre.
Environment=GEMINI_API_KEY=athena-e2e-not-a-real-key
EOF
    systemctl daemon-reload
}

# Repart d'une instance neuve sans toucher au programme ni aux journaux : les
# bases d'auth et de réglages et la clé maître sont l'état de l'Installation.
reset_auth_state() {
    systemctl stop athena >/dev/null 2>&1 || true
    rm -f \
        /var/lib/athena/auth.db /var/lib/athena/auth.db-wal /var/lib/athena/auth.db-shm \
        /var/lib/athena/settings.db /var/lib/athena/settings.db-wal /var/lib/athena/settings.db-shm \
        /var/lib/athena/master.key /var/lib/athena/plugins.json
    systemctl start athena
    assert_health
}

assert_no_master_key_in_home() {
    local key
    [[ -f /var/lib/athena/master.key ]] || fail "clé maître absente après l'Installation."
    key="$(tr -d '[:space:]' </var/lib/athena/master.key)"
    [[ -n "$key" ]] || fail "clé maître vide."
    if grep -R -qF -- "$key" /home/tester 2>/dev/null; then
        fail "une copie de la clé maître existe dans le home de tester."
    fi
    if find /home/tester -name 'master.key' -print -quit | grep -q .; then
        fail "un fichier master.key existe dans le home de tester."
    fi
}

wait_for_client_connected() {
    local body attempt state unit_log
    body=""
    for attempt in $(seq 1 60); do
        body="$(curl -fsS --max-time 2 "http://127.0.0.1:8768/api/state" 2>/dev/null || true)"
        if grep -Eq '"connection"[[:space:]]*:[[:space:]]*"connected"' <<<"$body"; then
            return 0
        fi
        sleep 1
    done
    state="$(client_unit_state is-active)"
    unit_log="$(as_tester journalctl --user -u athena-client -n 60 --no-pager 2>&1 || true)"
    fail "le client n'a pas atteint « connected » en 60 s (unité : ${state:-inconnu}) : ${body:-aucune réponse}
--- journal athena-client ---
${unit_log}"
}

assert_no_browser_opened() {
    if [[ -s /tmp/opened-urls ]]; then
        fail "le mode --headless a ouvert un navigateur : $(cat /tmp/opened-urls)"
    fi
}

assert_token_not_persisted_in_logs() {
    local token logfile
    token="$(sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\(ath_[^"]*\)".*/\1/p' \
        /home/tester/.config/athena/client.json)"
    [[ -n "$token" ]] || fail "aucun Jeton dans ~/.config/athena/client.json."
    for logfile in /tmp/*.log; do
        [[ -f "$logfile" ]] || continue
        if grep -qF -- "$token" "$logfile" 2>/dev/null; then
            fail "le Jeton apparaît dans la sortie persistée $logfile."
        fi
    done
    if grep -R -qF -- "$token" /var/log/athena 2>/dev/null; then
        fail "le Jeton apparaît dans /var/log/athena."
    fi
}

run_headless_scenarios() {
    local config

    start_user_manager

    log "headless (a) : clé Gemini invalide, refus lisible, code 3"
    remove_gemini_dropin
    reset_auth_state
    assert_setup_required_true
    : >/tmp/opened-urls
    as_tester env DISPLAY=:0 expect -f "$HEADLESS_EXPECT_SCRIPT" \
        "$ARCHIVE" 1 invalid 3 "$HEADLESS_LOG" \
        || fail "le scénario --headless avec clé Gemini invalide a échoué."
    assert_active
    assert_health
    assert_setup_required_false
    assert_session_flag installation_complete false
    assert_session_flag gemini_configured false
    grep -qi "clé Gemini refusée" "$HEADLESS_LOG" \
        || fail "le refus de la clé Gemini n'est pas lisible dans le journal headless."
    grep -qi "incompl" "$HEADLESS_LOG" \
        || fail "le journal headless n'annonce pas une Installation incomplète."
    assert_no_browser_opened
    assert_no_master_key_in_home

    log "headless (b) : clé effective par drop-in, Entrée, Jeton, client connecté"
    reset_auth_state
    install_gemini_dropin
    systemctl restart athena
    assert_health
    assert_setup_required_true
    assert_session_flag gemini_configured true
    as_tester systemctl --user stop athena-client >/dev/null 2>&1 || true
    : >/tmp/opened-urls
    as_tester env DISPLAY=:0 expect -f "$HEADLESS_EXPECT_SCRIPT" \
        "$ARCHIVE" 2 skip 0 "$HEADLESS_LOG_COMPLETE" \
        || fail "le scénario --headless complet a échoué."
    assert_active
    assert_health
    assert_setup_required_false
    assert_session_flag installation_complete true
    assert_session_flag gemini_configured true
    assert_no_browser_opened
    assert_no_master_key_in_home

    config="/home/tester/.config/athena/client.json"
    [[ "$(stat -c '%a' "$(dirname "$config")")" == "700" ]] \
        || fail "le dossier de couplage doit être 0700."
    [[ "$(stat -c '%a' "$config")" == "600" ]] \
        || fail "$config doit être 0600, obtenu $(stat -c '%a' "$config")."
    grep -Eq '"server_url"[[:space:]]*:[[:space:]]*"ws://127.0.0.1:8765"' "$config" \
        || fail "server_url attendu dans $config : $(cat "$config")"
    grep -Eq '"access_token"[[:space:]]*:[[:space:]]*"ath_[^"]+"' "$config" \
        || fail "access_token attendu dans $config : $(cat "$config")"
    wait_for_client_connected
    assert_token_not_persisted_in_logs
    assert_loopback
}

# --- Connexion --headless sur une instance existante ----------------------

run_headless_login_scenario() {
    log "headless (c) : connexion à l'instance existante, jamais de setup"
    as_tester env DISPLAY=:0 expect -f "$HEADLESS_LOGIN_EXPECT_SCRIPT" \
        "$ARCHIVE" "$HEADLESS_LOGIN_LOG" \
        || fail "le scénario --headless de connexion à une instance existante a échoué."

    assert_active
    assert_health
    assert_setup_required_false
    assert_session_flag installation_complete true
    grep -q "connexion réussie" "$HEADLESS_LOGIN_LOG" \
        || fail "le journal de connexion --headless n'annonce pas la connexion réussie."
    if grep -q "already_installed" "$HEADLESS_LOGIN_LOG"; then
        fail "l'instance existante ne doit pas repasser par le setup (already_installed)."
    fi
    if grep -q "Clé maître" "$HEADLESS_LOGIN_LOG"; then
        fail "une instance existante ne doit pas réafficher de clé maître."
    fi
}

# --- Mise à jour vers une seconde version --------------------------------

# Fabrique une seconde archive à partir de la première : seule VERSION change,
# puis les sommes internes et le SHA256SUMS voisin sont recalculés. Le VERSION
# de l'archive fait foi pour install.sh.
make_next_archive() {
    local next_version="$1"
    local staging="/work/update-staging"
    local destination="/work/update"

    rm -rf -- "$staging"
    mkdir -p -- "$staging" "$destination"
    tar -xzf "$ARCHIVE" -C "$staging"

    printf '%s\n' "$next_version" > "$staging/athena/VERSION"
    (
        cd "$staging/athena" \
            && find . -type f ! -name SHA256SUMS -printf '%P\0' \
            | LC_ALL=C sort -z \
            | xargs -0 sha256sum > SHA256SUMS
    )

    rm -f -- "$destination/archive.tar.gz" "$destination/SHA256SUMS"
    tar --sort=name --owner=0 --group=0 --numeric-owner \
        -C "$staging" -czf "$destination/archive.tar.gz" athena
    ( cd "$destination" && sha256sum archive.tar.gz > SHA256SUMS )
    rm -rf -- "$staging"
}

run_update_scenario() {
    local old_release next_version current

    old_release="$(readlink -f /opt/athena/current)"
    [[ -f "$old_release/VERSION" ]] \
        || fail "VERSION introuvable dans la version active : $old_release."
    next_version="$(tr -d '[:space:]' < "$old_release/VERSION")-next"
    [[ -n "$next_version" && "$next_version" != "-next" ]] \
        || fail "impossible de dériver une seconde version depuis $old_release/VERSION."

    log "mise à jour : fabrication d'une seconde archive ($next_version)"
    make_next_archive "$next_version"

    log "mise à jour : installation de l'archive $next_version"
    runuser -u tester -- expect -f "$EXPECT_SCRIPT" \
        /work/update/archive.tar.gz "$UPDATE_LOG" \
        || fail "la mise à jour vers $next_version a échoué."

    assert_active
    assert_health
    assert_setup_required_false

    current="$(readlink -f /opt/athena/current)"
    [[ "$current" == "/opt/athena/releases/$next_version" ]] \
        || fail "current devrait pointer /opt/athena/releases/$next_version, obtenu $current."
    [[ -d "/opt/athena/releases/$next_version" ]] \
        || fail "la nouvelle version $next_version est absente de releases/."
    [[ -d "$old_release" ]] \
        || fail "l'ancienne version $old_release doit subsister dans releases/."
    [[ -f /var/lib/athena/master.key ]] \
        || fail "la mise à jour doit conserver l'état (master.key absent)."
    grep -q "version détectée : $next_version" "$UPDATE_LOG" \
        || fail "le journal de mise à jour ne mentionne pas la version $next_version."
}

# --- Cycle de vie (#223) --------------------------------------------------

assert_path_absent() {
    local path="$1"
    local moment="$2"
    [[ ! -e "$path" ]] || fail "$path devrait être absent après ${moment}."
}

assert_path_present() {
    local path="$1"
    local moment="$2"
    [[ -e "$path" ]] || fail "$path devrait subsister après ${moment}."
}

run_lifecycle_scenarios() {
    local state master_before config unit_dir

    start_user_manager

    # Point de départ : l'Installation applicative du scénario --headless (b).
    assert_active
    assert_health
    assert_setup_required_false
    [[ -f /var/lib/athena/master.key ]] || fail "clé maître absente avant le cycle de vie."
    master_before="$(tr -d '[:space:]' </var/lib/athena/master.key)"
    config="/home/tester/.config/athena/client.json"
    [[ -f "$config" ]] || fail "fichier de couplage absent avant le cycle de vie : $config."
    unit_dir="/home/tester/.config/systemd/user"
    [[ -f "$unit_dir/athena-client.service" ]] \
        || fail "unité client absente avant le cycle de vie."

    log "cycle de vie : --uninstall retire programme et unités, conserve l'état"
    as_tester env DISPLAY=:0 expect -f "$LIFECYCLE_EXPECT_SCRIPT" "$LIFECYCLE_LOG" \
        || fail "install.sh --uninstall a échoué."
    grep -q "désinstallation terminée" "$LIFECYCLE_LOG" \
        || fail "le récapitulatif de désinstallation est absent."
    grep -q "/var/lib/athena" "$LIFECYCLE_LOG" \
        || fail "le message de --uninstall ne liste pas l'état conservé."

    assert_path_absent /etc/systemd/system/athena.service "--uninstall"
    assert_path_absent /opt/athena "--uninstall"
    assert_path_absent /etc/athena "--uninstall"
    assert_path_absent /var/cache/athena "--uninstall"
    assert_path_absent "$unit_dir/athena-client.service" "--uninstall"
    assert_path_absent \
        "$unit_dir/graphical-session.target.wants/athena-client.service" "--uninstall"

    assert_path_present /var/lib/athena "--uninstall"
    assert_path_present /var/log/athena "--uninstall"
    assert_path_present "$config" "--uninstall"
    getent passwd athena >/dev/null 2>&1 \
        || fail "le Compte système athena doit être conservé par --uninstall."
    [[ "$(tr -d '[:space:]' </var/lib/athena/master.key)" == "$master_before" ]] \
        || fail "la clé maître a changé pendant --uninstall."
    state="$(systemctl is-active athena 2>/dev/null || true)"
    [[ "$state" != "active" ]] || fail "athena doit être arrêté après --uninstall."

    log "cycle de vie : réinstallation de la même archive sans nouvelle Installation"
    if ! runuser -u tester -- expect -f "$EXPECT_SCRIPT" "$ARCHIVE" "$REINSTALL_LOG"; then
        fail "la réinstallation après --uninstall a échoué."
    fi
    assert_active
    assert_health
    assert_setup_required_false
    if grep -q "rien à réinstaller" "$REINSTALL_LOG"; then
        fail "la réinstallation après --uninstall ne devait pas être un no-op."
    fi
    [[ "$(tr -d '[:space:]' </var/lib/athena/master.key)" == "$master_before" ]] \
        || fail "la réinstallation a changé la clé maître (l'état n'a pas été retrouvé)."

    log "cycle de vie : --purge refusée ne modifie rien"
    as_tester env DISPLAY=:0 expect -f "$PURGE_EXPECT_SCRIPT" wrong 1 "$PURGE_WRONG_LOG" \
        || fail "une purge non confirmée devait rendre le code 1."
    grep -qi "annulée" "$PURGE_WRONG_LOG" \
        || fail "le refus de purge n'est pas lisible."
    assert_active
    assert_health
    assert_path_present /opt/athena "une purge refusée"
    assert_path_present /var/lib/athena "une purge refusée"
    getent passwd athena >/dev/null 2>&1 \
        || fail "une purge refusée ne doit pas supprimer le Compte système."

    log "cycle de vie : --purge confirmée efface tout"
    as_tester env DISPLAY=:0 expect -f "$PURGE_EXPECT_SCRIPT" confirm 0 "$PURGE_LOG" \
        || fail "la purge confirmée a échoué."
    grep -q "purge terminée" "$PURGE_LOG" || fail "le message de purge est absent."

    assert_path_absent /var/lib/athena "--purge"
    assert_path_absent /var/log/athena "--purge"
    assert_path_absent /opt/athena "--purge"
    assert_path_absent /etc/athena "--purge"
    assert_path_absent /var/cache/athena "--purge"
    assert_path_absent /home/tester/.config/athena "--purge"
    if getent passwd athena >/dev/null 2>&1; then
        fail "le Compte système athena devrait être supprimé par --purge."
    fi
    state="$(systemctl is-active athena 2>/dev/null || true)"
    [[ "$state" != "active" ]] || fail "athena doit être arrêté après --purge."
}

# --- Préparation ----------------------------------------------------------

[[ -f "$ARCHIVE" ]] || fail "archive absente : $ARCHIVE (lancez run.py --archive …)."
[[ -f "$EXPECT_SCRIPT" ]] || fail "script expect absent : $EXPECT_SCRIPT."
[[ -f "$CLIENT_EXPECT_SCRIPT" ]] || fail "script expect absent : $CLIENT_EXPECT_SCRIPT."
[[ -f "$CONSOLE_EXPECT_SCRIPT" ]] || fail "script expect absent : $CONSOLE_EXPECT_SCRIPT."
[[ -f "$HEADLESS_EXPECT_SCRIPT" ]] || fail "script expect absent : $HEADLESS_EXPECT_SCRIPT."
[[ -f "$HEADLESS_LOGIN_EXPECT_SCRIPT" ]] || fail "script expect absent : $HEADLESS_LOGIN_EXPECT_SCRIPT."
[[ -f "$LIFECYCLE_EXPECT_SCRIPT" ]] || fail "script expect absent : $LIFECYCLE_EXPECT_SCRIPT."
[[ -f "$PURGE_EXPECT_SCRIPT" ]] || fail "script expect absent : $PURGE_EXPECT_SCRIPT."

log "préparation de /work"
mkdir -p /work
chmod 0644 "$ARCHIVE"
# run.py copie le tarball sous un nom neutre ; le manifeste voisin est
# recalculé ici pour exercer le vrai chemin SHA-256 de install.sh sans
# dépendre du nom publié.
( cd /work && sha256sum "$(basename "$ARCHIVE")" >SHA256SUMS )
tar -xzf "$ARCHIVE" -C /work athena/install.sh
install -m 0755 /work/athena/install.sh "$INSTALL"
rm -rf /work/athena

# Faux navigateur : trace les URL ouvertes par le mode Console (#221).
# Le fichier est lisible et inscriptible par tester, puisque install.sh tourne
# sous son compte et expect y copie une preuve.
cat >/usr/local/bin/xdg-open <<'EOF'
#!/bin/sh
printf '%s\n' "$1" >>/tmp/opened-urls
EOF
chmod 0755 /usr/local/bin/xdg-open
: >/tmp/opened-urls
chmod 0666 /tmp/opened-urls
rm -f /tmp/console-waiting /tmp/opened-urls.early

# Le cycle de vie est relancé séparément par run.py après le test de
# redémarrage : purger ici supprimerait le service que ce test doit retrouver.
if [[ "$SCENARIO_MODE" == "lifecycle" ]]; then
    run_lifecycle_scenarios
    log "OK : cycle de vie --uninstall, réinstallation et --purge vérifiés"
    exit 0
fi

# --- Refus avant toute écriture ------------------------------------------

log "refus du lancement en root"
set +e
root_output="$(bash "$INSTALL" --archive "$ARCHIVE" 2>&1)"
root_status=$?
set -e
[[ "$root_status" -eq 1 ]] || fail "root devrait être refusé avec le code 1 (obtenu $root_status)."
grep -qi "root" <<<"$root_output" || fail "le refus de root ne mentionne pas root."
grep -qi "sudo" <<<"$root_output" || fail "le refus de root ne mentionne pas sudo."

log "refus d'un port occupé"
nc -l 127.0.0.1 8767 >/dev/null 2>&1 &
nc_pid=$!
sleep 0.5
set +e
port_output="$(runuser -u tester -- bash "$INSTALL" --archive "$ARCHIVE" 2>&1)"
port_status=$?
set -e
kill "$nc_pid" 2>/dev/null || true
wait "$nc_pid" 2>/dev/null || true
[[ "$port_status" -eq 1 ]] || fail "un port occupé devrait être refusé avec le code 1 (obtenu $port_status)."
grep -qi "port" <<<"$port_output" || fail "le refus de port ne mentionne pas les ports."

log "refus d'une distribution inconnue"
printf 'ID=fedora\n' >/tmp/os-release-fake
set +e
distro_output="$(runuser -u tester -- bash -c 'source /work/install.sh; detect_distro /tmp/os-release-fake' 2>&1)"
distro_status=$?
set -e
[[ "$distro_status" -eq 1 ]] || fail "une distribution inconnue devrait être refusée (code 1, obtenu $distro_status)."
grep -qi "distribution" <<<"$distro_output" || fail "le refus de distribution ne mentionne pas la distribution."

# --- Premier passage : installation réelle ------------------------------

log "premier passage de install.sh (expect, utilisateur tester)"
if ! runuser -u tester -- expect -f "$EXPECT_SCRIPT" "$ARCHIVE" "$LOG"; then
    fail "le premier passage de install.sh a échoué."
fi

[[ -f "$LOG" ]] || fail "expect n'a écrit aucun journal."
grep -q "installation terminée" "$LOG" || fail "le récapitulatif d'installation est absent."
grep -q "Console      : http://127.0.0.1:8767" "$LOG" || fail "l'URL de la Console est absente du récapitulatif."

assert_active
assert_health
assert_spa
assert_paths
# Sans clé Gemini, seules 8767 (Console) est liée : on vérifie déjà le
# loopback sur ce port.
assert_loopback_port() {
    local addresses
    addresses="$(ss -ltnH | awk '$4 ~ /:8767$/ { print $4 }')"
    [[ -n "$addresses" ]] || fail "le port 8767 n'est pas lié."
    while IFS= read -r address; do
        [[ -n "$address" ]] || continue
        case "$address" in
            127.0.0.1:8767|"[::1]:8767") ;;
            *) fail "le port 8767 est lié hors loopback : $address" ;;
        esac
    done <<<"$addresses"
}
assert_loopback_port

# --- Installation applicative : Compte puis surfaces ouvertes -----------

log "création du Compte via POST /api/setup"
curl -fsS --max-time 10 -X POST \
    -H 'Origin: http://127.0.0.1:8767' \
    -H 'Content-Type: application/json' \
    -d '{"username":"tester","password":"correct-horse-battery"}' \
    "http://127.0.0.1:8767/api/setup" >/dev/null \
    || fail "POST /api/setup a échoué."
assert_setup_required_false

# --- Mode Console guidé (#221) -------------------------------------------

# Complète l'Installation par l'API du harnais : le Compte existe déjà, on
# ajoute une clé Gemini factice par drop-in systemd (le vrai validateur n'est
# pas sollicité sans Session) puis on redémarre. Attend que console.exp ait
# constaté l'attente, pour prouver que la boucle détecte la complétion seule.
complete_installation_in_background() {
    local attempt
    for attempt in $(seq 1 120); do
        [[ -e /tmp/console-waiting ]] && break
        sleep 1
    done
    [[ -e /tmp/console-waiting ]] || {
        printf "ÉCHEC : console.exp n'a pas signalé l'attente.\n" >&2
        return 1
    }

    install -d -m 0755 /etc/systemd/system/athena.service.d
    cat >/etc/systemd/system/athena.service.d/e2e.conf <<'EOF'
[Service]
# Clé factice : elle ouvre le transport et le Webhook sans appel réseau.
# Le validateur réel n'est pas sollicité tant qu'aucune Session ne démarre.
Environment=GEMINI_API_KEY=athena-e2e-not-a-real-key
EOF
    systemctl daemon-reload
    systemctl restart athena
}

log "scénario Console : ouverture immédiate puis complétion par l'API"
: >/tmp/opened-urls
rm -f /tmp/console-waiting /tmp/opened-urls.early "$CONSOLE_LOG"
complete_installation_in_background &
complete_pid=$!

if ! runuser -u tester -- expect -f "$CONSOLE_EXPECT_SCRIPT" "$ARCHIVE" "$CONSOLE_LOG"; then
    kill "$complete_pid" 2>/dev/null || true
    wait "$complete_pid" 2>/dev/null || true
    fail "le scénario Console guidé a échoué."
fi
wait "$complete_pid" || fail "la complétion de l'Installation par l'API a échoué."

[[ -f /tmp/opened-urls.early ]] \
    || fail "la Console n'était pas ouverte avant l'attente de l'Installation."
grep -Eq 'http://(localhost|127\.0\.0\.1):8767/' /tmp/opened-urls.early \
    || fail "la Console n'a pas été ouverte dès que le service a été sain : $(cat /tmp/opened-urls.early)"
grep -q "attente de la fin de l'Installation" "$CONSOLE_LOG" \
    || fail "le mode Console n'a pas attendu la fin de l'Installation."
grep -q "rien à réinstaller" "$CONSOLE_LOG" \
    || fail "le scénario Console devait traverser le no-op serveur (même version)."
grep -q "Installation complète" "$CONSOLE_LOG" \
    || fail "le mode Console n'a pas détecté la fin de l'Installation."
if grep -q "Entrée reçue" "$CONSOLE_LOG"; then
    fail "le scénario Console ne devait pas dépendre d'une Entrée."
fi
grep -Eq 'http://(localhost|127\.0\.0\.1):8768/' /tmp/opened-urls \
    || fail "la page du client n'a pas été ouverte après l'Installation : $(cat /tmp/opened-urls)"
grep -q "Réglages → Jetons d'accès" "$CONSOLE_LOG" \
    || fail "le rappel « Réglages → Jetons d'accès » est absent."
grep -q "collez-le" "$CONSOLE_LOG" \
    || fail "le rappel de collage du Jeton est absent."

assert_active
assert_health
assert_setup_required_false
assert_loopback

# --- Second passage : idempotence sans perte de données -----------------

log "second passage de install.sh (même version, no-op)"
link_before="$(readlink -f /opt/athena/current)"
if ! runuser -u tester -- expect -f "$EXPECT_SCRIPT" "$ARCHIVE" "$LOG.2"; then
    fail "le second passage de install.sh a échoué."
fi
grep -q "rien à réinstaller" "$LOG.2" || fail "le second passage n'a pas annoncé de no-op."

assert_active
assert_health
assert_setup_required_false
[[ "$(readlink -f /opt/athena/current)" == "$link_before" ]] \
    || fail "le second passage a changé la version active."

# --- Client desktop (#220) ------------------------------------------------

run_client_scenarios

# --- Mode --headless (#222) ----------------------------------------------

run_headless_scenarios
run_headless_login_scenario
run_update_scenario

distro_id="inconnue"
if [[ -r /etc/os-release ]]; then
    distro_id="$(. /etc/os-release && printf '%s' "${ID:-inconnue}")"
fi
log "OK : installation ${distro_id}, refus, loopback, Compte, mode Console, idempotence, client, --headless, connexion existante et mise à jour vérifiés (cycle de vie relancé après le boot)"
