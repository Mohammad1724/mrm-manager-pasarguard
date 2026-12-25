#!/bin/bash
# MRM Manager extras_optimize.sh — leveled optimization, DNS/MTU, hardening
# License: GPL-3.0
#
# Features (ideas inspired by PGClockTB, MIT — implementation is our own):
#   • Safe optimization level: BBR+fq (persistent sysctl), time sync
#     (chrony / systemd-timesyncd), unattended security upgrades without
#     reboot, journal + Docker log caps, apt-mark hold on Docker packages
#     so an apt upgrade never restarts containers under connected users.
#   • Balanced level: everything in Safe + Fail2Ban for SSH.
#   • DNS benchmark with dig; best server applied only after confirmation,
#     with a backup of /etc/resolv.conf.
#   • MTU adjustment for one interface, showing the current value first.
#   • Guided hardening: Fail2Ban and UFW one at a time, each behind a
#     warning and a typed YES. UFW always allows the current SSH port(s)
#     before it is enabled.
#
# Safety contract:
#   • Nothing is changed without explicit user confirmation.
#   • Every change is recorded in /opt/mrm-manager/changes.log (one line:
#     timestamp|action|details|backup=<path>) and any replaced file is
#     copied to /opt/mrm-manager/change-backups/ first, so a future Undo
#     can restore it.
#
# Requires: Bash 4.0+, ui.sh/utils.sh (loaded automatically when missing)

# Guard against double-source
[ -n "${_MRM_EXTRAS_OPTIMIZE_LOADED:-}" ] && return 0 2>/dev/null
_MRM_EXTRAS_OPTIMIZE_LOADED=1

# ─── Load shared UI/utils when sourced standalone ───────────────────────────
if ! declare -f ui_header >/dev/null 2>&1; then
    _OPT_UTILS="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/utils.sh"
    [ -r "$_OPT_UTILS" ] || _OPT_UTILS="${MRM_DIR:-/opt/mrm-manager}/utils.sh"
    # shellcheck source=/dev/null
    [ -r "$_OPT_UTILS" ] && source "$_OPT_UTILS"
    unset _OPT_UTILS
fi

# ─── Constants ──────────────────────────────────────────────────────────────
MRM_CHANGES_LOG="${MRM_CHANGES_LOG:-/opt/mrm-manager/changes.log}"
MRM_CHANGE_BACKUP_DIR="${MRM_CHANGE_BACKUP_DIR:-/opt/mrm-manager/change-backups}"
OPT_SYSCTL_BBR="/etc/sysctl.d/99-mrm-bbr.conf"
OPT_UNATTENDED_CONF="/etc/apt/apt.conf.d/52mrm-unattended-upgrades"
OPT_JOURNALD_CONF="/etc/systemd/journald.conf.d/99-mrm-log-cap.conf"
OPT_FAIL2BAN_JAIL="/etc/fail2ban/jail.local"

# ─── Change recording / backups (Undo support) ──────────────────────────────

# _opt_log_change ACTION DETAILS [BACKUP_PATH] [ORIGINAL_PATH]
# Format matches extras_safety.sh Undo: TIME|DESCRIPTION|BACKUP|ORIGINAL
_opt_log_change() {
    local ACTION="$1" DETAILS="$2" BACKUP="${3:-none}" ORIGINAL="${4:-}"
    DETAILS="${DETAILS//|/ }"; DETAILS="${DETAILS//$'\n'/ }"
    mkdir -p "$(dirname "$MRM_CHANGES_LOG")" "$MRM_CHANGE_BACKUP_DIR" 2>/dev/null || return 1
    chmod 700 "$MRM_CHANGE_BACKUP_DIR" 2>/dev/null || true
    printf '%s|%s: %s|%s|%s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$ACTION" "$DETAILS" "$BACKUP" "$ORIGINAL" \
        >> "$MRM_CHANGES_LOG" 2>/dev/null || return 1
    chmod 600 "$MRM_CHANGES_LOG" 2>/dev/null || true
    return 0
}

# _opt_backup_file PATH — copies PATH into the backup dir, prints the copy's
# path; prints "none" when PATH does not exist yet (Undo = delete the new file).
_opt_backup_file() {
    local SRC="$1" DEST
    mkdir -p "$MRM_CHANGE_BACKUP_DIR" 2>/dev/null || { echo "none"; return 1; }
    if [ ! -e "$SRC" ] && [ ! -L "$SRC" ]; then
        echo "none"
        return 0
    fi
    DEST="$MRM_CHANGE_BACKUP_DIR/$(date '+%Y%m%d-%H%M%S')-$(printf '%s' "$SRC" | tr '/' '_')"
    if [ -L "$SRC" ]; then
        # Record the symlink target instead of following it.
        printf 'symlink -> %s\n' "$(readlink "$SRC")" > "$DEST" 2>/dev/null || { echo "none"; return 1; }
    else
        cp -a "$SRC" "$DEST" 2>/dev/null || { echo "none"; return 1; }
    fi
    chmod 600 "$DEST" 2>/dev/null || true
    echo "$DEST"
}

_opt_require_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        ui_error "This needs root — run MRM with sudo."
        return 1
    fi
    return 0
}

# _opt_ssh_ports — current SSH listening port(s), space separated.
_opt_ssh_ports() {
    local PORTS=""
    PORTS="$(ss -tlnpH 2>/dev/null | awk '$0 ~ /sshd/ {n=split($4,a,":"); print a[n]}' | sort -u | tr '\n' ' ')"
    if [ -z "${PORTS// }" ] && command -v sshd >/dev/null 2>&1; then
        PORTS="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -u | tr '\n' ' ')"
    fi
    if [ -z "${PORTS// }" ] && [ -r /etc/ssh/sshd_config ]; then
        PORTS="$(awk 'tolower($1)=="port"{print $2}' /etc/ssh/sshd_config 2>/dev/null | sort -u | tr '\n' ' ')"
    fi
    [ -z "${PORTS// }" ] && PORTS="22"
    echo "${PORTS% }"
}

_opt_apt_install() {
    # _opt_apt_install PKG... — non-interactive install, honest result.
    DEBIAN_FRONTEND=noninteractive timeout 600 apt-get -o DPkg::Lock::Timeout=120 install -y "$@" >/dev/null 2>&1
}

# ─── Safe level pieces ──────────────────────────────────────────────────────

opt_enable_bbr() {
    _opt_require_root || return 1
    local CUR_CC CUR_QDISC BACKUP
    CUR_CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    CUR_QDISC="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
    if [ "$CUR_CC" = "bbr" ] && [ "$CUR_QDISC" = "fq" ]; then
        ui_success "BBR + fq already active"
        return 0
    fi
    if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        modprobe tcp_bbr 2>/dev/null || true
    fi
    if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        ui_error "This kernel has no BBR module — skipped (current: $CUR_CC)"
        return 1
    fi
    BACKUP="$(_opt_backup_file "$OPT_SYSCTL_BBR")" || { ui_error "Backup failed — aborted."; return 1; }
    _opt_log_change "bbr" "prev_cc=$CUR_CC prev_qdisc=$CUR_QDISC file=$OPT_SYSCTL_BBR" "$BACKUP" "$OPT_SYSCTL_BBR" || {
        ui_error "Could not record the change — aborted, nothing changed."
        return 1
    }
    printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > "$OPT_SYSCTL_BBR" || {
        ui_error "Could not write $OPT_SYSCTL_BBR"
        return 1
    }
    if sysctl -p "$OPT_SYSCTL_BBR" >/dev/null 2>&1 \
        && [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" = "bbr" ]; then
        ui_success "BBR + fq enabled (persistent via $OPT_SYSCTL_BBR)"
        return 0
    fi
    if [ "$BACKUP" != "none" ] && [ -f "$BACKUP" ]; then cp -a "$BACKUP" "$OPT_SYSCTL_BBR"; else rm -f "$OPT_SYSCTL_BBR"; fi
    ui_error "BBR did not take effect — persistent file reverted."
    return 1
}

opt_time_sync() {
    _opt_require_root || return 1
    if command -v chronyc >/dev/null 2>&1 && systemctl list-unit-files chrony.service >/dev/null 2>&1; then
        _opt_log_change "timesync" "enable chrony" "none" || return 1
        if systemctl enable --now chrony >/dev/null 2>&1; then
            ui_success "Time sync: chrony enabled"
            return 0
        fi
        ui_error "Could not enable chrony"
        return 1
    fi
    if command -v timedatectl >/dev/null 2>&1; then
        _opt_log_change "timesync" "timedatectl set-ntp true (systemd-timesyncd)" "none" || return 1
        if timedatectl set-ntp true >/dev/null 2>&1; then
            ui_success "Time sync: systemd-timesyncd enabled (NTP on)"
            return 0
        fi
        ui_warning "timedatectl could not enable NTP — trying chrony"
    fi
    if ! command -v chronyc >/dev/null 2>&1; then
        ui_note "Installing chrony for time sync…"
        _opt_log_change "timesync" "apt install chrony + enable" "none" || return 1
        if _opt_apt_install chrony && systemctl enable --now chrony >/dev/null 2>&1; then
            ui_success "Time sync: chrony installed and enabled"
            return 0
        fi
    fi
    ui_error "Time sync could not be enabled"
    return 1
}

opt_unattended_upgrades() {
    _opt_require_root || return 1
    local BACKUP
    if ! dpkg -s unattended-upgrades >/dev/null 2>&1; then
        ui_note "Installing unattended-upgrades…"
        _opt_log_change "unattended-upgrades" "apt install unattended-upgrades" "none" || return 1
        _opt_apt_install unattended-upgrades || {
            ui_error "Could not install unattended-upgrades"
            return 1
        }
    fi
    BACKUP="$(_opt_backup_file "$OPT_UNATTENDED_CONF")" || { ui_error "Backup failed — aborted."; return 1; }
    _opt_log_change "unattended-upgrades" "security updates on, automatic reboot OFF, file=$OPT_UNATTENDED_CONF" "$BACKUP" "$OPT_UNATTENDED_CONF" || return 1
    cat > "$OPT_UNATTENDED_CONF" <<'EOF'
// Managed by MRM Manager: security updates only, never reboot on its own.
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
    if [ $? -ne 0 ] || ! apt-config dump 2>/dev/null | grep -q 'APT::Periodic::Unattended-Upgrade "1"'; then
        ui_error "Could not write/verify $OPT_UNATTENDED_CONF"
        return 1
    fi
    systemctl enable --now apt-daily-upgrade.timer >/dev/null 2>&1 || true
    ui_success "Automatic security updates on (no automatic reboot)"
    return 0
}

opt_log_caps() {
    _opt_require_root || return 1
    local BACKUP RC=0
    # Journal: vacuum now + persistent cap.
    mkdir -p "$(dirname "$OPT_JOURNALD_CONF")" 2>/dev/null
    BACKUP="$(_opt_backup_file "$OPT_JOURNALD_CONF")" || { ui_error "Backup failed — aborted."; return 1; }
    _opt_log_change "log-caps" "journal cap 200M/14d file=$OPT_JOURNALD_CONF" "$BACKUP" "$OPT_JOURNALD_CONF" || return 1
    if printf '[Journal]\nSystemMaxUse=200M\nMaxRetentionSec=14day\n' > "$OPT_JOURNALD_CONF"; then
        systemctl restart systemd-journald >/dev/null 2>&1 || true
        journalctl --vacuum-size=200M --vacuum-time=14d >/dev/null 2>&1 || true
        ui_success "Journal logs capped at 200M / 14 days"
    else
        ui_error "Could not write $OPT_JOURNALD_CONF"
        RC=1
    fi

    # Docker: cap container log rotation in daemon.json. Docker is NOT
    # restarted here — that would disconnect every user; the cap applies
    # on the next Docker restart.
    if command -v docker >/dev/null 2>&1; then
        local DAEMON_JSON="/etc/docker/daemon.json"
        BACKUP="$(_opt_backup_file "$DAEMON_JSON")" || { ui_error "Backup failed — aborted."; return 1; }
        if [ -s "$DAEMON_JSON" ] && ! grep -q '"log-driver"' "$DAEMON_JSON"; then
            if command -v python3 >/dev/null 2>&1; then
                _opt_log_change "log-caps" "docker log rotation 10m x3 file=$DAEMON_JSON" "$BACKUP" "$DAEMON_JSON" || return 1
                if python3 - "$DAEMON_JSON" <<'PY'
import json, sys
path = sys.argv[1]
with open(path) as f:
    cfg = json.load(f)
cfg["log-driver"] = "json-file"
cfg.setdefault("log-opts", {}).update({"max-size": "10m", "max-file": "3"})
import os, tempfile
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".")
with os.fdopen(fd, "w") as f:
    json.dump(cfg, f, indent=2)
os.replace(tmp, path)
PY
                then
                    ui_success "Docker container logs capped at 10m x3 (applies on next Docker restart)"
                else
                    ui_warning "Could not update $DAEMON_JSON — left untouched"
                    RC=1
                fi
            else
                ui_warning "$DAEMON_JSON exists and python3 is missing — Docker log cap skipped"
            fi
        elif [ ! -s "$DAEMON_JSON" ]; then
            mkdir -p /etc/docker 2>/dev/null
            _opt_log_change "log-caps" "docker log rotation 10m x3 file=$DAEMON_JSON" "$BACKUP" "$DAEMON_JSON" || return 1
            printf '{\n  "log-driver": "json-file",\n  "log-opts": { "max-size": "10m", "max-file": "3" }\n}\n' > "$DAEMON_JSON" \
                && ui_success "Docker container logs capped at 10m x3 (applies on next Docker restart)" \
                || RC=1
        else
            ui_success "Docker log rotation already configured"
        fi
    fi
    return $RC
}

opt_hold_docker() {
    _opt_require_root || return 1
    local PKG HELD="" PREV
    PREV="$(apt-mark showhold 2>/dev/null | tr '\n' ' ')"
    for PKG in docker-ce docker-ce-cli containerd.io docker-buildx-plugin \
               docker-compose-plugin docker.io docker-compose-v2; do
        if dpkg -s "$PKG" >/dev/null 2>&1; then
            HELD="$HELD $PKG"
        fi
    done
    if [ -z "${HELD// }" ]; then
        ui_note "No Docker packages installed via apt — nothing to hold."
        return 0
    fi
    _opt_log_change "docker-hold" "apt-mark hold$HELD prev_hold=[$PREV]" "none" || return 1
    # shellcheck disable=SC2086
    if apt-mark hold $HELD >/dev/null 2>&1; then
        ui_success "Docker packages held:$HELD (apt upgrade will not restart containers)"
        return 0
    fi
    ui_error "apt-mark hold failed"
    return 1
}

# ─── Hardening pieces (each: warning + typed YES) ───────────────────────────

opt_fail2ban() {
    _opt_require_root || return 1
    local PORTS BACKUP
    PORTS="$(_opt_ssh_ports)"
    ui_warning "Fail2Ban will ban IPs after 5 failed SSH logins for 1 hour."
    ui_note "SSH port(s) protected: $PORTS. Make sure your own IP is not failing logins."
    if ! ui_confirm_word "YES" "Install/enable Fail2Ban for SSH?"; then
        ui_cancelled
        return 1
    fi
    if ! command -v fail2ban-client >/dev/null 2>&1; then
        ui_note "Installing fail2ban…"
        _opt_log_change "fail2ban" "apt install fail2ban" "none" || return 1
        _opt_apt_install fail2ban || { ui_error "Could not install fail2ban"; return 1; }
    fi
    BACKUP="$(_opt_backup_file "$OPT_FAIL2BAN_JAIL")" || { ui_error "Backup failed — aborted."; return 1; }
    _opt_log_change "fail2ban" "sshd jail ports=$PORTS maxretry=5 bantime=1h file=$OPT_FAIL2BAN_JAIL" "$BACKUP" "$OPT_FAIL2BAN_JAIL" || return 1
    local CLIENT_IP="${SSH_CONNECTION%% *}"
    cat > "$OPT_FAIL2BAN_JAIL" <<EOF
# Managed by MRM Manager
[sshd]
enabled = true
ignoreip = 127.0.0.1/8 ::1 ${CLIENT_IP}
port = ${PORTS// /,}
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
    if systemctl enable fail2ban >/dev/null 2>&1 \
        && systemctl restart fail2ban >/dev/null 2>&1 \
        && fail2ban-client status sshd >/dev/null 2>&1; then
        ui_success "Fail2Ban active for SSH (5 tries → 1h ban)"
        return 0
    fi
    ui_error "Fail2Ban did not start — check: systemctl status fail2ban"
    return 1
}

opt_ufw() {
    _opt_require_root || return 1
    local PORTS P LISTENING PREV_STATUS
    PORTS="$(_opt_ssh_ports)"
    ui_warning "UFW will deny all incoming traffic except what is allowed below."
    ui_note "SSH port(s) $PORTS are allowed FIRST, before UFW is enabled."
    LISTENING="$(ss -tulnH 2>/dev/null | awk '$5 !~ /^127\./ && $5 !~ /^\[::1\]/ {proto=($1=="udp"?"udp":"tcp"); n=split($5,a,":"); print a[n]"/"proto}' | sort -u | tr '\n' ' ')"
    [ -n "${LISTENING// }" ] && ui_note "Currently listening public ports: $LISTENING"
    if ! ui_confirm_word "YES" "Enable UFW firewall?"; then
        ui_cancelled
        return 1
    fi
    if ! command -v ufw >/dev/null 2>&1; then
        ui_note "Installing ufw…"
        _opt_log_change "ufw" "apt install ufw" "none" || return 1
        _opt_apt_install ufw || { ui_error "Could not install ufw"; return 1; }
    fi
    PREV_STATUS="$(ufw status 2>/dev/null | head -1)"
    _opt_log_change "ufw" "enable, allow ssh ports=$PORTS prev=[$PREV_STATUS]" "none" || return 1
    # SSH first — never enable the firewall before this succeeds.
    for P in $PORTS; do
        if ! ufw allow "$P/tcp" comment 'MRM SSH' >/dev/null 2>&1; then
            ui_error "Could not allow SSH port $P — UFW NOT enabled."
            return 1
        fi
    done
    if [ -n "${LISTENING// }" ] && ui_confirm "Also allow the currently listening ports ($LISTENING)?" y; then
        for P in $LISTENING; do
            case " $PORTS " in *" ${P%/*} "*) [ "${P#*/}" = "tcp" ] && continue ;; esac
            ufw allow "$P" comment 'MRM existing service' >/dev/null 2>&1 || ui_warning "Could not allow $P"
        done
        _opt_log_change "ufw" "also allowed listening ports: $LISTENING" "none" || true
    fi
    ufw default deny incoming >/dev/null 2>&1
    ufw default allow outgoing >/dev/null 2>&1
    if ufw --force enable >/dev/null 2>&1; then
        ui_success "UFW enabled — SSH port(s) $PORTS allowed"
        ufw status numbered 2>/dev/null | while IFS= read -r _l; do ui_note "$_l"; done
        return 0
    fi
    ui_error "UFW could not be enabled"
    return 1
}

# ─── Levels ─────────────────────────────────────────────────────────────────

opt_level_safe() {
    _opt_require_root || return 1
    ui_header "Optimization — Safe level" "No connectivity risk"
    ui_bullet "BBR + fq congestion control (persistent sysctl)"
    ui_bullet "Time synchronization (chrony / systemd-timesyncd)"
    ui_bullet "Automatic security updates, never an automatic reboot"
    ui_bullet "Journal + Docker log caps (Docker is not restarted)"
    ui_bullet "Hold Docker packages so apt upgrade cannot restart containers"
    echo ""
    ui_note "Every change is recorded in $MRM_CHANGES_LOG with a backup for Undo."
    if ! ui_confirm "Apply the Safe level?" n; then
        ui_cancelled
        return 1
    fi
    local FAIL=0
    opt_enable_bbr          || FAIL=$((FAIL + 1))
    opt_time_sync           || FAIL=$((FAIL + 1))
    opt_unattended_upgrades || FAIL=$((FAIL + 1))
    opt_log_caps            || FAIL=$((FAIL + 1))
    opt_hold_docker         || FAIL=$((FAIL + 1))
    echo ""
    if [ "$FAIL" -eq 0 ]; then
        ui_success "Safe level applied"
    else
        ui_warning "Safe level applied with $FAIL failed item(s) — see above"
    fi
    [ "$FAIL" -eq 0 ]
}

opt_level_balanced() {
    _opt_require_root || return 1
    ui_header "Optimization — Balanced level" "Safe level + Fail2Ban"
    ui_note "Runs the Safe level first, then Fail2Ban for SSH (separate YES)."
    if ! ui_confirm "Apply the Balanced level?" n; then
        ui_cancelled
        return 1
    fi
    local RC=0
    opt_level_safe || RC=1
    echo ""
    opt_fail2ban || RC=1
    return $RC
}

# ─── DNS benchmark ──────────────────────────────────────────────────────────

# name|ip pairs — global resolvers plus Iranian ones that often win locally.
OPT_DNS_CANDIDATES=(
    "Cloudflare|1.1.1.1"
    "Cloudflare|1.0.0.1"
    "Google|8.8.8.8"
    "Google|8.8.4.4"
    "Quad9|9.9.9.9"
    "Shecan|178.22.122.100"
    "Shecan|185.51.200.2"
    "Electro|78.157.42.100"
    "Electro|78.157.42.101"
    "Radar|10.202.10.10"
    "Radar|10.202.10.11"
)

# _opt_dns_latency IP — average query time in ms over 3 dig runs, or "fail".
_opt_dns_latency() {
    local IP="$1" I T TOTAL=0 OK=0
    for I in 1 2 3; do
        T="$(dig +time=2 +tries=1 +stats @"$IP" example.com A 2>/dev/null \
             | awk '/Query time:/{print $4}')"
        if [ -n "$T" ]; then
            TOTAL=$((TOTAL + T))
            OK=$((OK + 1))
        fi
    done
    [ "$OK" -eq 0 ] && { echo "fail"; return 1; }
    echo $((TOTAL / OK))
}

opt_dns_benchmark() {
    _opt_require_root || return 1
    if ! command -v dig >/dev/null 2>&1; then
        ui_error "dig is not installed (apt install -y dnsutils)."
        return 1
    fi
    ui_header "DNS benchmark" "3 queries per server, average shown"
    local ENTRY NAME IP MS
    local -a RESULTS=()
    for ENTRY in "${OPT_DNS_CANDIDATES[@]}"; do
        NAME="${ENTRY%%|*}"; IP="${ENTRY##*|}"
        ui_task "Testing $NAME ($IP)"
        MS="$(_opt_dns_latency "$IP")"
        if [ "$MS" = "fail" ]; then
            ui_task_done warn "no answer"
        else
            ui_task_done ok "${MS} ms"
            RESULTS+=("$MS|$NAME|$IP")
        fi
    done
    if [ "${#RESULTS[@]}" -eq 0 ]; then
        ui_error "No DNS server answered — check connectivity first."
        return 1
    fi
    echo ""
    ui_menu_title "Fastest first:"
    local -a SORTED=()
    local LINE N=0
    while IFS= read -r LINE; do SORTED+=("$LINE"); done \
        < <(printf '%s\n' "${RESULTS[@]}" | sort -t'|' -k1 -n)
    for LINE in "${SORTED[@]}"; do
        N=$((N + 1))
        ui_menu_item "$N" "${LINE#*|}" "${LINE%%|*} ms"
        [ "$N" -ge 5 ] && break
    done
    ui_menu_back "Keep current DNS"
    local CHOICE
    ui_select CHOICE
    case "$CHOICE" in
        ''|0) ui_cancelled; return 0 ;;
        *[!0-9]*) ui_invalid; return 1 ;;
    esac
    if [ "$CHOICE" -lt 1 ] || [ "$CHOICE" -gt "${#SORTED[@]}" ] || [ "$CHOICE" -gt 5 ]; then
        ui_invalid
        return 1
    fi
    local PICK="${SORTED[$((CHOICE - 1))]}"
    local PICK_NAME PICK_IP
    PICK_NAME="$(printf '%s' "$PICK" | cut -d'|' -f2)"
    PICK_IP="$(printf '%s' "$PICK" | cut -d'|' -f3)"
    if ! ui_confirm "Use $PICK_NAME ($PICK_IP) as the system DNS?" n; then
        ui_cancelled
        return 0
    fi
    local BACKUP
    BACKUP="$(_opt_backup_file /etc/resolv.conf)" || { ui_error "Backup failed — aborted."; return 1; }
    _opt_log_change "dns" "set nameserver $PICK_IP ($PICK_NAME), was symlink/file backed up" "$BACKUP" "/etc/resolv.conf" || {
        ui_error "Could not record the change — aborted, nothing changed."
        return 1
    }
    if [ -L /etc/resolv.conf ]; then
        ui_warning "/etc/resolv.conf was a symlink (systemd-resolved); replacing it with a plain file."
        ui_note "Undo restores the symlink from the recorded backup."
        rm -f /etc/resolv.conf || { ui_error "Could not replace /etc/resolv.conf"; return 1; }
    fi
    local FALLBACK_IP=""
    for LINE in "${SORTED[@]}"; do
        local CAND_IP; CAND_IP="$(printf '%s' "$LINE" | cut -d'|' -f3)"
        [ "$CAND_IP" != "$PICK_IP" ] && { FALLBACK_IP="$CAND_IP"; break; }
    done
    { printf '# Managed by MRM Manager (DNS benchmark)\nnameserver %s\n' "$PICK_IP"
      [ -n "$FALLBACK_IP" ] && printf 'nameserver %s\n' "$FALLBACK_IP"
    } > /etc/resolv.conf || {
        ui_error "Could not write /etc/resolv.conf"
        return 1
    }
    if dig +time=3 +tries=1 +short example.com A 2>/dev/null | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
        ui_success "DNS set to $PICK_NAME ($PICK_IP) and verified"
    else
        ui_warning "DNS written, but a test query failed — check connectivity; backup: $BACKUP"
    fi
    return 0
}

# ─── MTU ────────────────────────────────────────────────────────────────────

opt_mtu() {
    _opt_require_root || return 1
    if ! command -v ip >/dev/null 2>&1; then
        ui_error "iproute2 is not installed (apt install -y iproute2)."
        return 1
    fi
    ui_header "Interface MTU" "Lower MTU can fix stalls on filtered paths"
    local DEFAULT_IFACE IFACE CUR NEW
    DEFAULT_IFACE="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
    ip -o link show 2>/dev/null | awk -F': ' '$2!="lo"{print $2}' | while IFS= read -r _i; do
        ui_kv "$_i" "MTU $(cat "/sys/class/net/$_i/mtu" 2>/dev/null || echo '?')"
    done
    echo ""
    ui_ask IFACE "Interface" "$DEFAULT_IFACE"
    if ! [[ "$IFACE" =~ ^[A-Za-z0-9_.-]+$ ]] || [ ! -d "/sys/class/net/$IFACE" ]; then
        ui_error "Unknown interface: $IFACE"
        return 1
    fi
    CUR="$(cat "/sys/class/net/$IFACE/mtu" 2>/dev/null || echo unknown)"
    ui_kv "Current MTU" "$CUR" "$IFACE"
    ui_ask NEW "New MTU (common safe value: 1400)" "1400"
    if ! [[ "$NEW" =~ ^[0-9]+$ ]] || [ "$NEW" -lt 576 ] || [ "$NEW" -gt 9000 ]; then
        ui_error "Invalid MTU — enter a number from 576 to 9000."
        return 1
    fi
    if [ "$NEW" = "$CUR" ]; then
        ui_note "MTU is already $CUR — nothing to change."
        return 0
    fi
    ui_warning "Changing MTU on $IFACE ($CUR → $NEW) can briefly disturb connections."
    if ! ui_confirm_word "YES" "Set MTU of $IFACE to $NEW?"; then
        ui_cancelled
        return 1
    fi
    _opt_log_change "mtu" "iface=$IFACE prev_mtu=$CUR new_mtu=$NEW" "none" || return 1
    if ip link set dev "$IFACE" mtu "$NEW" 2>/dev/null; then
        local GW; GW="$(ip route show default dev "$IFACE" 2>/dev/null | awk '{print $3; exit}')"
        if [ -n "$GW" ] && ! ping -c 2 -W 2 -I "$IFACE" "$GW" >/dev/null 2>&1; then
            ip link set dev "$IFACE" mtu "$CUR" 2>/dev/null
            ui_error "Gateway $GW unreachable after MTU change — reverted to $CUR."
            return 1
        fi
        ui_success "$IFACE MTU is now $(cat "/sys/class/net/$IFACE/mtu" 2>/dev/null)"
        ui_note "This lasts until reboot; make it permanent in netplan if it helps."
        return 0
    fi
    ui_error "Could not set MTU on $IFACE"
    return 1
}

# ─── Status + menu ──────────────────────────────────────────────────────────

opt_status() {
    local CC SYNC F2B UFW_STATE DNS1
    CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    if systemctl is-active chrony >/dev/null 2>&1; then SYNC="chrony"
    elif [ "$(timedatectl show -p NTP --value 2>/dev/null)" = "yes" ]; then SYNC="systemd-timesyncd"
    else SYNC="off"; fi
    systemctl is-active fail2ban >/dev/null 2>&1 && F2B="on" || F2B="off"
    UFW_STATE="$(ufw status 2>/dev/null | awk '/^Status:/{print $2}')"
    DNS1="$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null)"
    ui_kv "Congestion" "$CC"
    ui_kv "Time sync" "$SYNC"
    ui_kv "Fail2Ban" "$F2B"
    ui_kv "UFW" "${UFW_STATE:-not installed}"
    ui_kv "DNS" "${DNS1:-unknown}"
}

extras_optimize_menu() {
    local OPT
    while true; do
        ui_header "Optimization & Hardening" "Every change needs your confirmation"
        opt_status
        echo ""
        ui_menu_item 1 "Safe optimization" "BBR, time sync, security updates, log caps"
        ui_menu_item 2 "Balanced optimization" "Safe + Fail2Ban for SSH"
        ui_menu_item 3 "DNS benchmark" "test resolvers, apply the fastest"
        ui_menu_item 4 "Set interface MTU" "shows current value first"
        ui_menu_title "Hardening (one at a time, typed YES)"
        ui_menu_item 5 "Fail2Ban for SSH" "5 failed logins → 1h ban"
        ui_menu_item 6 "UFW firewall" "SSH port allowed first"
        ui_menu_back
        ui_select OPT
        case "$OPT" in
            1) opt_level_safe; pause ;;
            2) opt_level_balanced; pause ;;
            3) opt_dns_benchmark; pause ;;
            4) opt_mtu; pause ;;
            5) opt_fail2ban; pause ;;
            6) opt_ufw; pause ;;
            0) return 0 ;;
            *) ui_invalid ;;
        esac
    done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    extras_optimize_menu
fi
