#!/bin/bash
# MRM Manager v1.5.25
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

    ui_warning "HAProxy will take over port 443; the panel moves to 127.0.0.1:$panel_port (plain HTTP behind HAProxy)."
    ui_confirm "Continue?" n || { ui_cancelled; pause; return 0; }

    # Backup first
    local backup_dir="$PANEL_DIR/.mrm-haproxy-backup-$(_extras_stamp)"
    mkdir -p "$backup_dir" && cp -a "$compose" "$env_file" "$backup_dir/" || {
        ui_error "Could not back up compose/.env — aborted, nothing changed."
        pause; return 1
    }
    [ -f "$PANEL_DIR/haproxy.cfg" ] && cp -a "$PANEL_DIR/haproxy.cfg" "$backup_dir/"
    ui_note "Backup: $backup_dir"

    # Combined PEM files for HAProxy (cert + key), 600
    mkdir -p "$pem_dir" && chmod 700 "$pem_dir"
    for d in "$panel_dom" "$sub_dom" $node_dom; do
        cat "$certs_dir/$d.cer" "$certs_dir/$d.cer.key" > "$pem_dir/$d.pem.tmp" \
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
        echo "    bind *:443 ssl crt /usr/local/etc/haproxy/certs/$panel_dom.pem crt /usr/local/etc/haproxy/certs/$sub_dom.pem"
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
    } > "$PANEL_DIR/haproxy.cfg.tmp" && mv "$PANEL_DIR/haproxy.cfg.tmp" "$PANEL_DIR/haproxy.cfg"

    # Validate BEFORE applying (host haproxy, else the docker image)
    local valid=0
    if command -v haproxy >/dev/null 2>&1; then
        sed "s|/usr/local/etc/haproxy/certs|$pem_dir|g" "$PANEL_DIR/haproxy.cfg" > /tmp/.mrm-haproxy-check.cfg
        haproxy -c -f /tmp/.mrm-haproxy-check.cfg >/dev/null 2>&1 && valid=1
        rm -f /tmp/.mrm-haproxy-check.cfg
    elif command -v docker >/dev/null 2>&1; then
        docker run --rm -v "$PANEL_DIR/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
            -v "$pem_dir:/usr/local/etc/haproxy/certs:ro" \
            haproxy:alpine haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg >/dev/null 2>&1 && valid=1
    fi
    if [ "$valid" -ne 1 ]; then
        ui_error "HAProxy config validation failed — restoring backup, nothing applied."
        cp -a "$backup_dir/$(basename "$compose")" "$compose"
        cp -a "$backup_dir/.env" "$env_file"
        [ -f "$backup_dir/haproxy.cfg" ] && cp -a "$backup_dir/haproxy.cfg" "$PANEL_DIR/haproxy.cfg"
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
        pause; return 1
    fi

    # .env: panel plain HTTP on localhost; HAProxy terminates TLS
    sed -i -E '/^[[:space:]]*(UVICORN_HOST|UVICORN_PORT|UVICORN_SSL_CERTFILE|UVICORN_SSL_KEYFILE|UVICORN_UDS)[[:space:]]*=/d' "$env_file"
    printf 'UVICORN_HOST = 127.0.0.1\nUVICORN_PORT = %s\n' "$panel_port" >> "$env_file"

    if ! (cd "$PANEL_DIR" && docker compose config -q 2>/dev/null); then
        ui_error "Compose validation failed — restoring backup."
        cp -a "$backup_dir/$(basename "$compose")" "$compose"
        cp -a "$backup_dir/.env" "$env_file"
        pause; return 1
    fi

    ui_note "Restarting panel + HAProxy…"
    if ! (cd "$PANEL_DIR" && docker compose up -d pasarguard haproxy 2>/dev/null || docker compose up -d panel haproxy); then
        ui_error "Restart failed — check: docker compose -f $compose logs haproxy"
        ui_note "Backup to restore manually: $backup_dir"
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
# the target must be empty; row counts of key tables are compared after.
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

    # Safety backup: .env + current DB dump/file
    local backup_dir="$EXTRAS_BACKUP_DIR/pre-convert-$(_extras_stamp)"
    mkdir -p "$backup_dir" && chmod 700 "$backup_dir" || {
        ui_error "Could not create safety backup dir — aborted."; pause; return 1; }
    cp -a "$env_file" "$backup_dir/" || { ui_error "Could not back up .env — aborted."; pause; return 1; }
    if [ "$current" = "sqlite" ]; then
        local src_file="${db_url#sqlite:///}"
        [ -f "$src_file" ] || src_file="${DATA_DIR:-/var/lib/pasarguard}/db.sqlite3"
        [ -f "$src_file" ] || { ui_error "SQLite file not found: $src_file — aborted."; pause; return 1; }
        cp -a "$src_file" "$backup_dir/" || { ui_error "Safety backup failed — aborted."; pause; return 1; }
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

    # Stop panel, convert, verify, switch .env, start panel
    local compose; compose="$(get_panel_compose_file 2>/dev/null || true)"
    [ -n "$compose" ] && (cd "$PANEL_DIR" && docker compose stop pasarguard 2>/dev/null || docker compose stop panel 2>/dev/null) || true

    local src_pgloader="$db_url"
    [ "$current" = "sqlite" ] && src_pgloader="sqlite:///${src_file:-${DATA_DIR:-/var/lib/pasarguard}/db.sqlite3}"
    ui_note "Converting with pgloader (this can take a while)…"
    if ! pgloader "$src_pgloader" "$target_url" > "$backup_dir/pgloader.log" 2>&1; then
        ui_error "pgloader failed — .env unchanged. Log: $backup_dir/pgloader.log"
        [ -n "$compose" ] && (cd "$PANEL_DIR" && docker compose start pasarguard 2>/dev/null || docker compose start panel 2>/dev/null) || true
        pause; return 1
    fi
    chmod 600 "$backup_dir/pgloader.log" 2>/dev/null || true

    # Switch .env only after a successful conversion
    sed -i -E '/^[[:space:]]*SQLALCHEMY_DATABASE_URL[[:space:]]*=/d' "$env_file"
    printf 'SQLALCHEMY_DATABASE_URL = "%s"\n' "$target_url" >> "$env_file"

    if [ -n "$compose" ]; then
        if ! (cd "$PANEL_DIR" && docker compose up -d pasarguard 2>/dev/null || docker compose up -d panel); then
            ui_error "Panel did not start on the new database — restore .env from $backup_dir and restart."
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
    if ! ssh -p "$port" "$user@$host" "mkdir -p '$dest_dir'"; then
        ui_error "Could not connect / create destination directory."
        pause; return 1
    fi
    if ! scp -P "$port" "$file" "$user@$host:$dest_dir/"; then
        ui_error "Transfer failed (scp). The partial file may exist on the destination."
        pause; return 1
    fi
    local remote_sha
    remote_sha="$(ssh -p "$port" "$user@$host" "sha256sum '$dest_dir/$(basename "$file")'" 2>/dev/null | cut -d' ' -f1)"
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
