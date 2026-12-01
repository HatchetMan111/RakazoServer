#!/usr/bin/env bash
# =============================================================================
#  🤖 Rakazo – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/RakazoServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Rakazo (https://github.com/elie222/rakazo, Apache-2.0): die Open-Source-
#  Self-Hosted-Alternative zu Grok-Bots – persistente KI-Teamkollegen mit
#  Gedächtnis, Routinen und eigenen „Computern" (Sandbox-Desktops), erreichbar
#  über Web & Mobile. Nach dem Vorbild der Proxmox VE Community Scripts.
#
#  Architektur im Container: Docker CE + die offiziellen Rakazo-Images
#  (ghcr.io/elie222/rakazo/app + .../computer + postgres:16) in der offiziellen
#  Compose-Datei (docker-compose.images.yml), die VOM UPSTREAM geladen wird –
#  kein Drift, kein Build im CT. Postgres bleibt komplett im internen Compose-
#  Netz (KEIN 5432-Exposure), nur die Web-UI ist über 0.0.0.0:<PORT> im LAN
#  erreichbar. Die Docker-Sandbox-Computer werden vom In-Stack-Supervisor als
#  Geschwister-Container gespawned (SANDBOX_PROVIDER=docker, kein E2B-Key nötig).
#
#  Wichtig: Rakazo braucht einen Modell-Provider-Key, um zu „denken" (z. B.
#  OpenRouter). Der Stack BOOTET aber garantiert OHNE Keys – die Keys lassen
#  sich jederzeit in /opt/rakazo/.env nachrüsten (+ --update). Details im README
#  und in der Summary am Ende.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/RakazoServer/main/install/rakazo.sh)"
#  (Das --no-cache --no-cookies beugt einem STALE wget-Cache vor. Die
#   INSTALLER_VERSION am Anfang der Ausgabe zeigt den wirklich erwischten Stand.)
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --memory 8192 --port 5173 --openrouter-key sk-or-...
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"   # wird in --status/-Logs ausgegeben – hilft bei Fehlersuche
APP_NAME="rakazo"
UPSTREAM_OWNER="elie222"
UPSTREAM_REPO="rakazo"
# Image-Pin: "latest" folgt jedem stabilen Release; --version pinnt einen Tag
# (z. B. v1.2.3). Der Installer lädt die Compose-Datei passend zum Pin vom
# passenden Ref (siehe run_inner_setup / DOWNLOAD_REF).
RAKAZO_IMAGE_TAG="latest"
DOWNLOAD_REF="main"         # Ref für den Compose/.env-Download (main, oder vX.Y.Z bei Pin)
IMAGE_PREFIX="ghcr.io/elie222/rakazo"   # offizielle Images: app / computer / updater
APP_DIR="/opt/rakazo"       # Projektverzeichnis im Container
CT_ID=""                    # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="rakazo"
CT_STORAGE="local-lvm"
CT_ROOTFS=20                # GB – app+computer+postgres-Images (~6 GB) + Daten/Computer-Volumes
CT_CORES=4                  # Postgres + api + worker + supervisor + gespawnte Computer
CT_MEMORY=8192             # MB – schwerer Stack (Postgres 2g + api 1.5g + worker 2g +
                            # supervisor 0.5g + web 0.5g + Docker-Daemon + Pull-Spitzen)
CT_SWAP=2048               # MB Puffer für Pull/Entpack-Spitzen
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""               # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""              # leer = automatisch generieren
CT_SSHKEY=""                # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""             # aufgelöste Key-Datei für pct create
UI_PORT=5173                # Web-UI-Host-Port (Default der offiziellen Compose)
OPENROUTER_API_KEY=""       # optional per Flag; Nachrüstung jederzeit in .env
FORCE_RECREATE=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/RakazoServer/main/install/rakazo.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    # `exec > >(tee …)` ist ein Prozess-Substitutions-Hintergrundjob: ohne
    # Flush-Chance kann der letzte Puffer (Summary!) beim Verlassen verloren
    # gehen. Ein kurzer Sleep genügt – `wait` würde auf alle Kindprozesse
    # warten und das Scriptende blockieren.
    sleep 0.3 2>/dev/null || true
}
trap cleanup EXIT

# Gibt bei Fehlern die KOMPLETTE Fehlerkette aus: Zeile, Befehl, Exit-Code,
# letzte Logzeilen sowie Container-Logs (Setup + Docker-Compose), falls schon
# ein Container existiert.
on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/rakazo-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            docker compose -f /opt/rakazo/docker-compose.images.yml ps -a 2>/dev/null || true
            echo "--- docker compose logs (letzte 30 Zeilen) ---"
            docker compose -f /opt/rakazo/docker-compose.images.yml logs --tail 30 2>/dev/null || true
            echo "--- journalctl -u rakazo -u docker ---"
            journalctl -u rakazo --no-pager 2>/dev/null | tail -n 10 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# (Vor parse_args, damit --debug selbst noch mitgetraced wird.)
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_exists() {
    # if statt [[ ]] && … – Rückgabewert sauber halten.
    # Name ist in `pct list` IMMER die letzte Spalte (Lock kann leer sein).
    if pct list 2>/dev/null | awk '{print $NF}' | grep -qx "${1:-}"; then
        return 0
    fi
    return 1
}

find_free_id() {
    local id="$ID_SCAN_START"
    while pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; do
        id=$((id + 1))
    done
    echo "$id"
}

find_ct_id_by_hostname() {
    # Name ist IMMER die letzte Spalte von `pct list` (Lock-Spalte meist leer).
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}'
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $(). Bei statischer IP direkt nutzen.
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    # Nach pct create --start nicht blind sleep 3 (DHCP/DNS-Race) – aktiv pollen.
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – Docker-Images + get.docker.com brauchen Namensauflösung.
    # 3 Erfolge in Folge verlangen (ein einzelner getent-Erfolg winkt flaky DNS durch).
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    # Fallback: DNS des Hosts (falls nicht loopback) + öffentliche Resolver eintragen
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # Update-/Verwaltungs-Pfade müssen einen GESTOPPTEN CT selbst starten –
    # pct exec auf gestopptem CT scheitert kryptisch (Exit 255).
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

host_arch() {
    # Host-Architektur auf die Template-Suffixe mappen (auf einem x86-Host darf
    # NIE ein arm64-Template gewählt werden, auch wenn es die neuere Version trägt).
    case "$(uname -m 2>/dev/null || echo "unbekannt")" in
        x86_64)         echo "amd64" ;;
        aarch64|arm64)  echo "arm64" ;;
        *)              echo "" ;;
    esac
}

verify_ct_started() {
    # Exit-0-Täuschung: `pct create --start 1` kann Exit 0 liefern, obwohl der
    # Start intern scheitert (Architektur-Mismatch). Deshalb Status-Check.
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    info "Start-Versuch mit vollständiger Fehlerausgabe:"
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do
        echo "    $line"
    done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht.\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur ≠ Host-Architektur ($(uname -m) → $(host_arch || echo unbekannt)) – dies ist ein Installer-Bug, bitte melden.\n  Manuell prüfen: pct start $id && pct status $id && journalctl -u pveproxy -n 50"
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde still
    # geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    # Grube (--): `... " -- --update` belegt $0 mit "--" → extra case.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --id)              CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)        CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)         CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)          CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)           CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)          CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)            CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)          CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)              CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)         CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)        CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)          CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)            UI_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)         RAKAZO_IMAGE_TAG="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --openrouter-key)  OPENROUTER_API_KEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)           FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)          ASSUME_YES=true; i=$((i+1)) ;;
            --update)          UPDATE=true; i=$((i+1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i+1)) ;;
            --status)          STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)           set -x; i=$((i+1)) ;;
            # Nackter `--`-Trenner (`... " -- --update`). WICHTIG: hier das
            # ARRAY hochzählen, NICHT `shift` – `shift` verschiebt die
            # Funktionsparameter und lässt `i` unverändert, wodurch args[0]
            # ewig `--` bleibt und `shift` irgendwann mit Exit 1 abbricht.
            --)                i=$((i+1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    # Port hart validieren – er landet direkt in der Compose-Config im Container.
    if ! [[ "$UI_PORT" =~ ^[0-9]+$ ]] || [[ "$UI_PORT" -lt 1 || "$UI_PORT" -gt 65535 ]]; then
        die "Ungültiger Port: '$UI_PORT' (1–65535 erwartet, z. B. --port 5173)"
    fi
    if ! [[ "$RAKAZO_IMAGE_TAG" =~ ^[0-9A-Za-z._-]+$ ]]; then
        die "Ungültige Versions-Pin-Angabe: '$RAKAZO_IMAGE_TAG' (erwartet z. B. latest oder v1.2.3)"
    fi
    # Platzhalter-Plage: README/Help zeigen absichtlich `sk-or-v1-...`. Wer das
    # 1:1 eintippt, bekommt sonst einen unbrauchbaren Key in der .env – hier
    # lieber sofort und verständlich abbrechen.
    if [[ -n "$OPENROUTER_API_KEY" ]]; then
        case "$OPENROUTER_API_KEY" in
            *'...'*|*'…'*|'sk-or-v1-')
                die "OPENROUTER_API_KEY ist noch ein Platzhalter: '$OPENROUTER_API_KEY'\n  Bitte einen ECHTEN Key einsetzen – oder --openrouter-key weglassen und den Key später in ${APP_DIR}/.env nachtragen (+ --update)." ;;
        esac
        # Echte OpenRouter-Keys sind `sk-or-v1-` + 48 Zeichen. 16 ist eine
        # konservative Untergrenze, die Platzhalter/Cut-Paste-Fragmente fängt.
        if [[ ${#OPENROUTER_API_KEY} -lt 16 ]]; then
            die "OPENROUTER_API_KEY ist zu kurz (${#OPENROUTER_API_KEY} Zeichen) – das ist kein vollständiger Key."
        fi
    fi
    # Passenden Download-Ref für den Pin bestimmen (wie die offizielle
    # install-images.sh): nur ein sauberer vX.Y.Z-Tag wird zum Download-Ref,
    # sonst main (latest / beliebige Tags = main).
    if [[ "$RAKAZO_IMAGE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        DOWNLOAD_REF="$RAKAZO_IMAGE_TAG"
    else
        DOWNLOAD_REF="main"
    fi
}

print_help() {
    cat <<'EOF'
🤖 Rakazo – Proxmox-Installer (Self-Hosted KI-Teamkollegen, elie222/rakazo)

Installation:   bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/RakazoServer/main/install/rakazo.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID            Container-ID (Default: nächste freie ab 200)
  --hostname NAME    Container-Hostname (Default: rakazo)
  --storage NAME     Storage für rootfs (Default: local-lvm)
  --rootfs GB        Disk-Größe (Default: 20 – Images + Computer-/Daten-Volumes)
  --cores N          vCPUs (Default: 4 – Postgres+api+worker+supervisor+Computer)
  --memory MB        RAM (Default: 8192 – schwerer Stack + Pull-Spitzen)
  --swap MB          Swap (Default: 2048)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
                     Empfohlen (oder DHCP-Reservierung), damit die Origin dauerhaft stimmt.
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD      Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --port PORT        Web-UI-Port (Default: 5173 – der Default der offiziellen Compose)
  --version V        Image-Pin (Default: latest; z. B. v1.2.3 für einen festen Stand)
  --openrouter-key K OpenRouter-API-Key direkt in die .env schreiben (optional,
                     damit die Bots „denken" können; Boot geht auch ohne)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen
  --update           Rakazo im bestehenden Container aktualisieren (.env bleibt erhalten)
  --uninstall        Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte (Ports, Version, Ref, Keys) kommen als Umgebungsvariablen via
# `pct exec -- env …` in den Container. Das vermeidet Escaping-Gruben komplett.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Rakazo In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, RAKAZO_IMAGE_TAG, IMAGE_PREFIX, DOWNLOAD_REF,
#                    UI_PORT, HOST_DNS, OPENROUTER_KEY_IN, APPLY_OPENROUTER
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${RAKAZO_IMAGE_TAG:?RAKAZO_IMAGE_TAG fehlt (env)}"
: "${IMAGE_PREFIX:?IMAGE_PREFIX fehlt (env)}"
: "${DOWNLOAD_REF:?DOWNLOAD_REF fehlt (env)}"
: "${UI_PORT:?UI_PORT fehlt (env)}"

echo ">>> curl sicherstellen (nacktes Debian-Template hat KEIN curl) ..."
if ! command -v curl >/dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates >/dev/null
fi

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# Rakazo: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'domain home.arpa\nsearch home.arpa\nnameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' "${HOST_DNS}" > /etc/resolv.conf

echo ">>> Docker installieren / prüfen ..."
if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL --retry 3 "https://get.docker.com" -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh >/dev/null 2>&1 || sh /tmp/get-docker.sh
else
    echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo 'unbekannt')"
fi
if ! docker compose version >/dev/null 2>&1; then
    die "docker compose (v2-Plugin) fehlt – get.docker.com hätte es installieren müssen.\n  Debug: docker --version; ls /usr/libexec/docker/cli-plugins/"
fi
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker
    for _ in $(seq 1 30); do
        if docker info >/dev/null 2>&1; then break; fi
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht.\n  Debug: journalctl -u docker -e"
fi

echo ">>> Offizielle Compose-Datei + .env-Beispiel vom Upstream laden (${DOWNLOAD_REF}) ..."
# GitHub-first: die Compose-Datei wird VERBATIM vom Upstream geladen (kein Drift).
# DOWNLOAD_BASE ist der rohe GitHub-Pfad passend zum gewählten Ref (main / vX.Y.Z).
mkdir -p "$APP_DIR"
cd "$APP_DIR"
DOWNLOAD_BASE="https://raw.githubusercontent.com/elie222/rakazo/${DOWNLOAD_REF}/infra/compose"
fetch() { # URL OUTFILE – mit Retry (curl --retry-all-errors, Fallback manuelle Schleife)
    local url="$1" out="$2"
    if curl --help all 2>/dev/null | grep -q -- '--retry-all-errors'; then
        curl -fsSL --proto-redir =https --retry 3 --retry-delay 2 --retry-all-errors "$url" -o "$out"
        return $?
    fi
    local attempt=1
    while [[ $attempt -le 3 ]]; do
        if curl -fsSL --proto-redir =https "$url" -o "$out"; then return 0; fi
        sleep 2; attempt=$((attempt + 1))
    done
    return 1
}
fetch "${DOWNLOAD_BASE}/docker-compose.images.yml" "$APP_DIR/docker-compose.images.yml" \
    || die "docker-compose.images.yml konnte nicht geladen werden (${DOWNLOAD_BASE}).\n  Debug: curl -fsSL ${DOWNLOAD_BASE}/docker-compose.images.yml"
fetch "${DOWNLOAD_BASE}/.env.images.example" "$APP_DIR/.env.images.example" \
    || die ".env.images.example konnte nicht geladen werden (${DOWNLOAD_BASE}).\n  Debug: curl -fsSL ${DOWNLOAD_BASE}/.env.images.example"
ok "Compose-Datei + .env-Beispiel geladen"

# ── .env erzeugen (idempotent – bestehende Secrets bleiben erhalten) ───────
# Exakt nach dem Schema der offiziellen install-images.sh: die 6 Pflicht-Secrets
# werden mit openssl rand befüllt; bestehende .env wird NIE überschrieben.
generate_secret16() { openssl rand -hex 16; }
generate_secret32() { openssl rand -hex 32; }
command -v openssl >/dev/null 2>&1 || { apt-get install -y -qq openssl >/dev/null 2>&1 || true; }

create_env() {
    local tmp=".env.tmp.$$"
    umask 077
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "POSTGRES_PASSWORD=")        printf 'POSTGRES_PASSWORD=%s\n' "$(generate_secret16)" ;;
            "POSTGRES_APP_PASSWORD=")    printf 'POSTGRES_APP_PASSWORD=%s\n' "$(generate_secret16)" ;;
            "BETTER_AUTH_SECRET=")       printf 'BETTER_AUTH_SECRET=%s\n' "$(generate_secret32)" ;;
            "ENCRYPTION_KEY=")           printf 'ENCRYPTION_KEY=%s\n' "$(generate_secret32)" ;;
            "SCREEN_PROXY_SECRET=")      printf 'SCREEN_PROXY_SECRET=%s\n' "$(generate_secret32)" ;;
            "SANDBOX_SUPERVISOR_TOKEN="|"RAKAZO_UPDATER_TOKEN=")
                                           printf '%s=%s\n' "${line%%=*}" "$(generate_secret32)" ;;
            *)                           printf '%s\n' "$line" ;;
        esac
    done < "$APP_DIR/.env.images.example" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$APP_DIR/.env"
    echo "    .env mit zufälligen Secrets erzeugt"
}
add_missing_secrets() {
    # Nachträglich ergänzte Pflicht-Secrets anhängen (Upgrade auf neue Versionen).
    if ! grep -Eq '^POSTGRES_APP_PASSWORD=[^[:space:]]' "$APP_DIR/.env"; then
        [[ ! -s "$APP_DIR/.env" || -z "$(tail -c 1 "$APP_DIR/.env")" ]] || printf '\n' >> "$APP_DIR/.env"
        printf 'POSTGRES_APP_PASSWORD=%s\n' "$(generate_secret16)" >> "$APP_DIR/.env"
        echo "    POSTGRES_APP_PASSWORD ergänzt"
    fi
}
if [[ -e "$APP_DIR/.env" ]]; then
    echo "    Bestehende .env bleibt erhalten"
    add_missing_secrets
else
    create_env
fi

# ── .env: Rakazo-spezifische Werte idempotent setzen ──────────────────────
# dotenv_set: KEY VALUE – ersetzt vorhandene Zeile oder hängt an (idempotent).
dotenv_set() {
    local key="$1" value="$2" tmp=".env.tmp.$$" found=0 line
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key"=*) printf '%s=%s\n' "$key" "$value"; found=1 ;;
            *) printf '%s\n' "$line" ;;
        esac
    done < "$APP_DIR/.env" > "$tmp"
    if [[ "$found" -eq 0 ]]; then
        [[ -s "$tmp" && -n "$(tail -c 1 "$tmp")" ]] && printf '\n' >> "$tmp"
        printf '%s=%s\n' "$key" "$value" >> "$tmp"
    fi
    mv -f "$tmp" "$APP_DIR/.env"
}

echo ">>> .env: Web-Bind + Egress + Modell-Key setzen ..."
# Image-Pin PERSISTIEREN. Verifiziert (Compose v5, echtes `config`): Compose
# interpoliert ${RAKAZO_IMAGE_TAG} aus der .env – der Pin in .env genügt also.
# /etc/rakazo.env hält ihn EINZIG als EnvironmentFile für die Unit bereit, damit
# `docker compose` auch außerhalb der .env (z. B. systemdExecStart) denselben
# Stand sieht. Idempotent, wird bei jedem --version/--update neu geschrieben.
dotenv_set RAKAZO_IMAGE_TAG "${RAKAZO_IMAGE_TAG}"
# Web-UI auf 0.0.0.0 (LAN) statt 127.0.0.1 (Compose-Default) – Pflicht für den
# LXC-Betrieb. api bleibt auf 127.0.0.1 (web proxied intern dorthin).
dotenv_set RAKAZO_WEB_BIND "0.0.0.0"
dotenv_set RAKAZO_WEB_PORT "${UI_PORT}"
# Egress der Sandbox-Computer: im unprivilegierten LXC können keine Host-
# iptables-Regeln installiert werden → "open" (die offizielle CLI fällt sonst
# mit Warnung selbst darauf zurück). Computer erreichen dann Host/LAN/Metadata.
dotenv_set SANDBOX_COMPUTER_EGRESS "open"
# Modell-Key nur per Flag setzen (Nachrüstung in .env bleibt unangetastet).
if [[ "${APPLY_OPENROUTER:-0}" == "1" ]]; then
    dotenv_set OPENROUTER_API_KEY "${OPENROUTER_KEY_IN}"
    echo "    OPENROUTER_API_KEY gesetzt (per --openrouter-key)"
fi
chmod 600 "$APP_DIR/.env"

# ── /etc/rakazo.env: Interpolation-Env für die systemd-Unit ───────────────
# Die Unit lädt den Pin per EnvironmentFile, damit `docker compose` ihn auch
# dann sieht, wenn die Unit ohne --env-file läuft (und nicht aus der .env
# abhängt). Die .env bleibt die Quelle der Wahrheit für den Stack selbst.
cat > /etc/rakazo.env <<PINENV
RAKAZO_IMAGE_TAG=${RAKAZO_IMAGE_TAG}
PINENV
chmod 600 /etc/rakazo.env
echo "    /etc/rakazo.env geschrieben (Image-Pin: ${RAKAZO_IMAGE_TAG})"

# ── IP-Sync-Script (Origin = echte CT-IP, für LAN-Login) ──────────────────
# Live-Grube (Elmo "Invalid origin"): Better Auth prüft beim Login die Browser-
# Origin gegen BETTER_AUTH_URL/WEB_ORIGIN. Steht dort 127.0.0.1 (Compose-Default),
# scheitert JEDER Login vom LAN. Deshalb: diese Origin-Variablen bei jedem Boot
# auf die echte eth0-IP setzen (API_URL bleibt die öffentliche Web-Origin; die
# web/api bedienen /api intern). Bei DHCP-IP-Wechsel greift der Sync beim Boot.
cat > "${APP_DIR}/sync-origin.sh" <<SYNCEOF
#!/usr/bin/env bash
# Hält die Origin-Variablen synchron mit der echten eth0-IPv4 (LAN-Login).
set -euo pipefail
SELF_DIR=\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)
cd "\$SELF_DIR"
set_key() { # KEY VALUE – ersetzen oder anhängen (idempotent)
    if /bin/grep -q "^\$1=" .env; then
        /bin/sed -i "s|^\$1=.*|\$1=\$2|" .env
    else
        printf '%s=%s\n' "\$1" "\$2" >> .env
    fi
}
IP=\$(ip -4 addr show eth0 scope global 2>/dev/null | awk '/inet /{print \$2; exit}' | cut -d/ -f1 || true)
if [[ -z "\$IP" ]]; then
    echo "rakazo-sync: keine globale IPv4 an eth0 – .env bleibt unverändert"
    exit 0
fi
ORIGIN="http://\${IP}:${UI_PORT}"
# Alte Origin (bei DHCP-IP-Wechsel) merken, damit sie als Extra-Origin erhalten
# bleibt: sonst bekommt JEDE weitere Adresse (alter DNS-Name, zweites Interface)
# ein 403 INVALID_ORIGIN, sobald die IP wechselt.
OLD_ORIGIN=\$(/bin/grep -m1 '^WEB_ORIGIN=' .env 2>/dev/null | /bin/cut -d= -f2- || true)
set_key BETTER_AUTH_URL "\$ORIGIN"
set_key WEB_ORIGIN "\$ORIGIN"
# API_URL = GLEICHE öffentliche Origin wie WEB_ORIGIN (upstream so dokumentiert:
# BETTER_AUTH_URL/WEB_ORIGIN/API_URL zeigen auf dieselbe Origin).
set_key API_URL "\$ORIGIN"
set_key RAKAZO_HOST "\$IP"
# vite preview erlaubt nur gelistete Hosts → IP + Loopback erlauben.
set_key RAKAZO_ALLOWED_HOSTS "\${IP},localhost,127.0.0.1"
# Extra-Origins: alte Origin behalten (DHCP-Wechsel) + Tailscale-Name, falls gesetzt.
EXTRA=""
if [[ -n "\$OLD_ORIGIN" && "\$OLD_ORIGIN" != "\$ORIGIN" ]]; then
    EXTRA="\$OLD_ORIGIN"
fi
if [[ -n "\${TAILSCALE_INGRESS_HOSTNAME:-}" ]]; then
    EXTRA="\${EXTRA:+\$EXTRA,}https://\${TAILSCALE_INGRESS_HOSTNAME}.\${TAILSCALE_INGRESS_TAILNET:-ts.net}"
fi
set_key RAKAZO_EXTRA_AUTH_ORIGINS "\$EXTRA"
echo "rakazo-sync: Origin auf \$ORIGIN gesetzt"
SYNCEOF
chmod +x "${APP_DIR}/sync-origin.sh"

echo ">>> systemd-Unit 'rakazo' schreiben (Restart=on-failure) ..."
cat > /etc/systemd/system/rakazo.service <<'UNITEOF'
[Unit]
Description=Rakazo (self-hosted AI teammates, docker compose)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
# Detached compose up (kein Attached-Prozess-Lock – Grube Dograh 23): die
# Container tragen restart: unless-stopped, systemd überwacht zusätzlich den
# ganzen Stack über den Compose-Prozess (Type=oneshot + RemainAfterExit).
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/rakazo
# Interpolation-Env für `docker compose` (RAKAZO_IMAGE_TAG & Co.), damit die
# Unit denselben Pin sieht wie der Installer – unabhängig von der .env.
EnvironmentFile=/etc/rakazo.env
ExecStartPre=/opt/rakazo/sync-origin.sh
ExecStart=/usr/bin/docker compose -f /opt/rakazo/docker-compose.images.yml up -d --pull=missing --wait --wait-timeout 360
ExecStop=/usr/bin/docker compose -f /opt/rakazo/docker-compose.images.yml stop
# on-failure statt always: bei Type=oneshot feuert ein Always-Restart auch nach
# EINEM sauberen Durchlauf (Endlosschleife alle 15 s). on-failure startet nur
# nach echtem Fehler neu – genau das gewünschte Verhalten.
Restart=on-failure
RestartSec=15
TimeoutStartSec=600
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable rakazo >/dev/null 2>&1 || true

echo ">>> Origin-Variablen einmalig synchronisieren ..."
"${APP_DIR}/sync-origin.sh"

echo ">>> Compose-Konfiguration validieren ..."
# /etc/rakazo.env enthält NUR RAKAZO_IMAGE_TAG (Interpolation-Env der Unit) –
# laden, damit `config`/`pull`/`up` exakt denselben Pin sehen wie die Unit.
set -a; . /etc/rakazo.env; set +a
docker compose -f "$APP_DIR/docker-compose.images.yml" config -q \
    || die "docker compose config meldet Fehler (Compose-Datei/.env prüfen).\n  Debug: cd $APP_DIR && docker compose config"

echo ">>> Docker-Images ziehen (app, computer, postgres; Pin ${RAKAZO_IMAGE_TAG}) ..."
systemctl stop rakazo >/dev/null 2>&1 || true
pull_ok=0
for attempt in 1 2 3; do
    if docker compose -f "$APP_DIR/docker-compose.images.yml" pull; then
        pull_ok=1
        break
    fi
    echo "    Pull-Versuch ${attempt}/3 fehlgeschlagen – warte 10 s und retry ..."
    sleep 10
done
if [[ "$pull_ok" -ne 1 ]]; then
    die "docker compose pull nach 3 Versuchen fehlgeschlagen.\n  Debug: cd $APP_DIR && docker compose pull\n  (Exit 137 = OOM/externer Kill: CT-RAM erhöhen, z. B. --memory 12288)"
fi
ok "Images gepullt"

echo ">>> Rakazo-Stack starten (docker compose up -d --wait) ..."
docker compose -f "$APP_DIR/docker-compose.images.yml" up -d --wait --wait-timeout 360

echo ">>> systemd-Service starten (übernimmt den laufenden Stack) ..."
systemctl start rakazo

echo ">>> Warte auf Web-UI (http://127.0.0.1:${UI_PORT}/) ..."
WEB_OK=""
code="000"
for _ in $(seq 1 72); do
    code=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
           "http://127.0.0.1:${UI_PORT}/" || true)
    # 2xx/3xx: die Landingpage darf auf Login/Onboarding umleiten
    if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
        WEB_OK=1
        break
    fi
    sleep 5
done
if [[ -z "$WEB_OK" ]]; then
    die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-keiner}).\n  Debug: cd $APP_DIR && docker compose ps -a && docker compose logs --tail 50 web\n  (api muss healthy sein, bevor 'web' startet – siehe depends_on)"
fi
ok "Web-UI antwortet (HTTP ${code})"

echo ">>> Prüfe Kern-Services ..."
ps_out=$(docker compose -f "$APP_DIR/docker-compose.images.yml" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
missing=""
for svc in postgres supervisor api worker web; do
    if ! /bin/grep -q "^${svc} running$" <<<"$ps_out" 2>/dev/null; then
        missing+="${svc} "
    fi
done
if [[ -n "$missing" ]]; then
    warn "Diese Services sind (noch) nicht oben: ${missing}"
    warn "Logs: docker compose -f $APP_DIR/docker-compose.images.yml logs --tail 50"
else
    ok "Kern-Services laufen (postgres, supervisor, api, worker, web)"
fi

echo ">>> Aufräumen ..."
rm -f /tmp/get-docker.sh

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere Rakazo im Container $ct_id"
    # DNS des Hosts in den Container bringen (dort resolvert das Setup garantiert).
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    # Variablen via env in den Container (kein Expansion-Heredoc → keine Escaping-
    # Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht durch `tee`
    # maskiert werden (Grube 14).
    # APPLY_OPENROUTER: bei Installation immer anwenden (Flag); bei Update nur,
    # wenn ein Key explizit kam (Nutzer-.env bleibt sonst unangetastet).
    local apply_openrouter=0
    if [[ -n "$OPENROUTER_API_KEY" ]]; then
        apply_openrouter=1
    fi
    pct exec "$ct_id" -- env APP_DIR="$APP_DIR" RAKAZO_IMAGE_TAG="$RAKAZO_IMAGE_TAG" \
        IMAGE_PREFIX="$IMAGE_PREFIX" DOWNLOAD_REF="$DOWNLOAD_REF" \
        UI_PORT="$UI_PORT" HOST_DNS="${HOST_DNS:-1.1.1.1}" \
        OPENROUTER_KEY_IN="$OPENROUTER_API_KEY" APPLY_OPENROUTER="$apply_openrouter" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/rakazo-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code=""

    header "✅ Verifikation"

    # systemd-Service aktiv?
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet rakazo 2>/dev/null; then
            ok "Service rakazo läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service rakazo läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u rakazo -e && pct exec $ct_id -- systemctl status rakazo"
        fi
        sleep 1
    done

    # Compose-Kern-Services oben?
    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose -f "$APP_DIR/docker-compose.images.yml" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    local missing=""
    for svc in postgres api web; do
        if ! grep -q "^${svc} " <<<"$ps_out"; then
            missing+="${svc} "
        fi
    done
    if [[ -n "$missing" ]]; then
        die "Compose-Kern-Services fehlen oder sind nicht hochgekommen: ${missing}\n  Debug: pct exec $ct_id -- docker compose -f $APP_DIR/docker-compose.images.yml ps -a\n  Logs:  pct exec $ct_id -- docker compose -f $APP_DIR/docker-compose.images.yml logs --tail 50"
    fi
    ok "Compose-Kern-Services laufen (postgres, api, web)"

    # Web-UI antwortet? (Grube: curl -w gibt bei Verbindungsfehler bereits
    # 000 aus – NIE zusätzlich || echo 000 anhängen, sonst falsch-positiv.)
    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
               "http://127.0.0.1:${UI_PORT}/" || true)
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Web-UI antwortet (HTTP ${code} auf Port ${UI_PORT})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- docker compose -f $APP_DIR/docker-compose.images.yml logs --tail 50 web"
        fi
        sleep 2
    done

    # Erreichbarkeit vom PROXMOX-HOST aus (die Nutzer-URL läuft über die CT-IP;
    # im CT-Loopback kann alles OK sein, während eine Firewall draußen blockt).
    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                    "http://${ct_ip}:${UI_PORT}/" || true)
        if [[ "$host_code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${UI_PORT} (HTTP ${host_code})"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${UI_PORT})."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🤖  Rakazo ist bereit!"

    local ct_ip=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:    http://${ct_ip}:${UI_PORT}${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:  pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:   ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer: v${INSTALLER_VERSION} (upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}  📦 Image-Pin: ${RAKAZO_IMAGE_TAG}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. http://${ct_ip}:${UI_PORT} öffnen und ein Konto anlegen (Signups sind an)"
    echo "  2. Ersten KI-Teamkollegen (Bot) erstellen"
    echo ""
    echo -e "  ${CYAN}Modell-Key nachrüsten (damit die Bots „denken“ können):${NC}"
    echo "     ${ONE_LINER} --update --openrouter-key sk-or-v1-..."
    echo "     (Ohne Key bootet die UI, aber ein Bot kann nicht antworten. Andere"
    echo "      Provider-Keys, z. B. ANTHROPIC_API_KEY/OPENAI_API_KEY, gehen genauso"
    echo "      in ${APP_DIR}/.env + ${ONE_LINER} --update.)"
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:     ${ONE_LINER} --status"
    echo "  Update:     ${ONE_LINER} --update"
    echo "  Deinstall:  ${ONE_LINER} --uninstall"
    echo "  Stack-Logs: pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/docker-compose.images.yml logs -f"
    echo ""
    warn "Daten (Postgres, Computer-Homes) liegen in Docker-Volumes im CT – ein"
    warn "--update erhält sie, pct destroy löscht sie. Für Backups: pct backup / vzdump."
    warn "WICHTIG: ENCRYPTION_KEY in ${APP_DIR}/.env sichern – verschlüsselte Inhalte"
    warn "sind ohne ihn nicht wiederherstellbar."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – die Origin wird beim Boot auf die aktuelle IP gesetzt;"
        warn "empfohlen: DHCP-Reservierung im Router (oder --ip), damit die URL stabil bleibt."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🤖 Installiere Rakazo (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    # Bereits vorhanden?
    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing ($CT_HOSTNAME) existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    # Debian-Template sicherstellen (13 bevorzugt; Arch-Filter gegen Fremd-Arch!).
    header "🧱 Container-Template"
    local arch template="" t_arch
    arch=$(host_arch)
    if [[ -z "$arch" ]]; then
        die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
    fi
    info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"

    template=$(pveam list local 2>/dev/null | awk '{print $1}' \
        | grep -o "debian-1[23]-standard[^ ]*_${arch}\\.tar[^ ]*" | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein passendes Debian-12/13-Template (${arch}) vorhanden – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null \
            | grep -o "debian-1[23]-standard[^ ]*_${arch}\\.tar[^ ]*" | sort -rV | head -1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard-Template für ${arch} gefunden (pveam available leer?)."
        fi
        pveam download local "$template"
    fi
    ok "Template: $template"

    # Gegenprobe: geladenes Template muss zur Host-Architektur passen.
    t_arch="${template%.tar*}"      # debian-13-standard_13.6-1_amd64
    t_arch="${t_arch##*_}"          # amd64
    if [[ "$t_arch" != "$arch" ]]; then
        die "Template '${template}' passt nicht zur Host-Architektur ($(uname -m) → ${arch}).\n  Bitte ein ${arch}-Template bereitstellen: pveam available --section system | grep ${arch}"
    fi

    # ID & Passwort
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="rakazo-$(date +%s)"
        fi
    fi

    # Container anlegen
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            # curl ODER wget: auf einem minimalen Host ist nicht garantiert, dass
            # wget existiert (der Einzeiler oben braucht es, --sshkey allein nicht).
            if command -v curl >/dev/null 2>&1; then
                curl -fsSL --retry 3 -o "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" \
                    || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
            elif command -v wget >/dev/null 2>&1; then
                wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" \
                    || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
            else
                die "Weder curl noch wget vorhanden – SSH-Key-URL nicht ladbar.\n  curl/wget installieren oder --sshkey mit einer lokalen Datei nutzen."
            fi
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    pct create "$CT_ID" "local:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"
    verify_ct_started "$CT_ID"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Rakazo (Images ${RAKAZO_IMAGE_TAG} ziehen, .env bleibt erhalten)"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Daten (Docker-Volumes) blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Rakazo"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: Konten, Bots, Verläufe, Computer (Postgres-Volume)."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Rakazo"
    info "Installer-Version: v${INSTALLER_VERSION} | Image-Pin: ${RAKAZO_IMAGE_TAG}"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Stack/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet rakazo 2>/dev/null; then
        ok "Service:   rakazo läuft (systemctl is-active)"
    else
        err "Service:   rakazo läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u rakazo -e"
    fi

    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose -f "$APP_DIR/docker-compose.images.yml" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:     $(echo "$ps_out" | tr '\n' ' ' | sed 's/ $//')"
        # "restarting" ist KEIN gesunder Zustand – separat melden, nicht als ok.
        if grep -q 'restarting' <<<"$ps_out"; then
            warn "           Achtung: 'restarting' im Stack – Container hängt in einer"
            warn "           Startschleife. Logs: pct exec $ct_id -- docker compose -f $APP_DIR/docker-compose.images.yml logs --tail 50"
        fi
    else
        warn "Stack:     docker compose ps lieferte nichts (Stack noch nie gestartet?)"
    fi

    # Konfiguration (ohne Secrets – nur KEY-Status, nie Werte)
    local origin model_val
    origin=$(pct exec "$ct_id" -- sed -n 's/^WEB_ORIGIN=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    if [[ -n "$origin" ]]; then
        info "WEB_ORIGIN: $origin"
    fi
    # Modell-Key-Status (OpenRouter | Anthropic | OpenAI). Werte werden NIE ausgegeben.
    local -a model_arr=()
    for k in OPENROUTER_API_KEY ANTHROPIC_API_KEY OPENAI_API_KEY; do
        model_val=$(pct exec "$ct_id" -- sed -n "s/^${k}=//p" "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
        [[ -n "$model_val" ]] && model_arr+=("$k")
    done
    if [[ ${#model_arr[@]} -gt 0 ]]; then
        ok "Modell-Key: gesetzt (${model_arr[*]}) – Bots können antworten"
    else
        warn "Modell-Key: NICHT gesetzt – die UI läuft, aber ein Bot kann nicht"
        warn "           antworten. Einen Key nachrüsten:"
        warn "             ${ONE_LINER} --update --openrouter-key sk-or-v1-..."
    fi

    local ip code=""
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${UI_PORT}/" || true)
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Web-UI:    http://${ip}:${UI_PORT}  (HTTP ${code})"
        else
            warn "Web-UI:    HTTP-Code ${code:-unbekannt} von http://${ip}:${UI_PORT}"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi