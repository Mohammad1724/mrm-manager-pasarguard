#!/bin/bash
# MRM Manager v1.5.28
# extras_advanced.sh — advanced extras (MRM-051)
#   1) HAProxy single-port 443 (panel + subscription + node by SNI)
#   2) Restore/convert with a different database type (SQLite <-> PostgreSQL)
#   3) Send a backup to a destination server (scp + remote checksum)
#
# Rules for everything here: back up first, validate before applying,
# roll back on error, and report honestly — never a fake success.

MRM_DIR="${MRM_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)}"
[ -r "$MRM_DIR/utils.sh" ] || MRM_DIR="/opt/mrm-manager"
# shellcheck source=/dev/null
if [ -z "${PANEL_DIR:-}" ] || ! declare -f load_panel_config >/dev/null 2>&1; then source "$MRM_DIR/utils.sh"; fi
# shellcheck source=/dev/null
declare -f ui_header >/dev/null 2>&1 || source "$MRM_DIR/ui.sh"

EXTRAS_BACKUP_DIR="${EXTRAS_BACKUP_DIR:-/root/mrm-backups}"

_extras_stamp() { date +%Y%m%d-%H%M%S; }

_extras_valid_domain() {
    local d="$1"
    [ -n "$d" ] && [ "${#d}" -le 253 ] && [[ "$d" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]
}

_extras_valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# Panel service name from compose (pasarguard|panel), empty if unknown
_extras_panel_service() {
    python3 - "$1" <<'PY' 2>/dev/null
import sys, yaml
try:
    doc = yaml.safe_load(open(sys.argv[1])) or {}
    svcs = doc.get("services") or {}
    for name in ("pasarguard", "panel"):
        if name in svcs:
            print(name); break
except Exception:
    pass
PY
}

_extras_container_running() { # compose_file service
    local cid
    cid="$(cd "$PANEL_DIR" && docker compose -f "$1" ps -q "$2" 2>/dev/null | head -1)"
    [ -n "$cid" ] && [ "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)" = "true" ]
}

# Read one KEY=value from an .env file (value may contain '='; quotes stripped)
_extras_env_get() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 1
    grep -m1 -E "^[[:space:]]*${key}[[:space:]]*=" "$file" 2>/dev/null \
        | cut -d'=' -f2- | tr -d "\"'\r" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# ─── 1) HAProxy single-port 443 ─────────────────────────────────────────────
# Official PasarGuard single-port shape: HAProxy owns 443, terminates TLS
# with the existing certificates, and routes by SNI/host:
#   panel domain + subscription domain -> panel (plain HTTP on localhost)
#   node domain                        -> node backend port (TLS passthrough
#                                         is NOT used; HAProxy terminates
#                                         and re-encrypts to the node port)
# The panel is moved to 127.0.0.1:<panel_port> without its own TLS.
# compose + .env + any existing haproxy.cfg are backed up first; the new
# config is validated with `haproxy -c` (host binary or docker image)
# BEFORE anything is restarted; on any failure the backup is restored.
extras_haproxy_single_port() {
    ui_header "HAProxy Single-Port 443" "Panel + subscription + node on one 443, routed by SNI"
    detect_active_panel > /dev/null 2>&1 || true
    local compose env_file
    compose="$(get_panel_compose_file 2>/dev/null || true)"
    env_file="${PANEL_ENV:-$PANEL_DIR/.env}"
    if [ -z "$compose" ] || [ ! -f "$compose" ] || [ ! -f "$env_file" ]; then
        ui_error "Panel compose/.env not found — HAProxy setup needs the panel on this server."
        pause; return 1
    fi
    if ! python3 -c 'import yaml' >/dev/null 2>&1; then
        ui_error "python3-yaml is required to edit docker-compose safely (apt install -y python3-yaml)."
        pause; return 1
    fi

    local panel_dom sub_dom node_dom panel_port node_port
    ui_ask panel_dom "Panel domain (e.g. panel.example.com)"
    _extras_valid_domain "$panel_dom" || { ui_error "Invalid domain: $panel_dom"; pause; return 1; }
    ui_ask sub_dom "Subscription domain (Enter = same as panel)" "$panel_dom"
    _extras_valid_domain "$sub_dom" || { ui_error "Invalid domain: $sub_dom"; pause; return 1; }
    ui_ask node_dom "Node domain (Enter = no node on this port)" ""
    if [ -n "$node_dom" ] && ! _extras_valid_domain "$node_dom"; then
        ui_error "Invalid domain: $node_dom"; pause; return 1
    fi
    ui_ask panel_port "Local panel port behind HAProxy" "8000"
    _extras_valid_port "$panel_port" || { ui_error "Invalid port: $panel_port"; pause; return 1; }
    node_port=""
    if [ -n "$node_dom" ]; then
        ui_ask node_port "Node backend port on this server" "62050"
        _extras_valid_port "$node_port" || { ui_error "Invalid port: $node_port"; pause; return 1; }
    fi

    # Certificates: reuse the existing panel cert layout (.cer + .cer.key)
    local certs_dir="${PANEL_DEF_CERTS:-/var/lib/pasarguard/certs}"
    local d pem_dir="$PANEL_DIR/haproxy-certs"
    for d in "$panel_dom" "$sub_dom" $node_dom; do
        if [ ! -f "$certs_dir/$d.cer" ] || [ ! -f "$certs_dir/$d.cer.key" ]; then
            ui_error "Certificate not found for $d ($certs_dir/$d.cer) — issue it first via SSL menu."
            pause; return 1
        fi
    done

    if [ "$panel_port" = "443" ] || { [ -n "$node_port" ] && [ "$node_port" = "443" ]; }; then
        ui_error "Backend port cannot be 443 — HAProxy itself will own 443."
        pause; return 1
    fi
    # Cert/key must match and not be expired, else HAProxy serves a broken TLS
    for d in "$panel_dom" "$sub_dom" $node_dom; do
        if command -v openssl >/dev/null 2>&1; then
            local _cp _kp
            _cp="$(openssl x509 -in "$certs_dir/$d.cer" -pubkey -noout 2>/dev/null | sha256sum | cut -d' ' -f1)"
            _kp="$(openssl pkey -in "$certs_dir/$d.cer.key" -pubout 2>/dev/null | sha256sum | cut -d' ' -f1)"
            if [ -z "$_cp" ] || [ "$_cp" != "$_kp" ]; then
                ui_error "Certificate/key mismatch or unreadable for $d — re-issue via SSL menu first."
                pause; return 1
            fi
            openssl x509 -in "$certs_dir/$d.cer" -checkend 0 -noout >/dev/null 2>&1 || {
                ui_error "Certificate for $d is EXPIRED — renew via SSL menu first."
                pause; return 1
            }
        fi
    done
    # Backend reachability: HAProxy (host net) dials 127.0.0.1:$panel_port, so
    # the panel must be host-networked or publish that port.
    local _svc; _svc="$(_extras_panel_service "$compose")"
    [ -n "$_svc" ] || { ui_error "Panel service not found in compose (expected pasarguard/panel)."; pause; return 1; }
    if ! python3 - "$compose" "$_svc" "$panel_port" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1])) or {}
svc = (doc.get("services") or {}).get(sys.argv[2]) or {}
if svc.get("network_mode") == "host":
    sys.exit(0)
for p in svc.get("ports") or []:
    if str(p).split(":")[0].strip('"').endswith(sys.argv[3]):
        sys.exit(0)
sys.exit(1)
PY
    then
        ui_error "Panel is not host-networked and does not publish port $panel_port — HAProxy could not reach it. Aborted, nothing changed."
        pause; return 1
    fi

    ui_warning "HAProxy will take over port 443; the panel moves to 127.0.0.1:$panel_port (plain HTTP behind HAProxy)."
    ui_confirm "Continue?" n || { ui_cancelled; pause; return 0; }

    # Backup first
    local backup_dir="$PANEL_DIR/.mrm-haproxy-backup-$(_extras_stamp)"
    mkdir -p "$backup_dir" && chmod 700 "$backup_dir" && cp -a "$compose" "$env_file" "$backup_dir/" || {
        ui_error "Could not back up compose/.env — aborted, nothing changed."
        pause; return 1
    }
    if [ -f "$PANEL_DIR/haproxy.cfg" ]; then
        cp -a "$PANEL_DIR/haproxy.cfg" "$backup_dir/" || {
            ui_error "Could not back up haproxy.cfg — aborted, nothing changed."
            pause; return 1
        }
    fi
    ui_note "Backup: $backup_dir"

    # Combined PEM files for HAProxy (cert + key), 600
    mkdir -p "$pem_dir" && chmod 700 "$pem_dir"
    for d in "$panel_dom" "$sub_dom" $node_dom; do
        ( umask 077; cat "$certs_dir/$d.cer" "$certs_dir/$d.cer.key" > "$pem_dir/$d.pem.tmp" ) \
            && chmod 600 "$pem_dir/$d.pem.tmp" && mv "$pem_dir/$d.pem.tmp" "$pem_dir/$d.pem" || {
            ui_error "Could not build PEM for $d — aborted."
            pause; return 1
        }
    done

    # haproxy.cfg
    {
        echo "global"
        echo "    maxconn 4096"
        echo ""
        echo "defaults"
        echo "    mode http"
        echo "    timeout connect 10s"
        echo "    timeout client  120s"
        echo "    timeout server  120s"
        echo ""
        echo "frontend https_in"
        local _bind="    bind *:443 ssl crt /usr/local/etc/haproxy/certs/$panel_dom.pem"
        [ "$sub_dom" != "$panel_dom" ] && _bind="$_bind crt /usr/local/etc/haproxy/certs/$sub_dom.pem"
        [ -n "$node_dom" ] && [ "$node_dom" != "$panel_dom" ] && [ "$node_dom" != "$sub_dom" ] && _bind="$_bind crt /usr/local/etc/haproxy/certs/$node_dom.pem"
        echo "$_bind"
        if [ -n "$node_dom" ]; then
            echo "    acl is_node hdr(host) -i $node_dom"
            echo "    use_backend node_backend if is_node"
        fi
        echo "    default_backend panel_backend"
        echo ""
        echo "backend panel_backend"
        echo "    server panel 127.0.0.1:$panel_port"
        if [ -n "$node_dom" ]; then
            echo ""
            echo "backend node_backend"
            echo "    server node 127.0.0.1:$node_port ssl verify none"
        fi
    } > "$PANEL_DIR/haproxy.cfg.tmp" && mv "$PANEL_DIR/haproxy.cfg.tmp" "$PANEL_DIR/haproxy.cfg" || {
        ui_error "Could not write haproxy.cfg — aborted."
        [ -f "$backup_dir/haproxy.cfg" ] && cp -a "$backup_dir/haproxy.cfg" "$PANEL_DIR/haproxy.cfg"
        pause; return 1
    }

    # Validate BEFORE applying (host haproxy, else the docker image)
    local valid=0
    if command -v haproxy >/dev/null 2>&1; then
        local _chk; _chk="$(mktemp)" || _chk=""
        if [ -n "$_chk" ]; then
            sed "s|/usr/local/etc/haproxy/certs|$pem_dir|g" "$PANEL_DIR/haproxy.cfg" > "$_chk"
            haproxy -c -f "$_chk" >/dev/null 2>&1 && valid=1
            rm -f "$_chk"
        fi
    elif command -v docker >/dev/null 2>&1; then
        docker run --rm -v "$PANEL_DIR/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
            -v "$pem_dir:/usr/local/etc/haproxy/certs:ro" \
            haproxy:alpine haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg >/dev/null 2>&1 && valid=1
    fi
    if [ "$valid" -ne 1 ]; then
        ui_error "HAProxy config validation failed — restoring backup, nothing applied."
        cp -a "$backup_dir/$(basename "$compose")" "$compose"
        cp -a "$backup_dir/.env" "$env_file"
        if [ -f "$backup_dir/haproxy.cfg" ]; then cp -a "$backup_dir/haproxy.cfg" "$PANEL_DIR/haproxy.cfg"; else rm -f "$PANEL_DIR/haproxy.cfg"; fi
        pause; return 1
    fi
    ui_success "HAProxy config validated"

    # Compose: add haproxy service (host network so 127.0.0.1 backends work)
    if ! python3 - "$compose" <<'PY'
import sys, yaml
path = sys.argv[1]
with open(path) as f:
    doc = yaml.safe_load(f) or {}
services = doc.setdefault("services", {})
services["haproxy"] = {
    "image": "haproxy:alpine",
    "restart": "always",
    "network_mode": "host",
    "volumes": [
        "./haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro",
        "./haproxy-certs:/usr/local/etc/haproxy/certs:ro",
    ],
}
with open(path, "w") as f:
    yaml.safe_dump(doc, f, sort_keys=False)
PY
    then
        ui_error "Could not edit docker-compose — restoring backup."
        cp -a "$backup_dir/$(basename "$compose")" "$compose"
        if [ -f "$backup_dir/haproxy.cfg" ]; then cp -a "$backup_dir/haproxy.cfg" "$PANEL_DIR/haproxy.cfg"; else rm -f "$PANEL_DIR/haproxy.cfg"; fi
        pause; return 1
    fi

    # .env: panel plain HTTP on localhost; HAProxy terminates TLS
    sed -i -E '/^[[:space:]]*(UVICORN_HOST|UVICORN_PORT|UVICORN_SSL_CERTFILE|UVICORN_SSL_KEYFILE|UVICORN_UDS)[[:space:]]*=/d' "$env_file"
    printf 'UVICORN_HOST = 127.0.0.1\nUVICORN_PORT = %s\n' "$panel_port" >> "$env_file"

    if ! (cd "$PANEL_DIR" && docker compose config -q 2>/dev/null); then
        ui_error "Compose validation failed — restoring backup."
        cp -a "$backup_dir/$(basename "$compose")" "$compose"
        cp -a "$backup_dir/.env" "$env_file"
        if [ -f "$backup_dir/haproxy.cfg" ]; then cp -a "$backup_dir/haproxy.cfg" "$PANEL_DIR/haproxy.cfg"; else rm -f "$PANEL_DIR/haproxy.cfg"; fi
        pause; return 1
    fi

    ui_note "Restarting panel + HAProxy…"
    # Panel first (frees 443), then HAProxy; verify both actually run and
    # 443 answers — `up -d` alone succeeds even if HAProxy crash-loops.
    local _ok=1
    (cd "$PANEL_DIR" && docker compose up -d "$_svc") || _ok=0
    if [ "$_ok" = "1" ]; then
        (cd "$PANEL_DIR" && docker compose up -d haproxy) || _ok=0
    fi
    if [ "$_ok" = "1" ]; then
        sleep 3
        _extras_container_running "$compose" "$_svc" || _ok=0
        _extras_container_running "$compose" haproxy || _ok=0
    fi
    if [ "$_ok" = "1" ] && command -v curl >/dev/null 2>&1; then
        curl -sk --max-time 10 --resolve "$panel_dom:443:127.0.0.1" "https://$panel_dom/" -o /dev/null || _ok=0
    fi
    if [ "$_ok" != "1" ]; then
        ui_error "HAProxy/panel did not come up healthy — rolling back to the backup."
        cp -a "$backup_dir/$(basename "$compose")" "$compose"
        cp -a "$backup_dir/.env" "$env_file"
        if [ -f "$backup_dir/haproxy.cfg" ]; then cp -a "$backup_dir/haproxy.cfg" "$PANEL_DIR/haproxy.cfg"; else rm -f "$PANEL_DIR/haproxy.cfg"; fi
        (cd "$PANEL_DIR" && docker compose up -d --remove-orphans "$_svc") ||             ui_error "Rollback restart also failed — restore manually from $backup_dir and run: docker compose up -d"
        pause; return 1
    fi
    echo ""
    ui_success "HAProxy is serving 443 for: $panel_dom${sub_dom:+ $sub_dom}${node_dom:+ $node_dom}"
    ui_note "Certificates still renew via the MRM SSL menu; re-run this after a renewal so HAProxy picks up the new PEM."
    pause
    return 0
}

# ─── 2) Convert database type (SQLite <-> PostgreSQL) ───────────────────────
# Honest limits: conversion uses pgloader (purpose-built for this). Without
# pgloader we STOP with instructions instead of hand-rolling a SQL transform
# that could silently corrupt types/sequences. A safety backup of the
# current database is taken first; the panel is stopped during conversion;
# the target must be empty; the result is verified as far as local tools allow.
extras_convert_database() {
    ui_header "Convert Database Type" "SQLite <-> PostgreSQL, with safety backup"
    detect_active_panel > /dev/null 2>&1 || true
    local env_file="${PANEL_ENV:-$PANEL_DIR/.env}"
    [ -f "$env_file" ] || { ui_error "Panel .env not found: $env_file"; pause; return 1; }

    local db_url current
    db_url="$(_extras_env_get "$env_file" SQLALCHEMY_DATABASE_URL)"
    case "$db_url" in
        sqlite*) current="sqlite" ;;
        postgresql*|postgres*) current="postgresql" ;;
        mysql*|mariadb*) current="mysql" ;;
        *) current="unknown" ;;
    esac
    ui_kv "Current database" "$current"
    if [ "$current" = "unknown" ] || [ "$current" = "mysql" ]; then
        ui_error "Current type '$current' is not supported here (only SQLite <-> PostgreSQL). Nothing changed."
        pause; return 1
    fi
    local target="postgresql"; [ "$current" = "postgresql" ] && target="sqlite"
    ui_kv "Target database" "$target"

    if ! command -v pgloader >/dev/null 2>&1; then
        ui_error "pgloader is not installed — conversion stopped, nothing changed."
        ui_note "Install it first: apt install -y pgloader   (hand-rolled SQL conversion is not safe for this schema)"
        pause; return 1
    fi

    local target_url
    if [ "$target" = "postgresql" ]; then
        ui_note "The target PostgreSQL database must already exist and be EMPTY."
        ui_confirm "Is the target database empty? (pgloader into a non-empty DB can corrupt/duplicate data)" n || { ui_cancelled; pause; return 0; }
        ui_ask target_url "Target URL (postgresql://user:pass@host:5432/dbname)"
        case "$target_url" in postgresql://*|postgres://*) ;; *)
            ui_error "Target must be a postgresql:// URL."; pause; return 1 ;; esac
    else
        local sqlite_path="${DATA_DIR:-/var/lib/pasarguard}/db.sqlite3"
        ui_ask sqlite_path "New SQLite file path" "$sqlite_path"
        case "$sqlite_path" in /*) ;; *) ui_error "Path must be absolute."; pause; return 1 ;; esac
        if [ -e "$sqlite_path" ]; then
            ui_error "Target file already exists: $sqlite_path — refusing to overwrite."
            pause; return 1
        fi
        target_url="sqlite:///$sqlite_path"
    fi

    ui_warning "The panel will be STOPPED during conversion. A safety backup is taken first."
    ui_confirm_word "CONVERT" "Convert $current -> $target?" || { ui_cancelled; pause; return 0; }

    local compose _svc
    compose="$(get_panel_compose_file 2>/dev/null || true)"
    _svc=""; [ -n "$compose" ] && _svc="$(_extras_panel_service "$compose")"
    if [ -n "$compose" ] && [ -z "$_svc" ]; then
        ui_error "Panel service not found in compose — cannot stop it safely. Aborted."
        pause; return 1
    fi
    # Stop the panel BEFORE copying SQLite: copying a live DB (esp. WAL mode)
    # without -wal/-shm produces an incomplete safety backup and source.
    if [ "$current" = "sqlite" ] && [ -n "$compose" ]; then
        ui_note "Stopping panel for a consistent database copy…"
        if ! (cd "$PANEL_DIR" && docker compose stop "$_svc"); then
            ui_error "Panel did not stop — conversion aborted, nothing changed."
            pause; return 1
        fi
    fi

    # Safety backup: .env + current DB dump/file
    local backup_dir="$EXTRAS_BACKUP_DIR/pre-convert-$(_extras_stamp)"
    mkdir -p "$backup_dir" && chmod 700 "$backup_dir" || {
        ui_error "Could not create safety backup dir — aborted."; pause; return 1; }
    cp -a "$env_file" "$backup_dir/" || { ui_error "Could not back up .env — aborted."; pause; return 1; }
    if [ "$current" = "sqlite" ]; then
        local src_file="${db_url#sqlite:///}"
        [ -f "$src_file" ] || src_file="${DATA_DIR:-/var/lib/pasarguard}/db.sqlite3"
        if [ ! -f "$src_file" ]; then
            ui_error "SQLite file not found: $src_file — aborted."
            [ -n "$compose" ] && (cd "$PANEL_DIR" && docker compose start "$_svc") || true
            pause; return 1
        fi
        if ! cp -a "$src_file" "$backup_dir/" ||            { [ -f "$src_file-wal" ] && ! cp -a "$src_file-wal" "$backup_dir/"; } ||            { [ -f "$src_file-shm" ] && ! cp -a "$src_file-shm" "$backup_dir/"; }; then
            ui_error "Safety backup failed — aborted."
            [ -n "$compose" ] && (cd "$PANEL_DIR" && docker compose start "$_svc") || true
            pause; return 1
        fi
    else
        if ! command -v pg_dump >/dev/null 2>&1; then
            ui_error "pg_dump not installed — cannot take a safety backup, aborted."
            pause; return 1
        fi
        # Password travels via PGPASSWORD from the URL parse, never in argv:
        # pg_dump takes the whole URL from the environment instead.
        if ! PGDATABASE="$db_url" pg_dump --format=custom --file="$backup_dir/pre-convert.dump" 2>/dev/null; then
            ui_error "Safety backup (pg_dump) failed — aborted, nothing changed."
            pause; return 1
        fi
        chmod 600 "$backup_dir/pre-convert.dump"
    fi
    ui_success "Safety backup: $backup_dir"

    # Stop panel (PostgreSQL path; SQLite was already stopped above)
    if [ "$current" != "sqlite" ] && [ -n "$compose" ]; then
        if ! (cd "$PANEL_DIR" && docker compose stop "$_svc"); then
            ui_error "Panel did not stop — conversion aborted. Safety backup: $backup_dir"
            pause; return 1
        fi
    fi

    local src_pgloader="$db_url"
    [ "$current" = "sqlite" ] && src_pgloader="sqlite:///${src_file:-${DATA_DIR:-/var/lib/pasarguard}/db.sqlite3}"
    ui_note "Converting with pgloader (this can take a while)…"
    # URLs (with passwords) go in a 600 config file, never in argv (ps-visible)
    local _pgcfg="$backup_dir/.pgloader.load"
    ( umask 077; printf 'LOAD DATABASE\n     FROM %s\n     INTO %s;\n' "$src_pgloader" "$target_url" > "$_pgcfg" )
    chmod 600 "$_pgcfg"
    local _pg_ok=1
    ( umask 077; pgloader "$_pgcfg" > "$backup_dir/pgloader.log" 2>&1 ) || _pg_ok=0
    rm -f "$_pgcfg"
    chmod 600 "$backup_dir/pgloader.log" 2>/dev/null || true
    if [ "$_pg_ok" != "1" ]; then
        ui_error "pgloader failed — .env unchanged. Log: $backup_dir/pgloader.log"
        [ -n "$compose" ] && (cd "$PANEL_DIR" && docker compose start "$_svc") || true
        pause; return 1
    fi
    # Verify the target actually has data where local tools allow it
    if [ "$target" = "sqlite" ]; then
        local _tfile="${target_url#sqlite:///}"
        if [ ! -s "$_tfile" ]; then
            ui_error "Conversion reported success but target SQLite file is missing/empty — .env unchanged."
            [ -n "$compose" ] && (cd "$PANEL_DIR" && docker compose start "$_svc") || true
            pause; return 1
        fi
        # Panel container must be able to write it: match the old DB owner
        if [ -n "${src_file:-}" ] && [ -f "${src_file:-}" ]; then
            chown --reference="$src_file" "$_tfile" 2>/dev/null || true
            chmod --reference="$src_file" "$_tfile" 2>/dev/null || true
        fi
    elif command -v psql >/dev/null 2>&1; then
        local _tables
        _tables="$(PGDATABASE="$target_url" psql -tAc "SELECT count(*) FROM pg_tables WHERE schemaname='public'" 2>/dev/null | tr -d ' ')"
        if [ -z "$_tables" ] || [ "$_tables" = "0" ]; then
            ui_error "Conversion reported success but target PostgreSQL has no tables — .env unchanged."
            [ -n "$compose" ] && (cd "$PANEL_DIR" && docker compose start "$_svc") || true
            pause; return 1
        fi
        ui_note "Target PostgreSQL tables: $_tables"
    else
        ui_warning "psql not installed — target contents could not be verified automatically. Check the panel carefully."
    fi

    # Switch .env only after a successful conversion
    if ! sed -i -E '/^[[:space:]]*SQLALCHEMY_DATABASE_URL[[:space:]]*=/d' "$env_file" ||        ! printf 'SQLALCHEMY_DATABASE_URL = "%s"\n' "$target_url" >> "$env_file"; then
        ui_error "Could not update .env — restoring it and restarting the panel on the old database."
        cp -a "$backup_dir/.env" "$env_file"
        [ -n "$compose" ] && (cd "$PANEL_DIR" && docker compose up -d "$_svc") || true
        pause; return 1
    fi

    if [ -n "$compose" ]; then
        local _up_ok=1
        (cd "$PANEL_DIR" && docker compose up -d "$_svc") || _up_ok=0
        if [ "$_up_ok" = "1" ]; then sleep 3; _extras_container_running "$compose" "$_svc" || _up_ok=0; fi
        if [ "$_up_ok" != "1" ]; then
            ui_error "Panel did not start on the new database — rolling .env back to the old database."
            cp -a "$backup_dir/.env" "$env_file"
            (cd "$PANEL_DIR" && docker compose up -d "$_svc") ||                 ui_error "Rollback restart also failed — restore manually from $backup_dir"
            pause; return 1
        fi
    fi
    echo ""
    ui_success "Database converted: $current -> $target"
    ui_note "Verify users/subscriptions in the panel before deleting the safety backup: $backup_dir"
    pause
    return 0
}

# ─── 3) Send a backup to a destination server ───────────────────────────────
# scp with the user's SSH key or ssh's own interactive password prompt —
# a password is NEVER taken by us, put in argv, or logged. After transfer
# the remote sha256 is compared with the local one.
extras_send_backup() {
    ui_header "Send Backup to Another Server" "scp + remote checksum verification"
    local -a files=()
    local f
    for f in "$EXTRAS_BACKUP_DIR"/MRM-*.tar.gz "$EXTRAS_BACKUP_DIR"/*.tar.gz; do
        [ -f "$f" ] && files+=("$f")
    done
    # De-duplicate (MRM-* matches both globs)
    local -a uniq=(); local seen=" "
    for f in "${files[@]}"; do
        case "$seen" in *" $f "*) ;; *) uniq+=("$f"); seen="$seen$f " ;; esac
    done
    files=("${uniq[@]}")
    if [ "${#files[@]}" -eq 0 ]; then
        ui_error "No backup files found in $EXTRAS_BACKUP_DIR"
        pause; return 1
    fi
    local i=1
    for f in "${files[@]}"; do
        ui_menu_item "$i" "$(basename "$f")" "$(du -h "$f" 2>/dev/null | cut -f1)"
        i=$((i + 1))
    done
    ui_menu_back "Cancel"
    local choice
    ui_select choice
    [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#files[@]}" ] || {
        ui_cancelled; pause; return 0; }
    local file="${files[$((choice - 1))]}"

    local host user port dest_dir
    ui_ask host "Destination host (IP or domain)"
    [[ "$host" =~ ^[A-Za-z0-9._-]+$ ]] || { ui_error "Invalid host: $host"; pause; return 1; }
    ui_ask user "SSH user" "root"
    [[ "$user" =~ ^[A-Za-z0-9._-]+$ ]] || { ui_error "Invalid user: $user"; pause; return 1; }
    ui_ask port "SSH port" "22"
    _extras_valid_port "$port" || { ui_error "Invalid port: $port"; pause; return 1; }
    ui_ask dest_dir "Destination directory" "/root/mrm-backups"
    case "$dest_dir" in /*) ;; *) ui_error "Destination must be an absolute path."; pause; return 1 ;; esac
    case "$dest_dir" in *[!A-Za-z0-9/._-]*) ui_error "Destination path has unsupported characters."; pause; return 1 ;; esac

    local local_sha
    local_sha="$(sha256sum "$file" 2>/dev/null | cut -d' ' -f1)"
    [ -n "$local_sha" ] || { ui_error "Could not checksum $file"; pause; return 1; }

    ui_note "Sending $(basename "$file") to $user@$host:$dest_dir/ (ssh will ask for key/password itself)"
    # stdin stays attached so ssh can prompt; nothing secret passes through us
    local _remote_file
    printf -v _remote_file '%q' "$dest_dir/$(basename "$file")"
    if ! ssh -o ConnectTimeout=15 -p "$port" "$user@$host" "mkdir -p '$dest_dir'"; then
        ui_error "Could not connect / create destination directory."
        pause; return 1
    fi
    if ! scp -o ConnectTimeout=15 -P "$port" "$file" "$user@$host:$dest_dir/"; then
        ui_error "Transfer failed (scp). The partial file may exist on the destination."
        pause; return 1
    fi
    local remote_sha
    remote_sha="$(ssh -o ConnectTimeout=15 -p "$port" "$user@$host" "sha256sum $_remote_file" 2>/dev/null | cut -d' ' -f1)"
    if [ -z "$remote_sha" ]; then
        ui_warning "Transferred, but remote checksum could not be read — verify manually on $host."
        pause; return 1
    fi
    if [ "$remote_sha" != "$local_sha" ]; then
        ui_error "Checksum MISMATCH — destination file is corrupted, do not restore from it."
        pause; return 1
    fi
    echo ""
    ui_success "Backup sent and verified: $user@$host:$dest_dir/$(basename "$file")"
    pause
    return 0
}

# ─── Menu ───────────────────────────────────────────────────────────────────
extras_advanced_menu() {
    while true; do
        ui_header "Advanced Extras" "HAProxy single-port · database conversion · backup transfer"
        ui_menu_item 1 "HAProxy single-port 443" "panel + subscription + node by SNI"
        ui_menu_item 2 "Convert database type" "SQLite <-> PostgreSQL (pgloader, safety backup)"
        ui_menu_item 3 "Send backup to another server" "scp + checksum verification"
        ui_menu_back
        local opt
        ui_select opt
        case "$opt" in
            1) extras_haproxy_single_port ;;
            2) extras_convert_database ;;
            3) extras_send_backup ;;
            0) return 0 ;;
            *) ui_invalid ;;
        esac
    done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    extras_advanced_menu
fi
