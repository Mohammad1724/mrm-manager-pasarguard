#!/bin/bash
# MRM Manager extras_backup.sh — backup verification/staleness, shareable
# doctor report, port check, multi-destination Telegram alerts.
# Ideas adapted from PGClockTB/PGClockMG feature review (own implementation).

# ─── Shared libraries ────────────────────────────────────────────────────────
MRM_DIR="${MRM_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)}"
[ -r "$MRM_DIR/utils.sh" ] || MRM_DIR="/opt/mrm-manager"
# shellcheck source=/dev/null
declare -f load_panel_config >/dev/null 2>&1 || { [ -r "$MRM_DIR/utils.sh" ] && source "$MRM_DIR/utils.sh"; }
# shellcheck source=/dev/null
declare -f ui_header >/dev/null 2>&1 || { [ -r "$MRM_DIR/ui.sh" ] && source "$MRM_DIR/ui.sh"; }

EXTRAS_BACKUP_DIR="${BACKUP_DIR:-/root/mrm-backups}"
EXTRAS_TG_CONFIG="${TG_CONFIG:-/root/.mrm_telegram}"
EXTRAS_TG_DESTS="${MRM_TG_DESTS:-/opt/mrm-manager/telegram-dests.conf}"
EXTRAS_ALERT_STATE="${MRM_ALERT_STATE:-/opt/mrm-manager/.alert-state}"
EXTRAS_LOG="${MRM_EXTRAS_LOG:-/var/log/mrm-extras.log}"

extras_log() {
    local LEVEL="$1"; shift
    mkdir -p "$(dirname "$EXTRAS_LOG")" 2>/dev/null
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$LEVEL] $*" >> "$EXTRAS_LOG" 2>/dev/null
}

# ─── (4) Backup verification ─────────────────────────────────────────────────
# verify_backup_file <archive>
# Honest result: 0 = healthy, 1 = corrupt/unreadable, 2 = file missing.
verify_backup_file() {
    local FILE="$1"
    if [ -z "$FILE" ] || [ ! -f "$FILE" ]; then
        ui_error "Backup file not found: ${FILE:-<none>}"
        return 2
    fi
    if [ ! -s "$FILE" ]; then
        ui_error "Backup is empty (0 bytes): $FILE"
        extras_log ERROR "verify: empty backup $FILE"
        return 1
    fi
    ui_kv "Archive" "$FILE"
    ui_kv "Size" "$(du -h "$FILE" 2>/dev/null | cut -f1)"
    local OK=1
    case "$FILE" in
        *.tar.gz|*.tgz)
            if gzip -t "$FILE" 2>/dev/null; then
                ui_success "gzip stream intact"
            else
                ui_error "gzip stream CORRUPT"
                OK=0
            fi
            local COUNT TAR_RC
            COUNT="$(tar -tzf "$FILE" 2>/dev/null | grep -c .)"
            TAR_RC=${PIPESTATUS[0]}
            if [ "$TAR_RC" -eq 0 ] && [ "${COUNT:-0}" -gt 0 ]; then
                ui_success "tar listing readable ($COUNT entries)"
            else
                ui_error "tar listing unreadable or empty"
                OK=0
            fi
            ;;
        *.tar)
            if tar -tf "$FILE" >/dev/null 2>&1; then
                ui_success "tar listing readable"
            else
                ui_error "tar listing unreadable"
                OK=0
            fi
            ;;
        *)
            ui_warning "Unknown archive type — cannot verify contents"
            OK=0
            ;;
    esac
    # Sidecar checksum: <file>.sha256 or checksums file next to it
    local SIDE=""
    [ -f "$FILE.sha256" ] && SIDE="$FILE.sha256"
    if [ -n "$SIDE" ]; then
        local EXPECTED ACTUAL
        EXPECTED="$(awk '{print $1; exit}' "$SIDE" 2>/dev/null)"
        ACTUAL="$(sha256sum "$FILE" 2>/dev/null | awk '{print $1}')"
        if [[ "$EXPECTED" =~ ^[0-9a-fA-F]{64}$ ]] && [ "${EXPECTED,,}" = "$ACTUAL" ]; then
            ui_success "SHA256 matches sidecar"
        else
            ui_error "SHA256 MISMATCH (expected ${EXPECTED:-?}, got ${ACTUAL:-?})"
            OK=0
        fi
    else
        ui_note "No .sha256 sidecar — checksum not verified."
    fi
    if [ "$OK" = 1 ]; then
        ui_success "Backup is healthy: $(basename "$FILE")"
        extras_log INFO "verify OK: $FILE"
        return 0
    fi
    ui_error "Backup FAILED verification: $(basename "$FILE")"
    extras_log ERROR "verify FAILED: $FILE"
    return 1
}

# Newest MRM backup archive path (empty if none)
extras_newest_backup() {
    find "$EXTRAS_BACKUP_DIR" -maxdepth 1 -type f -name 'MRM-*.tar.gz' ! -name 'pre_restore_*' \
        -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2- | head -1
}

# backup_staleness_check [threshold_hours=48]
# 0 = fresh enough, 1 = stale or no backup at all (warning printed).
backup_staleness_check() {
    local THRESHOLD_H="${1:-48}"
    if ! [[ "$THRESHOLD_H" =~ ^[0-9]+$ ]]; then
        ui_error "Invalid threshold hours: $THRESHOLD_H"
        return 2
    fi
    local NEWEST
    NEWEST="$(extras_newest_backup)"
    if [ -z "$NEWEST" ]; then
        ui_warning "No backup found in $EXTRAS_BACKUP_DIR — take one now."
        extras_log WARN "staleness: no backup in $EXTRAS_BACKUP_DIR"
        return 1
    fi
    local MTIME NOW AGE_H
    MTIME="$(stat -c %Y "$NEWEST" 2>/dev/null || echo 0)"
    NOW="$(date +%s)"
    if [ "$MTIME" -gt "$NOW" ]; then
        ui_warning "Newest backup timestamp is in the future (clock skew?): $(basename "$NEWEST")"
        return 1
    fi
    AGE_H=$(( (NOW - MTIME) / 3600 ))
    if [ "$AGE_H" -gt "$THRESHOLD_H" ]; then
        ui_warning "Newest backup is ${AGE_H}h old (limit ${THRESHOLD_H}h): $(basename "$NEWEST")"
        extras_log WARN "staleness: newest backup ${AGE_H}h old > ${THRESHOLD_H}h"
        return 1
    fi
    ui_success "Newest backup is ${AGE_H}h old: $(basename "$NEWEST")"
    return 0
}

# ─── (9) Shareable doctor report + port check ────────────────────────────────
# Mask IPv4/IPv6 addresses and domain names so the report is safe to share.
extras_mask() {
    sed -E \
        -e 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/x.x.x.x/g' \
        -e 's/\b([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}\b/xxxx::xxxx/g' \
        -e 's/\b([a-zA-Z0-9-]+\.)+(com|net|org|ir|io|dev|xyz|online|site|top|info|me|cc|pro|cloud|app)\b/***.***/g'
}

# doctor_share_report [output_file]
# Prints (or writes) a masked health summary safe to send to support.
doctor_share_report() {
    local OUT="${1:-}"
    local REPORT
    REPORT="$(
        {
            echo "MRM Manager — health report (masked)"
            echo "Date: $(date '+%Y-%m-%d %H:%M:%S %Z')"
            echo "OS: $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
            echo "Kernel: $(uname -r)  Arch: $(uname -m)"
            echo "Uptime: $(uptime -p 2>/dev/null || uptime)"
            echo "Load: $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
            echo "Memory: $(free -h 2>/dev/null | awk 'NR==2{print $3" / "$2}')"
            echo "Disk /: $(df -h / 2>/dev/null | awk 'NR==2{print $3" / "$2" ("$5")"}')"
            echo "Docker: $(docker --version 2>/dev/null || echo 'not found')"
            echo "Containers:"
            docker ps --format '  {{.Names}}  {{.Image}}  {{.Status}}' 2>/dev/null || echo "  (docker unavailable)"
            echo "Listening ports:"
            ss -tlnp 2>/dev/null | awk 'NR>1{print "  "$4}' | sort -u | head -30
            echo "Newest backup: $(basename "$(extras_newest_backup)" 2>/dev/null || echo none)"
            echo "Panel dir: ${PANEL_DIR:-unknown}"
        } | extras_mask
    )"
    if [ -n "$OUT" ]; then
        if printf '%s\n' "$REPORT" > "$OUT"; then
            ui_success "Masked report written: $OUT"
        else
            ui_error "Could not write report: $OUT"
            return 1
        fi
    else
        printf '%s\n' "$REPORT"
    fi
}

# portcheck <host> <port> [port...]
# TCP connect test with 5s timeout per port. 0 = all open, 1 = some closed.
portcheck() {
    local HOST="$1"; shift
    if [ -z "$HOST" ] || [ "$#" -eq 0 ]; then
        ui_error "Usage: portcheck <host> <port> [port...]"
        return 2
    fi
    if ! [[ "$HOST" =~ ^[A-Za-z0-9._:-]+$ ]]; then
        ui_error "Invalid host: $HOST"
        return 2
    fi
    local ALL_OK=0 PORT
    for PORT in "$@"; do
        if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
            ui_error "Invalid port: $PORT"
            ALL_OK=1
            continue
        fi
        if timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$HOST" "$PORT" 2>/dev/null; then
            ui_success "$HOST:$PORT open"
        else
            ui_error "$HOST:$PORT closed / unreachable"
            ALL_OK=1
        fi
    done
    return "$ALL_OK"
}

# ─── (12) Multi-destination Telegram alerts ──────────────────────────────────
# Destinations file ($EXTRAS_TG_DESTS), one per line:
#   <chat_id> [topic_id]        # topic_id optional (forum groups)
# Token/proxy still come from $EXTRAS_TG_CONFIG (TG_TOKEN/TG_PROXY);
# if the dests file is absent, falls back to the single TG_CHAT.
extras_tg_dests() {
    if [ -f "$EXTRAS_TG_DESTS" ]; then
        grep -vE '^[[:space:]]*(#|$)' "$EXTRAS_TG_DESTS" 2>/dev/null
    elif [ -f "$EXTRAS_TG_CONFIG" ]; then
        grep "^TG_CHAT=" "$EXTRAS_TG_CONFIG" 2>/dev/null | cut -d'=' -f2- | tr -d '"'
    fi
}

# send_telegram_multi <message>
# Sends to every destination. 0 = all delivered, 1 = some/all failed.
send_telegram_multi() {
    local MESSAGE="$1"
    local TK PROXY
    TK="$(grep "^TG_TOKEN=" "$EXTRAS_TG_CONFIG" 2>/dev/null | cut -d'=' -f2- | tr -d '"')"
    PROXY="$(grep "^TG_PROXY=" "$EXTRAS_TG_CONFIG" 2>/dev/null | cut -d'=' -f2- | tr -d '"')"
    if [ -z "$TK" ]; then
        ui_error "Telegram token not configured ($EXTRAS_TG_CONFIG)"
        return 1
    fi
    # match monitor.sh: socks5 with remote DNS resolution
    case "$PROXY" in socks5://*) PROXY="socks5h://${PROXY#socks5://}" ;; esac
    PROXY="${PROXY//\"/}"
    local SENT=0 FAILED=0 CHAT TOPIC RESULT
    while read -r CHAT TOPIC _; do
        [ -z "$CHAT" ] && continue
        if ! [[ "$CHAT" =~ ^-?[0-9]+$ || "$CHAT" =~ ^@[A-Za-z0-9_]+$ ]] || { [ -n "${TOPIC:-}" ] && ! [[ "$TOPIC" =~ ^[0-9]+$ ]]; }; then
            FAILED=$((FAILED + 1))
            extras_log ERROR "telegram: invalid destination skipped: $CHAT ${TOPIC:-}"
            continue
        fi
        local -a ARGS=(--data-urlencode "chat_id=$CHAT" --data-urlencode "text=$MESSAGE")
        [ -n "${TOPIC:-}" ] && ARGS+=(--data-urlencode "message_thread_id=$TOPIC")
        # Token (and proxy, which may carry a password) go via curl config on
        # stdin, never argv where `ps` would show them.
        RESULT="$({ printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TK"
                     [ -n "$PROXY" ] && printf 'proxy = "%s"\n' "$PROXY"
                   } | curl -4 -s -m 30 -K - -X POST "${ARGS[@]}" 2>&1)"
        if echo "$RESULT" | grep -q '"ok":true'; then
            SENT=$((SENT + 1))
        else
            FAILED=$((FAILED + 1))
            extras_log ERROR "telegram send failed chat=$CHAT topic=${TOPIC:-}: $(printf '%s' "$RESULT" | sed "s|$TK|***|g" | head -c 300)"
        fi
    done < <(extras_tg_dests)
    if [ "$SENT" -eq 0 ] && [ "$FAILED" -eq 0 ]; then
        ui_error "No Telegram destinations configured"
        return 1
    fi
    extras_log INFO "telegram multi: sent=$SENT failed=$FAILED"
    [ "$FAILED" -eq 0 ]
}

# alert_state_notify <key> <down|up> <message>
# Anti-repeat: a "down" alert fires once until an "up" (recovered) clears it.
alert_state_notify() {
    local KEY="$1" STATE="$2" MESSAGE="$3"
    mkdir -p "$(dirname "$EXTRAS_ALERT_STATE")" 2>/dev/null
    touch "$EXTRAS_ALERT_STATE" 2>/dev/null
    chmod 600 "$EXTRAS_ALERT_STATE" 2>/dev/null || true
    local SAFE_KEY
    SAFE_KEY="$(printf '%s' "$KEY" | tr -c 'A-Za-z0-9_-' '_')"
    if [ "$STATE" = "down" ]; then
        if grep -qx "$SAFE_KEY" "$EXTRAS_ALERT_STATE" 2>/dev/null; then
            return 0   # already alerted, stay quiet
        fi
        if send_telegram_multi "🔴 $MESSAGE"; then
            echo "$SAFE_KEY" >> "$EXTRAS_ALERT_STATE"
        fi
    elif [ "$STATE" = "up" ]; then
        if grep -qx "$SAFE_KEY" "$EXTRAS_ALERT_STATE" 2>/dev/null; then
            if send_telegram_multi "✅ RECOVERED: $MESSAGE"; then
                local TMP_STATE
                TMP_STATE="$(mktemp "$(dirname "$EXTRAS_ALERT_STATE")/.alert-state.XXXXXX" 2>/dev/null)" || return 1
                grep -vx "$SAFE_KEY" "$EXTRAS_ALERT_STATE" > "$TMP_STATE" 2>/dev/null
                chmod 600 "$TMP_STATE" 2>/dev/null
                mv "$TMP_STATE" "$EXTRAS_ALERT_STATE"
            else
                return 1
            fi
        fi
    else
        ui_error "alert_state_notify: state must be down|up"
        return 2
    fi
}

# ─── Menu ────────────────────────────────────────────────────────────────────
extras_backup_menu() {
    while true; do
        ui_header "Backup Health & Alerts"
        local NEWEST
        NEWEST="$(extras_newest_backup)"
        ui_kv "Backup dir" "$EXTRAS_BACKUP_DIR"
        ui_kv "Newest backup" "${NEWEST:+$(basename "$NEWEST")}"
        [ -z "$NEWEST" ] && ui_kv "Newest backup" "none"
        echo ""
        ui_menu_item 1 "Verify newest backup"
        ui_menu_item 2 "Verify a specific backup file"
        ui_menu_item 3 "Check backup staleness (48h)"
        ui_menu_item 4 "Shareable doctor report (masked)"
        ui_menu_item 5 "Port check (TCP)"
        ui_menu_item 6 "Send test alert to all Telegram destinations"
        ui_menu_back
        local opt
        ui_select opt
        case "$opt" in
            1)
                if [ -n "$NEWEST" ]; then verify_backup_file "$NEWEST"; else ui_error "No backup found."; fi
                ui_pause ;;
            2)
                local path
                ui_ask path "Backup file path"
                verify_backup_file "$path"
                ui_pause ;;
            3) backup_staleness_check 48; ui_pause ;;
            4) doctor_share_report; ui_pause ;;
            5)
                local host ports
                ui_ask host "Host (IP or domain)"
                ui_ask ports "Ports (space separated)" "80 443"
                # shellcheck disable=SC2086
                portcheck "$host" $ports
                ui_pause ;;
            6)
                if send_telegram_multi "🔔 MRM Manager test alert ($(date '+%Y-%m-%d %H:%M'))"; then
                    ui_success "Test alert delivered to all destinations"
                else
                    ui_error "Some destinations failed — see $EXTRAS_LOG"
                fi
                ui_pause ;;
            0) return ;;
            *) ui_invalid ;;
        esac
    done
}

# ─── Entry point ─────────────────────────────────────────────────────────────
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-}" in
        verify)    verify_backup_file "${2:-$(extras_newest_backup)}" ;;
        staleness) backup_staleness_check "${2:-48}" ;;
        report)    doctor_share_report "${2:-}" ;;
        portcheck) shift; portcheck "$@" ;;
        *)         extras_backup_menu ;;
    esac
fi
