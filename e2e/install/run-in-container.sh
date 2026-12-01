#!/usr/bin/env bash
#
# Scénarios exécutés DANS le conteneur systemd Debian (#219).
#
# `run.py` copie l'archive réelle et ce script dans /work, puis lance :
#   * refus root, port occupé, distribution inconnue (avant toute écriture) ;
#   * installation réelle via `expect` en tant que `tester` ;
#   * assertions service/santé/SPA/loopback/propriétaires/modes ;
#   * création du Compte, drop-in GEMINI_API_KEY factice pour ouvrir 8765/8766,
#     second passage idempotent sans perte de données.
#
# Le redémarrage du conteneur (boot) est piloté par run.py.

set -Eeuo pipefail

readonly ARCHIVE="/work/archive.tar.gz"
readonly INSTALL="/work/install.sh"
readonly EXPECT_SCRIPT="/work/expect/server-ok.exp"
readonly LOG="/tmp/install.log"

fail() {
    printf 'ECHEC : %s\n' "$*" >&2
    if [[ -f "$LOG" ]]; then
        printf '\n--- sortie de l installateur ---\n' >&2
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
    local dir owner link_target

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

# --- Préparation ----------------------------------------------------------

[[ -f "$ARCHIVE" ]] || fail "archive absente : $ARCHIVE (lancez run.py --archive …)."
[[ -f "$EXPECT_SCRIPT" ]] || fail "script expect absent : $EXPECT_SCRIPT."

log "préparation de /work"
mkdir -p /work
chmod 0644 "$ARCHIVE"
tar -xzf "$ARCHIVE" -C /work athena/install.sh
install -m 0755 /work/athena/install.sh "$INSTALL"
rm -rf /work/athena

# Faux navigateur : trace les URL ouvertes (utile à partir de #221).
cat >/usr/local/bin/xdg-open <<'EOF'
#!/bin/sh
printf '%s\n' "$1" >>/tmp/opened-urls
EOF
chmod 0755 /usr/local/bin/xdg-open
: >/tmp/opened-urls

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

log "ouverture des surfaces avec une clé Gemini factice (drop-in systemd)"
install -d -m 0755 /etc/systemd/system/athena.service.d
cat >/etc/systemd/system/athena.service.d/e2e.conf <<'EOF'
[Service]
# Clé factice : elle ouvre le transport et le Webhook sans appel réseau.
# Le validateur réel n'est pas sollicité tant qu'aucune Session ne démarre.
Environment=GEMINI_API_KEY=athena-e2e-not-a-real-key
EOF
systemctl daemon-reload
systemctl restart athena
assert_health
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

log "OK : installation Debian, refus, loopback, Compte et idempotence vérifiés"
