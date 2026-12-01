#!/usr/bin/env bash
# =============================================================================
#  🧪 Rakazo-Proxmox – Mock-Harness
#  Testet install/rakazo.sh End-to-End gegen gemockte Proxmox-/Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/curl/apt/docker/systemctl/ip/hostname/getent als Mocks (Fakebin)
#   - Inner-Script läuft ECHT (nur Pfade auf Mock-Root umgeschrieben, Docker &
#     systemctl gemockt) – inkl. Bootstrap-Reihenfolge (nacktes Debian: kein
#     curl, kein docker → apt "installiert" curl, get.docker.com docker) und
#     dem GitHub-first-Download der Compose-Datei + .env-Beispiel vom Upstream.
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="/home/phil/Proxmox-Scripts/Rakazo-Proxmox/install/rakazo.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/rakazo-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"                       # Mock-Status (ct_list, Calls, Hebel)
HOSTBIN="$MK/bin-host"               # Mocks für das HOST-Script
INNERBIN="$MK/bin-inner"             # Mocks für pct-exec (im CT)
CASES="$MK/cases"; mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" \
    "$MK/etc" "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
CT_IP="10.120.5.42"

echo "$CT_IP" > "$HS/ct_ip"
: > "$HS/ct_list"                    # Zeilen: "VMID Status Lock-Name(=Name letztes Feld)"
echo "getent_mode=ok" > "$HS/getent_mode"
echo "x86_64" > "$HS/host_arch"       # Host-Architektur (uname -m-Mock); "aarch64" = Fremd-Arch-Falle

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht: $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: $1"
    else fail "Datei fehlt: $1"; fi
}
assert_no_file() {
    if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): $1"
    else pass "Datei fehlt (korrekt): $1"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$1 enthält: $2"
    else fail "$1 enthält NICHT: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$1 matcht: $2"
    else fail "$1 matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$1 enthält (sollte nicht): $2"
    else pass "$1 enthält nicht (korrekt): $2"; fi
}
assert_calls() { # COUNT needle in mock-calls log (host-mocks: pct/systemctl/apt)
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_docker() { # COUNT needle in docker_calls.log (docker compose …)
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
    else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}

# ── Mock-Umgebung bauen (env -i: Profil-Funktionen wie grep→ugrep meiden) ──
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() { # echte Binaries per Symlink verfügbar halten (Shadowing via PATH-Reihenfolge)
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id hostname
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-wget"  "$HOSTBIN/wget"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-uname" "$HOSTBIN/uname"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"
ln -sf "$MK/mock-sleep" "$INNERBIN/sleep"

# ── Inner-Fakebin: nacktes Debian simulieren (KEIN curl, KEIN docker) ──────
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-ip"        "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"  "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"    "$INNERBIN/getent"

seed_inner_tools() { # simuliert bereits installiertes curl+docker (Update-Pfad)
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-docker" "$INNERBIN/docker"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/docker"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
# uname-Mock: Host-Architektur aus $HS/host_arch (x86_64 | aarch64 | other).
set -u
HS="${HARNESS_STATE:?}"
arch=$(/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64")
echo "$arch"
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    create)
        echo "pct $*" >> "$HS/calls.log"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo '__lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2
            hostname="ct-$id"
            prev=""
            for a in "$@"; do
                if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
                prev="$a"
            done
            echo "$id stopped $hostname" >> "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            echo "$hostname" > "$HS/ct_${id}.hostname"
            exit 0
        fi
        hostname="ct-$id"
        prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo '__lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2
            exit 1
        fi
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname"
        exit 0 ;;
    push)
        src="$1"; dst="$2"; shift 2
        mkdir -p "$MK$(dirname "$dst")"
        # /tmp zuerst (die /etc-Ersetzung injiziert selbst ein /tmp/ – Mock-Root
        # liegt unter /tmp und würde sonst doppelt umgeschrieben).
        # /etc/rakazo.env wird ZWAR umgeschrieben (das Inner-Script schreibt die
        # Datei im Mock-Root) – aber der in der Unit stehende EnvironmentFile-
        # Pfad muss ein Literal bleiben. Darum: Pfad in der Unit per Token
        # schützen, Rest normal umschreiben.
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" \
                 -e "s|EnvironmentFile=/etc/rakazo.env|EnvironmentFile=@@RAKENV@@|g" \
                 -e "s|/etc/|$MK/etc/|g" \
                 -e "s|@@RAKENV@@|/etc/rakazo.env|g" "$src" > "$MK$dst"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then
            echo "mock: exec erzwingt Fehler" >&2
            exit 255
        fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            a="${a//\/opt\/rakazo/$MK/opt/rakazo}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do
            newargs+=("$(rewrite_path "$a")")
        done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do
            newenvs+=("$(rewrite_path "$a")")
        done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    enter|config|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
# pveam-Mock: Templates je Host-Architektur ($HS/host_arch). amd64-Host bekommt
# ein passendes amd64 + ein NEUERES arm64 (das der Installer ignorieren MUSS).
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
ARCH=$(/bin/cat "$HS/host_arch" 2>/dev/null || echo "amd64")
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" && ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "arm64" ]]; then
                echo "debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            else
                echo "debian-13-standard_13.6-1_amd64.tar.zst  123456789"
                echo "debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            fi
        fi
        exit 0 ;;
    available)
        if [[ ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "arm64" ]]; then
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            else
                echo "system          debian-13-standard_13.6-1_amd64.tar.zst  123456789"
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            fi
        fi
        exit 0 ;;
    update)   exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        if [[ "$ARCH" == "arm64" ]]; then
            touch "$HS/templates/debian-13-standard_13.9-1_arm64.tar.zst"
        else
            touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
        fi
        touch "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-wget" <<'EOF'
#!/usr/bin/env bash
# wget-Mock: generischer Download (SSH-Key-URL etc.) – schreibt Stub in -O-Ziel.
set -u
HS="${HARNESS_STATE:?}"
url=""; outfile=""; prev=""
for a in "$@"; do
    case "$a" in http://*|https://*) url="$a" ;; esac
    if [[ "$prev" == "-O" ]]; then outfile="$a"; fi
    prev="$a"
done
echo "wget $*" >> "$HS/calls.log" 2>/dev/null || true
if [[ -n "$outfile" ]]; then echo "mock-wget-content" > "$outfile"; else echo "mock-wget-content"; fi
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: bedient Upstream-Downloads (Compose + .env-Beispiel), get.docker.com
# und Health-Checks. URL ist NICHT das letzte Argument → aus ALLEN Args extrahieren.
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
url=""; outfile=""; prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://get.docker.com)
        [[ -n "$outfile" ]] || { echo "curl mock: get.docker.com ohne -o" >&2; exit 1; }
        cat > "$outfile" <<'STUB'
#!/usr/bin/env bash
# get.docker.com-Mock-Stub: installiert docker-CLI + compose-plugin (Mock)
INNERBIN_DIR="${MKROOT:?MKROOT fehlt}/bin-inner"
ln -sf "$MKROOT/mock-docker" "$INNERBIN_DIR/docker" 2>/dev/null
exit 0
STUB
        chmod +x "$outfile"
        exit 0 ;;
    */infra/compose/docker-compose.images.yml)
        [[ -n "$outfile" ]] || { echo "curl mock: compose ohne -o" >&2; exit 1; }
        if [[ -f "$HS/fail_compose" ]]; then echo "curl: (22) error downloading" >&2; exit 22; fi
        /bin/cat "$MK/fixtures/docker-compose.images.yml" > "$outfile"
        exit 0 ;;
    */infra/compose/.env.images.example)
        [[ -n "$outfile" ]] || { echo "curl mock: env-beispiel ohne -o" >&2; exit 1; }
        /bin/cat "$MK/fixtures/env.images.example" > "$outfile"
        exit 0 ;;
esac

# Health-/HTTP-Checks (Web-UI; 2xx/3xx zählen beide als "antwortet")
code="200"
if [[ -f "$HS/host_curl_fail" && -z "${MKROOT:-}" ]]; then
    code="000"
fi
if [[ -n "${MKROOT:-}" ]]; then
    [[ -f "$HS/fail_web"  ]] && code="000"
    [[ -f "$HS/web_302"   ]] && code="302"
fi
echo "$code"
[[ "$code" == "000" ]] && exit 7 || exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) exit 0 ;;
    compose)
        shift
        # Compose-Optionen mit Wert überspringen. ACHTUNG: `-f` ist KEIN
        # `--...`-Token, deshalb darf die Schleife nicht an `--*` hängen
        # (vorher: `c=-f`, das Subcommand wurde nie erreicht).
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --project-directory|--file|-f) shift 2 ;;
                --*) break ;;
                *) break ;;
            esac
        done
        c="${1:-}"
        case "$c" in
            version) echo "Docker Compose version v2.39.2"; exit 0 ;;
            config)
                [[ -f "$HS/docker_config_fail" ]] && exit 1
                exit 0 ;;
            pull)   exit 0 ;;
            up)     touch "$HS/stack_up"; exit 0 ;;
            stop)   rm -f "$HS/stack_up"; exit 0 ;;
            # `ps` meldet den Stack NUR, wenn er oben ist. In der Realität
            # hängt das an den laufenden Containern; hier am Marker `stack_up`,
            # den `up` setzt. (Vorher: `ps` war immer leer → die Installation
            # schlug mit "Kern-Services fehlen" fehl.)
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                if [[ -f "$HS/stack_up" ]]; then
                    api_state="running";  [[ -f "$HS/api_down"  ]] && api_state="restarting"
                    web_state="running";  [[ -f "$HS/web_down"  ]] && web_state="restarting"
                    printf 'postgres running\nsupervisor running\napi %s\nworker running\nweb %s\n' "$api_state" "$web_state"
                fi
                exit 0 ;;
            logs)   echo "mock-compose-log-line"; exit 0 ;;
            *)      exit 0 ;;
        esac ;;
    *) echo "mock-docker: $sub (ignored)"; exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"; echo "${2:-}" >> "$HS/enabled_units"; exit 0 ;;
    start)
        if [[ "${2:-}" == "rakazo" ]]; then
            [[ -f "$unitdir/rakazo.service" ]] || { echo "mock: rakazo.service fehlt" >&2; exit 1; }
            touch "$HS/rakazo_active"
        elif [[ "${2:-}" == "docker" ]]; then
            touch "$HS/docker_active"
        fi
        exit 0 ;;
    stop)
        rm -f "$HS/rakazo_active" "$HS/docker_active"; exit 0 ;;
    is-active)
        svc="${3:-${2:-}}"
        if [[ "$svc" == "rakazo" && -f "$HS/rakazo_active" ]]; then exit 0; fi
        if [[ "$svc" == "docker" && -f "$HS/docker_active" ]]; then exit 0; fi
        exit 3 ;;
    status) echo "mock: ${2:-} active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP group default qlen 1000\n'
printf '    inet %s/24 scope global eth0\n       valid_lft forever preferred_lft forever\n' "$IP"
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_hostname_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "rakazo"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
# DNS-Mock: ok | fail | flaky (jeder 4. failt) | fail_then_ok (9x fail, dann ok)
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    flaky)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        if [[ $((n % 4)) -eq 0 ]]; then exit 2; fi
        exit 0 ;;
    fail_then_ok)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        [[ "$n" -le 9 ]] && exit 2
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: installiert curl real in der Inner-Fakebin (Bootstrap-Reihenfolge)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        if [[ "$a" == "curl" && ! -e "$INNERBIN_DIR/curl" ]]; then
            ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl"
        fi
        if [[ "$a" == docker* && ! -e "$INNERBIN_DIR/docker" ]]; then
            ln -sf "$MK/mock-docker" "$INNERBIN_DIR/docker"
        fi
    done
fi
exit 0
EOF

# ── Upstream-Fixtures (Compose + .env-Beispiel, wie vom echten Upstream) ────
mkdir -p "$MK/fixtures"
cat > "$MK/fixtures/env.images.example" <<'ENVFIX'
POSTGRES_USER=rakazo
POSTGRES_PASSWORD=
POSTGRES_DB=rakazo
POSTGRES_APP_PASSWORD=
BETTER_AUTH_SECRET=
ENCRYPTION_KEY=
CONTENT_ENCRYPTION=on
SECRET_STORE=encrypted
BETTER_AUTH_URL=http://127.0.0.1:5173
WEB_ORIGIN=http://127.0.0.1:5173
API_URL=http://127.0.0.1:5173
RAKAZO_WEB_BIND=127.0.0.1
RAKAZO_HOST=localhost
SIGNUPS_ENABLED=true
SANDBOX_PROVIDER=docker
SANDBOX_SUPERVISOR_TOKEN=
SCREEN_PROXY_SECRET=
OPENROUTER_API_KEY=
LOG_LEVEL=info
RAKAZO_IMAGE=ghcr.io/elie222/rakazo/app
RAKAZO_IMAGE_TAG=latest
RAKAZO_COMPUTER_IMAGE=ghcr.io/elie222/rakazo/computer
RAKAZO_UPDATER_TOKEN=
ENVFIX

cat > "$MK/fixtures/docker-compose.images.yml" <<'COMPFIX'
name: rakazo
services:
  postgres:
    image: ${POSTGRES_IMAGE:-postgres:16@sha256:e17e86066e5ef83e0952a9347f5c792b7ece00972e2aa787a6986f471b3dd3d5}
    restart: unless-stopped
    networks:
      - data
  computer:
    image: ${RAKAZO_COMPUTER_IMAGE:-ghcr.io/elie222/rakazo/computer}:${RAKAZO_COMPUTER_IMAGE_TAG:-latest}
    network_mode: none
    restart: "no"
  data-init:
    image: ${BUSYBOX_IMAGE:-busybox:1}
    restart: "no"
  supervisor:
    image: ${RAKAZO_IMAGE:-ghcr.io/elie222/rakazo/app}:${RAKAZO_IMAGE_TAG:-latest}
    restart: unless-stopped
    networks:
      - app
  migrate:
    image: ${RAKAZO_IMAGE:-ghcr.io/elie222/rakazo/app}:${RAKAZO_IMAGE_TAG:-latest}
    restart: "no"
    networks:
      - data
  api:
    image: ${RAKAZO_IMAGE:-ghcr.io/elie222/rakazo/app}:${RAKAZO_IMAGE_TAG:-latest}
    restart: unless-stopped
    ports:
      - "127.0.0.1:${RAKAZO_API_PORT:-3100}:3100"
    networks:
      - app
      - data
  worker:
    image: ${RAKAZO_IMAGE:-ghcr.io/elie222/rakazo/app}:${RAKAZO_IMAGE_TAG:-latest}
    restart: unless-stopped
    networks:
      - app
      - data
  web:
    image: ${RAKAZO_IMAGE:-ghcr.io/elie222/rakazo/app}:${RAKAZO_IMAGE_TAG:-latest}
    restart: unless-stopped
    ports:
      - "${RAKAZO_WEB_BIND:-127.0.0.1}:${RAKAZO_WEB_PORT:-5173}:5173"
    networks:
      - app
volumes:
  pgdata:
  appdata:
  webassets:
networks:
  app:
  data:
    internal: true
COMPFIX

chmod +x "$MK"/mock-* "$MK"/bin-host/* "$MK"/bin-inner/* 2>/dev/null

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS"; mkdir -p "$HS" "$HS/templates" "$MK/etc/systemd/system" "$MK/etc/dhcp" \
        "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
    # Auch den Container-Kram wegräumen – sonst erbt ein Test die .env (und
    # damit z. B. einen gesetzten OPENROUTER_API_KEY) des vorherigen Falls.
    rm -rf "$MK/opt/rakazo" "$MK/etc/rakazo.env" "$MK/etc/systemd/system/rakazo.service"
    echo "$CT_IP" > "$HS/ct_ip"
    : > "$HS/ct_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    echo "x86_64" > "$HS/host_arch"
    unseed_inner_tools
}
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_stdin() {
    local input="$1"; shift
    ( printf '%s\n' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_devnull() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c() { # ECHTES bash -c-Muster: Option wird als $0 geliefert
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c_dashdash() { # `... " -- --status`: $0 = '--', $1 = --status
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "--" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
seed_ct() { # laufender CT mit installiertem Stack
    reset_state
    echo "200 running rakazo" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "rakazo" > "$HS/ct_200.hostname"
    mkdir -p "$MK/opt/rakazo" "$MK/etc/systemd/system" "$MK/etc" "$MK/var/log"
    seed_inner_tools
    touch "$HS/stack_up" "$HS/rakazo_active" "$HS/template_downloaded"
    touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
    touch "$MK/etc/systemd/system/rakazo.service"
    cat > "$MK/opt/rakazo/.env" <<ENVSEED
POSTGRES_USER=rakazo
POSTGRES_PASSWORD=fixedpostgrespassword0000000000
POSTGRES_DB=rakazo
POSTGRES_APP_PASSWORD=fixedapppassword11111111111111
BETTER_AUTH_SECRET=deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef
ENCRYPTION_KEY=cafebabecafebabecafebabecafebabecafebabecafebabecafebabecafebabe
CONTENT_ENCRYPTION=on
BETTER_AUTH_URL=http://$CT_IP:5173
WEB_ORIGIN=http://$CT_IP:5173
API_URL=http://$CT_IP:5173
RAKAZO_WEB_BIND=0.0.0.0
RAKAZO_HOST=$CT_IP
RAKAZO_ALLOWED_HOSTS=$CT_IP,localhost,127.0.0.1
SIGNUPS_ENABLED=true
SANDBOX_PROVIDER=docker
SANDBOX_COMPUTER_EGRESS=open
SANDBOX_SUPERVISOR_TOKEN=fixedsupervisortoken2222222222222222
SCREEN_PROXY_SECRET=fixedscreenproxysecret3333333333
LOG_LEVEL=info
ENVSEED
}

ENV_PATH="$MK/opt/rakazo/.env"
COMPOSE_PATH="$MK/opt/rakazo/docker-compose.images.yml"
UNIT_PATH="$MK/etc/systemd/system/rakazo.service"
SYNC_PATH="$MK/opt/rakazo/sync-origin.sh"

echo "════════════════════════════════════════════════════════════"
echo " 🧪 Rakazo-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
t "--help"
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "Rakazo – Proxmox-Installer"
assert_out "--update"

t "unbekannte Option"
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "--port ungültig"
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Port: 'abc'"

t "--version ungültig (Sonderzeichen)"
ec=$(run_installer --version "latest rm -rf"); assert_exit 1 "$ec"
assert_out "Ungültige Versions-Pin-Angabe"

t "\$0-Fallback (bash -c-Muster: Option als \$0)"
ec=$(run_installer_bash_c); assert_exit 0 "$ec"
assert_out "Status Rakazo"

# Grube `--`: `bash -c "..." -- --update` belegt $0 mit "--". Der `--`-Zweig
# hatte `shift` (verschiebt Funktionsparameter, lässt i unverändert) → der
# Installer hing in einer Endlosschleife und starb mit Exit 1 in Zeile 336.
t "nackter -- Trenner (bash -c-Muster: \$0 = '--')"
ec=$(run_installer_bash_c_dashdash); assert_exit 0 "$ec"
assert_out "Status Rakazo"

t "--openrouter-key Platzhalter (sk-or-v1-...) → die()"
ec=$(run_installer --update --openrouter-key "sk-or-v1-..."); assert_exit 1 "$ec"
assert_out "OPENROUTER_API_KEY ist noch ein Platzhalter"

t "--openrouter-key zu kurz → die()"
ec=$(run_installer --update --openrouter-key "sk-or-v1-abc"); assert_exit 1 "$ec"
assert_out "OPENROUTER_API_KEY ist zu kurz"

t "--openrouter-key echter Key (lang) → ok"
reset_state
ec=$(run_installer --openrouter-key "sk-or-v1-0123456789abcdef0123456789abcdef"); assert_exit 0 "$ec"
assert_out "OPENROUTER_API_KEY gesetzt (per --openrouter-key)"

t "nächste freie CT-ID (200-202 belegt)"
reset_state
printf '200 running foo\n201 running bar\n202 running baz\n' > "$HS/ct_list"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 203"
assert_fcontains "$HS/ct_203.create" "hostname rakazo"

t "pct list ohne Lock-Spalte (Name \$NF)"
reset_state
printf '200 running rakazo' > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
seed_inner_tools
touch "$HS/stack_up" "$HS/rakazo_active" "$HS/template_downloaded"
mkdir -p "$MK/opt/rakazo" "$MK/etc/systemd/system"
touch "$MK/etc/systemd/system/rakazo.service"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – rakazo"

# ════════════════ B. Install End-to-End ════════════════
t "Install End-to-End (nacktes Debian: curl+docker bootstrappen, Upstream-Download)"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Container-IP: $CT_IP"
assert_out "DNS im Container funktioniert (3x bestätigt)"
assert_out "debian-13-standard_13.6-1_amd64"
assert_fcontains "$HS/ct_200.create" "unprivileged"
assert_fcontains "$HS/ct_200.create" "nesting=1,keyctl=1"
assert_fcontains "$HS/ct_200.create" "onboot 1"
assert_fcontains "$HS/ct_200.create" "memory 8192"
assert_fcontains "$HS/ct_200.create" "swap 2048"
assert_fregex "$HS/ct_200.create" "rootfs local-lvm:20"
assert_fcontains "$HS/ct_200.create" "firewall=0"
assert_calls 1 "apt-get install"
assert_calls 1 "https://get.docker.com"
assert_calls 1 "infra/compose/docker-compose.images.yml"
assert_calls 1 "infra/compose/.env.images.example"
assert_docker 1 "pull"
assert_docker 1 "up"
assert_out "🤖  Rakazo ist bereit!"
assert_out "http://$CT_IP:5173"
assert_out "Service rakazo läuft (systemctl is-active)"
assert_out "Compose-Kern-Services laufen (postgres, api, web)"
assert_out "Web-UI antwortet (HTTP 200 auf Port 5173)"
assert_out "Vom Host erreichbar: http://$CT_IP:5173 (HTTP 200)"
assert_out "Status:     bash -c"
assert_out "Update:     bash -c"
assert_out "Deinstall:  bash -c"

t "Compose-Datei: verbatim vom Upstream (github-first, kein Drift)"
assert_file "$COMPOSE_PATH"
assert_fcontains "$COMPOSE_PATH" "name: rakazo"
assert_fcontains "$COMPOSE_PATH" 'image: ${RAKAZO_IMAGE:-ghcr.io/elie222/rakazo/app}:${RAKAZO_IMAGE_TAG:-latest}'
assert_fcontains "$COMPOSE_PATH" '"${RAKAZO_WEB_BIND:-127.0.0.1}:${RAKAZO_WEB_PORT:-5173}:5173"'
assert_no_fcontains "$COMPOSE_PATH" "5432:5432"   # Postgres NICHT exponiert
assert_fcontains "$COMPOSE_PATH" "internal: true" # data-Netz intern

t ".env vollständig & Secrets-Format"
assert_file "$ENV_PATH"
assert_fregex "$ENV_PATH" '^POSTGRES_PASSWORD=[0-9a-f]{32}$'
assert_fregex "$ENV_PATH" '^POSTGRES_APP_PASSWORD=[0-9a-f]{32}$'
assert_fregex "$ENV_PATH" '^BETTER_AUTH_SECRET=[0-9a-f]{64}$'
assert_fregex "$ENV_PATH" '^ENCRYPTION_KEY=[0-9a-f]{64}$'
assert_fregex "$ENV_PATH" '^SCREEN_PROXY_SECRET=[0-9a-f]{64}$'
assert_fregex "$ENV_PATH" '^SANDBOX_SUPERVISOR_TOKEN=[0-9a-f]{64}$'
assert_fcontains "$ENV_PATH" "RAKAZO_WEB_BIND=0.0.0.0"
assert_fcontains "$ENV_PATH" "SANDBOX_COMPUTER_EGRESS=open"
assert_fregex "$ENV_PATH" '^OPENROUTER_API_KEY=$'   # leer (kein Key gesetzt)
env_mode=$(/bin/stat -c '%a' "$ENV_PATH" 2>/dev/null || echo "?")
if [[ "$env_mode" == "600" ]]; then pass ".env chmod 600"
else fail ".env chmod 600 (ist $env_mode)"; fi

t "systemd-Unit: Restart=on-failure + Prod-Pfade + detached compose"
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "Restart=on-failure"
assert_fcontains "$UNIT_PATH" "RestartSec=15"
assert_fcontains "$UNIT_PATH" "Type=oneshot"
assert_fcontains "$UNIT_PATH" "RemainAfterExit=yes"
assert_fcontains "$UNIT_PATH" "ExecStartPre=/opt/rakazo/sync-origin.sh"
assert_fcontains "$UNIT_PATH" "ExecStart=/usr/bin/docker compose -f /opt/rakazo/docker-compose.images.yml up -d --pull=missing --wait"
assert_fcontains "$UNIT_PATH" "After=network-online.target docker.service"
assert_fcontains "$UNIT_PATH" "Requires=docker.service"
assert_fcontains "$UNIT_PATH" "WantedBy=multi-user.target"
# Restart=always + Type=oneshot = Endlosschleife (oneshot feuert auch nach
# sauberem Durchlauf) – Regression, die den Reboot-Test gekostet hätte.
assert_no_fcontains "$UNIT_PATH" "Restart=always"
# Pin muss als EnvironmentFile in die Unit – die .env allein liest Compose nicht.
assert_fcontains "$UNIT_PATH" "EnvironmentFile=/etc/rakazo.env"

t "Image-Pin: /etc/rakazo.env geschrieben (Interpolation-Env der Unit)"
assert_file "$MK/etc/rakazo.env"
assert_fcontains "$MK/etc/rakazo.env" "RAKAZO_IMAGE_TAG=latest"

t "Sync-Script: Origin = echte CT-IP + Allowed-Hosts + Loopback"
assert_file "$SYNC_PATH"
assert_fcontains "$SYNC_PATH" 'BASH_SOURCE[0]'
assert_fcontains "$SYNC_PATH" "eth0"
assert_fcontains "$SYNC_PATH" "set_key BETTER_AUTH_URL"
assert_fcontains "$SYNC_PATH" "set_key WEB_ORIGIN"
assert_fcontains "$SYNC_PATH" "set_key API_URL"
assert_fcontains "$SYNC_PATH" "set_key RAKAZO_ALLOWED_HOSTS"
# DHCP-IP-Wechsel: alte Origin als Extra-Origin behalten (sonst 403 INVALID_ORIGIN)
assert_fcontains "$SYNC_PATH" "set_key RAKAZO_EXTRA_AUTH_ORIGINS"
assert_fcontains "$SYNC_PATH" "OLD_ORIGIN"

t "Invalid-origin-Regression: Origin-Variablen = echte CT-IP (nicht Loopback)"
assert_fregex "$ENV_PATH" '^BETTER_AUTH_URL=http://'"$CT_IP"':5173$'
assert_fregex "$ENV_PATH" '^WEB_ORIGIN=http://'"$CT_IP"':5173$'
assert_fregex "$ENV_PATH" '^API_URL=http://'"$CT_IP"':5173$'
assert_no_fcontains "$ENV_PATH" "WEB_ORIGIN=http://127.0.0.1"

t "Install mit --port 4545"
reset_state
ec=$(run_installer --port 4545); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "RAKAZO_WEB_PORT=4545"
assert_fregex "$ENV_PATH" '^WEB_ORIGIN=http://'"$CT_IP"':4545$'
assert_out "http://$CT_IP:4545"

t "Install mit --openrouter-key"
reset_state
ec=$(run_installer --openrouter-key "sk-or-v1-test123"); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENROUTER_API_KEY=sk-or-v1-test123"
assert_out "OPENROUTER_API_KEY gesetzt (per --openrouter-key)"

t "Install mit --version v1.2.3 (Image-Pin + Download-Ref)"
reset_state
ec=$(run_installer --version v1.2.3); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "RAKAZO_IMAGE_TAG=v1.2.3"
# Download-Ref = v1.2.3 (kein main) → Mock-Curl muss die passende URL bedienen:
assert_calls 1 "rakazo/v1.2.3/infra/compose/docker-compose.images.yml"
assert_out "Image-Pin: v1.2.3"

t "Install mit statischer IP (--ip)"
reset_state
echo "192.168.178.77" > "$HS/ct_ip"
ec=$(run_installer --ip 192.168.178.77/24 --gateway 192.168.178.1); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_200.create" "ip=192.168.178.77/24,gateway=192.168.178.1"
assert_out "http://192.168.178.77:5173"
assert_fregex "$ENV_PATH" '^WEB_ORIGIN=http://192.168.178.77:5173$'

t "Install: Web-UI antwortet mit 302 (Redirect auf Login) – auch ok"
reset_state
touch "$HS/web_302"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Web-UI antwortet (HTTP 302 auf Port 5173)"

t "Install: api nicht oben → Warnung, Installation trotzdem grün"
reset_state
touch "$HS/api_down"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Diese Services sind (noch) nicht oben: api"

t "Install: CT existiert bereits → die() mit Update-Hinweis"
reset_state
echo "200 running rakazo" > "$HS/ct_list"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_out "--update"

t "Install --force: bestehender CT wird gelöscht und neu angelegt"
reset_state
echo "200 running rakazo" > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
echo "rakazo" > "$HS/ct_200.hostname"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
ec=$(run_installer --force); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_out "neu an"
assert_fcontains "$HS/ct_200.create" "hostname rakazo"

t "Arch-Filter: amd64-Host ignoriert NEUERES arm64-Template (Live-Grube 2026-11-22)"
reset_state
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Host-Architektur: x86_64 → Template-Suffix 'amd64'"
assert_out "Template: debian-13-standard_13.6-1_amd64.tar.zst"
assert_out "Container 200 läuft (Status: running)"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.6-1_amd64.tar.zst"

t "Arch-Filter: Download-Pfad ignoriert Fremd-Arch (kein Template im Cache)"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "lade es herunter"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.6-1_amd64.tar.zst"

t "Arch-Filter: arm64-Host bekommt arm64-Template"
reset_state
echo "aarch64" > "$HS/host_arch"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.9-1_arm64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Template-Suffix 'arm64'"
assert_out "Template: debian-13-standard_13.9-1_arm64.tar.zst"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.9-1_arm64.tar.zst"

t "verify_ct_started: pct create Exit-0-Täuschung (spawn fail) → die() mit Fehlerkette"
reset_state
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
touch "$HS/create_spawn_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Container 200 läuft NICHT (Status: stopped)"
assert_out "Failed to spawn container"
assert_out "Start-Versuch mit vollständiger Fehlerausgabe"
assert_out "pct start sagte:"
assert_out "pct start 200 && pct status 200"

t "Install: pct create schlägt fehl → komplette Fehlerkette + --debug-Hinweis"
reset_state
touch "$HS/create_fail"
ec=$(run_installer); assert_exit 255 "$ec"
assert_out "Installationsfehler – Exit-Code 255"
assert_out "Fehlgeschlagener Befehl"
assert_out "--debug"
assert_out "Neu ausführen mit vollem bash -x-Trace"

t "Install: DNS tot ohne Fallback-Erfolg → die() mit Diagnose"
reset_state
echo "getent_mode=fail" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "DNS im Container weiterhin ohne Funktion"
assert_out "Port 53"

t "Install: Compose-Download schlägt fehl → die() mit Diagnose-URL"
reset_state
# fail_compose lässt den Mock-Curl die Compose-URL mit Fehler beenden
touch "$HS/fail_compose"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "docker-compose.images.yml konnte nicht geladen werden"

# ════════════════ C. Update ════════════════
t "--update: Secrets + Keys bleiben erhalten, Images werden neu gezogen"
seed_ct
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_docker 1 "pull"
assert_fcontains "$ENV_PATH" "BETTER_AUTH_SECRET=deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
assert_fcontains "$ENV_PATH" "ENCRYPTION_KEY=cafebabecafebabecafebabecafebabecafebabecafebabecafebabecafebabe"
assert_fcontains "$ENV_PATH" "POSTGRES_PASSWORD=fixedpostgrespassword0000000000"
assert_fregex "$ENV_PATH" '^WEB_ORIGIN=http://'"$CT_IP"':5173$'
assert_out "Update abgeschlossen – Daten (Docker-Volumes) blieben erhalten."

t "--update auf gestopptem CT → startet ihn selbst (Grube 10)"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_calls 1 "pct start 200"
assert_out "läuft nicht (Status: stopped) – starte ihn"

t "--update --openrouter-key setzt Key in bestehende .env"
seed_ct
ec=$(run_installer --update --openrouter-key "sk-or-v1-upd0123456789"); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENROUTER_API_KEY=sk-or-v1-upd0123456789"
assert_fcontains "$ENV_PATH" "BETTER_AUTH_SECRET=deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"

t "--update --version v2.0.0 → Compose mit neuem Pin"
seed_ct
ec=$(run_installer --update --version v2.0.0); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "RAKAZO_IMAGE_TAG=v2.0.0"
assert_out "Image-Pin: v2.0.0"

t "--update ohne CT → die() mit Install-Hinweis"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'rakazo' gefunden"
assert_out "Erst installieren"

# ════════════════ D. Uninstall ════════════════
t "--uninstall --yes: CT stoppen + löschen"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_calls 1 "pct stop 200"
assert_calls 1 "pct destroy 200 --purge"
if /bin/grep -q "200" "$HS/ct_list" 2>/dev/null; then fail "CT noch in ct_list"
else pass "CT aus ct_list entfernt"; fi

t "--uninstall ohne CT → nichts zu tun (exit 0)"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "nichts zu tun"

t "--uninstall ohne --yes, stdin 'nein' → Abbruch, CT bleibt"
seed_ct
ec=$(run_installer_stdin "nein" --uninstall); assert_exit 0 "$ec"
assert_out "Abgebrochen – nichts gelöscht"
assert_calls 0 "pct destroy 200"

t "--uninstall ohne --yes, kein stdin → die() mit --yes-Hinweis"
seed_ct
ec=$(run_installer_devnull --uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung erhalten"
assert_out "--uninstall --yes"

# ════════════════ E. Status ════════════════
t "--status (laufend): Service, Stack, Modell-Key-Warnung, Web-UI 200"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – rakazo"
assert_out "Service:   rakazo läuft (systemctl is-active)"
assert_out "Stack:     postgres running supervisor running api running"
assert_out "WEB_ORIGIN: http://$CT_IP:5173"
assert_out "Modell-Key: NICHT gesetzt"
assert_out "Web-UI:    http://$CT_IP:5173  (HTTP 200)"

t "--status: OpenRouter-Key gesetzt → Modell-Key ok (kein Wert im Log!)"
seed_ct
/bin/grep -q '^OPENROUTER_API_KEY=' "$ENV_PATH" || echo "OPENROUTER_API_KEY=sk-or-secret-abc123" >> "$ENV_PATH"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Modell-Key: gesetzt (OPENROUTER_API_KEY)"
assert_no_out "sk-or-secret-abc123"

t "--status: Host_curl_fail → Warnung mit HTTP 000"
seed_ct
touch "$HS/host_curl_fail"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "HTTP-Code 000 von http://$CT_IP:5173"

t "--status: gestoppter CT → Start-Hinweis, keine falschen Fehler"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "nicht gestartet (stopped)"
assert_out "Starten:    pct start 200"

t "--status ohne CT → Hinweis + Install-Befehl (exit 0)"
reset_state
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname 'rakazo' gefunden"

# ════════════════ Zusammenfassung ════════════════
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: $PASSED bestanden, $FAILED fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"
if [[ "$FAILED" -gt 0 ]]; then
    KEEP=1
    echo "(Behalten für Fehlersuche: $MK)"
    exit 1
fi
exit 0