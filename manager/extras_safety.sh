#!/bin/bash
# MRM Manager extras_safety.sh — timed rollback + undo of MRM changes
#
# 1) Timed rollback (verify-or-revert for risky network/SSH/firewall edits):
#      arm_timed_rollback /etc/ssh/sshd_config /etc/ufw/user.rules
#      ...apply the risky change, restart the service, test a NEW login...
#      confirm_timed_rollback        # change is good — cancel the timer
#    If confirm_timed_rollback is not called within 120 seconds (default),
#    a background timer (systemd-run, falling back to nohup+sleep) restores
#    the backed-up files and restarts the affected service by itself. This
#    is the safety net against locking yourself out of the server: even if
#    the SSH session dies, the rollback still happens.
#    Options: --seconds N (default 120), --service NAME (repeatable;
#    ssh/ufw/iptables/netplan are also inferred from the file paths).
#    On confirm, the backups are kept as undo points (see below).
#
# 2) Undo MRM changes:
#    Every reversible change MRM makes can be recorded in changes.log:
#        /opt/mrm-manager/changes.log
#        one line per change:  TIME|DESCRIPTION|BACKUP_PATH|ORIGINAL_PATH
#        e.g. 2026-12-25 13:20:00|SSH port change|/opt/mrm-manager/undo/…/0|/etc/ssh/sshd_config
#    TIME is "YYYY-MM-DD HH:MM:SS", DESCRIPTION must not contain '|' or a
#    newline, both paths are absolute. Modules record a change with:
#        mrm_record_change "description" "$backup_path" "$original_path"
#    extras_safety_menu lists the log and restores one entry or all of
#    them (newest first), always after confirmation. Before restoring, the
#    current file is itself backed up and recorded, so an undo is undoable.
#
# State lives under /opt/mrm-manager (override: MRM_SAFETY_STATE_DIR,
# MRM_CHANGES_LOG — mainly for tests).

# ─── Shared libraries ────────────────────────────────────────────────────────
_MRM_EXTRAS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
[ -r "$_MRM_EXTRAS_DIR/utils.sh" ] || _MRM_EXTRAS_DIR="/opt/mrm-manager"
# shellcheck source=/dev/null
if [ -f "$_MRM_EXTRAS_DIR/utils.sh" ]; then source "$_MRM_EXTRAS_DIR/utils.sh"; fi
# shellcheck source=/dev/null
if ! declare -f ui_header >/dev/null 2>&1 && [ -f "$_MRM_EXTRAS_DIR/ui.sh" ]; then source "$_MRM_EXTRAS_DIR/ui.sh"; fi
unset _MRM_EXTRAS_DIR

MRM_SAFETY_STATE_DIR="${MRM_SAFETY_STATE_DIR:-/opt/mrm-manager}"
MRM_CHANGES_LOG="${MRM_CHANGES_LOG:-/opt/mrm-manager/changes.log}"
_EXTRAS_ROLLBACK_DIR="$MRM_SAFETY_STATE_DIR/timed-rollback"
_EXTRAS_UNDO_DIR="$MRM_SAFETY_STATE_DIR/undo"
_EXTRAS_DEFAULT_SECONDS=120

# ─── Small helpers ───────────────────────────────────────────────────────────

# Absolute, sane path: no '/', no '..', no characters that would break the
# manifest / changes.log formats, and never MRM's own state directory.
_extras_safe_path() {
    local p="$1"
    case "$p" in
        /*) ;;
        *) return 1 ;;
    esac
    case "$p" in
        /|"$MRM_SAFETY_STATE_DIR"|"$MRM_SAFETY_STATE_DIR"/*) return 1 ;;
        *"/../"*|*"/.."|*"/./"*|*"/."|*/|*"|"*|*$'\t'*|*$'\n'*) return 1 ;;
    esac
    return 0
}

# Which service must restart after this path is restored? (empty = none known)
_extras_service_for_path() {
    case "$1" in
        /etc/ssh/*|*/sshd_config|*/sshd_config.d/*) echo "ssh" ;;
        /etc/ufw/*|*/ufw/*)                        echo "ufw" ;;
        /etc/iptables/*|*/iptables/*|*rules.v4|*rules.v6) echo "iptables" ;;
        /etc/netplan/*|*/netplan/*)                echo "netplan" ;;
        *) echo "" ;;
    esac
}

# Restart one inferred/named service; best effort, honest result.
_extras_restart_service() {
    case "$1" in
        ssh)
            # Never restart sshd into a config it rejects.
            if command -v sshd >/dev/null 2>&1 && ! sshd -t 2>/dev/null; then
                ui_error "sshd config test failed — sshd left running as-is."
                return 1
            fi
            systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
            ;;
        ufw)
            if command -v ufw >/dev/null 2>&1; then ufw reload >/dev/null 2>&1
            else systemctl restart ufw 2>/dev/null; fi
            ;;
        iptables)
            if command -v netfilter-persistent >/dev/null 2>&1; then
                netfilter-persistent reload >/dev/null 2>&1
            elif [ -r /etc/iptables/rules.v4 ] && command -v iptables-restore >/dev/null 2>&1; then
                iptables-restore < /etc/iptables/rules.v4
            else
                return 1
            fi
            ;;
        netplan)
            command -v netplan >/dev/null 2>&1 && netplan apply >/dev/null 2>&1
            ;;
        *)
            # Generic systemd unit name (validated by the caller).
            systemctl restart "$1" 2>/dev/null
            ;;
    esac
}

# Restore BACKUP over ORIGINAL (file, directory or symlink). The current
# original is moved aside first and put back if the copy fails, so a failed
# restore never leaves the path missing.
_extras_restore_path() {
    local backup="$1" original="$2" tmpdir asidedir=""
    [ -e "$backup" ] || [ -L "$backup" ] || return 1
    [ "$backup" = "$original" ] && return 1
    mkdir -p "$(dirname "$original")" || return 1
    # mktemp dirs (not predictable names): a pre-planted symlink at a guessed
    # path must not redirect the copy.
    tmpdir="$(mktemp -d "$(dirname "$original")/.mrm-restore.XXXXXX")" || return 1
    if ! cp -a "$backup" "$tmpdir/item"; then
        rm -rf "$tmpdir"; return 1
    fi
    if [ -e "$original" ] || [ -L "$original" ]; then
        asidedir="$(mktemp -d "$(dirname "$original")/.mrm-aside.XXXXXX")" || { rm -rf "$tmpdir"; return 1; }
        if ! mv "$original" "$asidedir/item"; then
            rm -rf "$tmpdir" "$asidedir"; return 1
        fi
    fi
    if mv "$tmpdir/item" "$original"; then
        rm -rf "$tmpdir"
        [ -n "$asidedir" ] && rm -rf "$asidedir"
        return 0
    fi
    [ -n "$asidedir" ] && mv "$asidedir/item" "$original" 2>/dev/null
    rm -rf "$tmpdir" "$asidedir"
    return 1
}

# ─── changes.log ─────────────────────────────────────────────────────────────

# Serialize arm/confirm and changes.log read-modify-write against each
# other; without this, concurrent arms mix backups and a concurrent
# append is lost when remove rewrites the log.
_extras_with_lock() {
    mkdir -p "$MRM_SAFETY_STATE_DIR" 2>/dev/null || { "$@"; return $?; }
    local fd rc
    exec {fd}>"$MRM_SAFETY_STATE_DIR/.extras-safety.lock" || { "$@"; return $?; }
    if command -v flock >/dev/null 2>&1; then flock "$fd" || true; fi
    # Long-lived children (the rollback timer) must close this fd or they
    # keep the lock held and confirm deadlocks until the timer fires.
    _EXTRAS_LOCK_FD="$fd" "$@"; rc=$?
    exec {fd}>&-
    return "$rc"
}

# mrm_record_change "description" BACKUP_PATH ORIGINAL_PATH
mrm_record_change() { _extras_with_lock _extras_record_change "$@"; }
_extras_record_change() {
    local desc="$1" backup="$2" original="$3"
    # The backup itself lives under MRM's state dir by design; only the
    # original must pass the full safety check.
    case "$backup" in /*) ;; *) return 1 ;; esac
    case "$backup" in *"|"*|*$'\n'*) return 1 ;; esac
    _extras_safe_path "$original" || return 1
    desc="${desc//|//}"
    desc="${desc//$'\n'/ }"
    mkdir -p "$(dirname "$MRM_CHANGES_LOG")" || return 1
    printf '%s|%s|%s|%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$desc" "$backup" "$original" \
        >> "$MRM_CHANGES_LOG" || return 1
    chmod 600 "$MRM_CHANGES_LOG" 2>/dev/null || true
    return 0
}

# Load changes.log into _EXTRAS_CH_{TIME,DESC,BACKUP,ORIGINAL,LINE} arrays.
# Malformed lines are skipped, never guessed at.
_extras_load_changes() {
    _EXTRAS_CH_TIME=(); _EXTRAS_CH_DESC=(); _EXTRAS_CH_BACKUP=()
    _EXTRAS_CH_ORIGINAL=(); _EXTRAS_CH_LINE=()
    [ -r "$MRM_CHANGES_LOG" ] || return 0
    local line rest time desc backup original
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in *"|"*"|"*"|"*) ;; *) continue ;; esac
        original="${line##*|}"; rest="${line%|*}"
        backup="${rest##*|}";   rest="${rest%|*}"
        time="${rest%%|*}";     desc="${rest#*|}"
        case "$original" in
            backup=*)
                # extras_optimize.sh format: TIME|ACTION|DETAILS|backup=PATH
                # with the original as file=PATH inside DETAILS. Entries
                # without a backup (backup=none) are not undoable: skip.
                # Here $backup holds DETAILS and $desc holds the action.
                local opt_backup="${original#backup=}" opt_original="" details="$backup"
                case " $details " in *" file="*) opt_original="${details##* file=}"; opt_original="${opt_original%% *}" ;; esac
                [ -n "$opt_original" ] && [ "$opt_backup" != "none" ] || continue
                backup="$opt_backup"; original="$opt_original"
                ;;
        esac
        [ -n "$time" ] && [ -n "$backup" ] && [ -n "$original" ] || continue
        _EXTRAS_CH_TIME+=("$time");   _EXTRAS_CH_DESC+=("$desc")
        _EXTRAS_CH_BACKUP+=("$backup"); _EXTRAS_CH_ORIGINAL+=("$original")
        _EXTRAS_CH_LINE+=("$line")
    done < "$MRM_CHANGES_LOG"
    return 0
}

# Remove the first occurrence of each given exact line from changes.log.
_extras_remove_change_lines() { _extras_with_lock _extras_remove_change_lines_locked "$@"; }
_extras_remove_change_lines_locked() {
    [ "$#" -gt 0 ] || return 0
    [ -r "$MRM_CHANGES_LOG" ] || return 0
    local -a drop=("$@")
    local line i skip tmp
    tmp="$(mktemp "$(dirname "$MRM_CHANGES_LOG")/.changes.XXXXXX")" || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        skip=0
        for i in "${!drop[@]}"; do
            if [ "$line" = "${drop[$i]}" ]; then
                unset 'drop[i]'
                skip=1
                break
            fi
        done
        [ "$skip" -eq 1 ] || printf '%s\n' "$line" >> "$tmp"
    done < "$MRM_CHANGES_LOG"
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$MRM_CHANGES_LOG"
}

# Restore change entry INDEX (0-based, arrays from _extras_load_changes).
# Current file is backed up + recorded first, so the undo can be undone.
_extras_undo_one() {
    local idx="$1"
    local backup="${_EXTRAS_CH_BACKUP[$idx]}" original="${_EXTRAS_CH_ORIGINAL[$idx]}"
    local desc="${_EXTRAS_CH_DESC[$idx]}" svc
    if ! _extras_safe_path "$original"; then
        ui_error "Refusing unsafe path in changes.log: $original"
        return 1
    fi
    if [ ! -e "$backup" ] && [ ! -L "$backup" ]; then
        ui_error "Backup no longer exists: $backup"
        return 1
    fi
    if [ -e "$original" ] || [ -L "$original" ]; then
        # Unique even for two undos of the same entry within one second:
        # cp -a into an existing dir would nest and corrupt the record.
        local pre="$_EXTRAS_UNDO_DIR/pre-undo-$(date +%Y%m%d-%H%M%S)-$$-$idx-$RANDOM$RANDOM"
        mkdir -p "$_EXTRAS_UNDO_DIR" && chmod 700 "$_EXTRAS_UNDO_DIR" 2>/dev/null
        if cp -a "$original" "$pre"; then
            mrm_record_change "Before undo: $desc" "$pre" "$original" || true
        else
            ui_error "Could not back up current $original — undo aborted."
            return 1
        fi
    fi
    if ! _extras_restore_path "$backup" "$original"; then
        ui_error "Restore failed: $original"
        return 1
    fi
    ui_success "Restored $original"
    svc="$(_extras_service_for_path "$original")"
    if [ -n "$svc" ]; then
        if _extras_restart_service "$svc"; then
            ui_note "Service restarted: $svc"
        else
            ui_warning "Restored, but restarting $svc failed — check it manually."
        fi
    fi
    return 0
}

# ─── Timed rollback ──────────────────────────────────────────────────────────

# The standalone script the timer runs. It must not source MRM modules:
# by the time it fires, the session (and maybe the network) may be gone.
_extras_write_rollback_script() {
    local state="$_EXTRAS_ROLLBACK_DIR"
    cat > "$state/rollback.sh" <<'EOS'
#!/bin/bash
# Generated by MRM extras_safety.sh — do not edit.
STATE_DIR="__STATE_DIR__"
# A stale timer from a previous arm must not roll back a newer change:
# the timer passes its arm id, and only the current arm id may proceed.
[ -n "${1:-}" ] && [ "$1" != "$(cat "$STATE_DIR/arm_id" 2>/dev/null)" ] && exit 0
# Never roll back before the deadline, even if a timer fires early:
# wait out the remaining time (confirm can still cancel us meanwhile).
deadline="$(cat "$STATE_DIR/deadline" 2>/dev/null || echo 0)"
case "$deadline" in ''|*[!0-9]*) deadline=0 ;; esac
while [ "$(date +%s)" -lt "$deadline" ]; do
    [ -e "$STATE_DIR/confirmed" ] && exit 0
    sleep 2
done
exec >> "$STATE_DIR/rollback.log" 2>&1
# Serialize with confirm_timed_rollback so confirm/rollback cannot race.
exec 9> "$STATE_DIR/lock"
command -v flock >/dev/null 2>&1 && flock 9
# Re-check under the lock: the state may have been replaced while we waited.
[ -n "${1:-}" ] && [ "$1" != "$(cat "$STATE_DIR/arm_id" 2>/dev/null)" ] && exit 0
[ -e "$STATE_DIR/confirmed" ] && exit 0
[ -e "$STATE_DIR/rolled_back" ] && exit 0
echo "[$(date '+%Y-%m-%d %H:%M:%S')] No confirmation — rolling back."
while IFS="$(printf '\t')" read -r backup original existed; do
    [ -n "$original" ] || continue
    if [ "$existed" = "1" ]; then
        mkdir -p "$(dirname "$original")"
        tmpdir="$(mktemp -d "$(dirname "$original")/.mrm-rollback.XXXXXX" 2>/dev/null)"
        if [ -n "$tmpdir" ] && cp -a "$backup" "$tmpdir/item"; then
            asidedir=""
            if [ -e "$original" ] || [ -L "$original" ]; then
                asidedir="$(mktemp -d "$(dirname "$original")/.mrm-aside.XXXXXX" 2>/dev/null)"
                [ -n "$asidedir" ] && mv "$original" "$asidedir/item" || asidedir=""
            fi
            if mv "$tmpdir/item" "$original"; then
                echo "  restored $original"
                [ -n "$asidedir" ] && rm -rf "$asidedir"
            else
                echo "  FAILED $original"
                [ -n "$asidedir" ] && mv "$asidedir/item" "$original" 2>/dev/null
            fi
            rm -rf "$tmpdir"
        else
            echo "  FAILED (copy) $original"
            [ -n "$tmpdir" ] && rm -rf "$tmpdir"
        fi
    else
        rm -rf "$original"
        echo "  removed (did not exist before) $original"
    fi
done < "$STATE_DIR/manifest.tsv"
while IFS= read -r svc; do
    [ -n "$svc" ] || continue
    case "$svc" in
        ssh)
            if command -v sshd >/dev/null 2>&1 && ! sshd -t 2>/dev/null; then
                echo "  sshd config test failed — sshd not restarted"
            else
                if systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null; then
                    echo "  restarted ssh"
                else
                    echo "  FAILED restart ssh"
                fi
            fi
            ;;
        ufw)
            if command -v ufw >/dev/null 2>&1; then ufw reload >/dev/null 2>&1
            else systemctl restart ufw 2>/dev/null; fi \
                && echo "  reloaded ufw" || echo "  FAILED reload ufw"
            ;;
        iptables)
            if command -v netfilter-persistent >/dev/null 2>&1; then
                netfilter-persistent reload >/dev/null 2>&1
            elif [ -r /etc/iptables/rules.v4 ] && command -v iptables-restore >/dev/null 2>&1; then
                iptables-restore < /etc/iptables/rules.v4
            fi
            echo "  reloaded iptables"
            ;;
        netplan)
            if command -v netplan >/dev/null 2>&1 && netplan apply >/dev/null 2>&1; then
                echo "  applied netplan"
            else
                echo "  FAILED apply netplan"
            fi
            ;;
        *)
            systemctl restart "$svc" 2>/dev/null && echo "  restarted $svc" || echo "  FAILED restart $svc"
            ;;
    esac
done < "$STATE_DIR/services.txt"
touch "$STATE_DIR/rolled_back"
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Rollback done."
EOS
    # Inject the real state dir (quoted for the generated script) with a
    # literal bash substitution — sed would break on | or & in the path.
    local quoted content
    quoted="$(printf '%q' "$state")"
    content="$(cat "$state/rollback.sh")" || return 1
    printf '%s\n' "${content//__STATE_DIR__/$quoted}" > "$state/rollback.sh" || return 1
    chmod 700 "$state/rollback.sh"
}

# Kill the nohup timer only if that pid is still our rollback wrapper —
# a finished timer's pid may have been recycled by an unrelated process.
_extras_kill_timer_pid() {
    local pidfile="$1" pid
    [ -r "$pidfile" ] || return 0
    pid="$(cat "$pidfile" 2>/dev/null)"
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    if [ -r "/proc/$pid/cmdline" ]; then
        tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'rollback\.sh' || return 0
    fi
    kill "$pid" 2>/dev/null || true
}

# arm_timed_rollback [--seconds N] [--service NAME]... FILE...
arm_timed_rollback() { _extras_with_lock _extras_arm_timed_rollback "$@"; }
_extras_arm_timed_rollback() {
    local seconds="$_EXTRAS_DEFAULT_SECONDS"
    local -a services=() files=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --seconds)
                [ "$#" -ge 2 ] || { ui_error "--seconds needs a value."; return 1; }
                seconds="$2"; shift 2 ;;
            --service)
                [ "$#" -ge 2 ] || { ui_error "--service needs a value."; return 1; }
                services+=("$2"); shift 2 ;;
            --) shift; while [ "$#" -gt 0 ]; do files+=("$1"); shift; done ;;
            *) files+=("$1"); shift ;;
        esac
    done
    if ! [[ "$seconds" =~ ^[0-9]+$ ]] || [ "${#seconds}" -gt 4 ] || [ "$((10#$seconds))" -lt 1 ] || [ "$((10#$seconds))" -gt 3600 ]; then
        ui_error "Invalid --seconds: $seconds (1-3600)"
        return 1
    fi
    seconds="$((10#$seconds))"
    if [ "${#files[@]}" -eq 0 ]; then
        ui_error "arm_timed_rollback: no files given."
        return 1
    fi
    local svc
    for svc in "${services[@]}"; do
        if ! [[ "$svc" =~ ^[A-Za-z0-9_.@-]+$ ]]; then
            ui_error "Invalid service name: $svc"
            return 1
        fi
    done
    local f
    for f in "${files[@]}"; do
        if ! _extras_safe_path "$f"; then
            ui_error "Refusing unsafe path: $f"
            return 1
        fi
    done

    # One armed rollback at a time; a finished one is cleared first.
    if [ -d "$_EXTRAS_ROLLBACK_DIR" ]; then
        if [ -e "$_EXTRAS_ROLLBACK_DIR/rolled_back" ] || [ -e "$_EXTRAS_ROLLBACK_DIR/confirmed" ]; then
            if [ -r "$_EXTRAS_ROLLBACK_DIR/unit" ]; then
                systemctl stop "$(cat "$_EXTRAS_ROLLBACK_DIR/unit").timer" "$(cat "$_EXTRAS_ROLLBACK_DIR/unit").service" 2>/dev/null
            fi
            _extras_kill_timer_pid "$_EXTRAS_ROLLBACK_DIR/pid"
            rm -rf "$_EXTRAS_ROLLBACK_DIR"
        else
            ui_error "A timed rollback is already armed — confirm it first (confirm_timed_rollback)."
            return 1
        fi
    fi

    mkdir -p "$_EXTRAS_ROLLBACK_DIR/backups" || return 1
    chmod 700 "$_EXTRAS_ROLLBACK_DIR" "$_EXTRAS_ROLLBACK_DIR/backups" 2>/dev/null || true
    if ! { : > "$_EXTRAS_ROLLBACK_DIR/manifest.tsv" \
        && : > "$_EXTRAS_ROLLBACK_DIR/services.txt" \
        && : > "$_EXTRAS_ROLLBACK_DIR/lock"; }; then
        ui_error "Could not write rollback state — not armed, nothing changed."
        rm -rf "$_EXTRAS_ROLLBACK_DIR"
        return 1
    fi

    local i=0 existed backup inferred
    for f in "${files[@]}"; do
        backup="$_EXTRAS_ROLLBACK_DIR/backups/$i"
        if [ -e "$f" ] || [ -L "$f" ]; then
            existed=1
            if ! cp -a "$f" "$backup"; then
                ui_error "Could not back up $f — rollback not armed, nothing changed."
                rm -rf "$_EXTRAS_ROLLBACK_DIR"
                return 1
            fi
        else
            existed=0
        fi
        printf '%s\t%s\t%s\n' "$backup" "$f" "$existed" >> "$_EXTRAS_ROLLBACK_DIR/manifest.tsv"
        inferred="$(_extras_service_for_path "$f")"
        [ -n "$inferred" ] && services+=("$inferred")
        i=$((i + 1))
    done
    # De-duplicate services, keep order.
    local -a uniq=()
    for svc in "${services[@]}"; do
        case " ${uniq[*]} " in *" $svc "*) ;; *) uniq+=("$svc") ;; esac
    done
    printf '%s\n' "${uniq[@]}" > "$_EXTRAS_ROLLBACK_DIR/services.txt"

    local arm_id="$(date +%s)-$$-$RANDOM"
    if ! { echo "$arm_id" > "$_EXTRAS_ROLLBACK_DIR/arm_id" \
        && date '+%Y-%m-%d %H:%M:%S' > "$_EXTRAS_ROLLBACK_DIR/armed_at" \
        && echo $(( $(date +%s) + seconds )) > "$_EXTRAS_ROLLBACK_DIR/deadline"; }; then
        ui_error "Could not write rollback state — not armed, nothing changed."
        rm -rf "$_EXTRAS_ROLLBACK_DIR"
        return 1
    fi
    _extras_write_rollback_script || { rm -rf "$_EXTRAS_ROLLBACK_DIR"; return 1; }

    # Start the timer BOTH ways: systemd-run survives logout, nohup+sleep
    # works even where systemd timers misbehave. rollback.sh is idempotent
    # (lock + confirmed/rolled_back markers), so whichever fires first wins
    # and the other becomes a no-op. At least one must start.
    local unit="mrm-timed-rollback-$(date +%s)-$$" timer_ok=0
    if command -v systemd-run >/dev/null 2>&1 && [ -d /run/systemd/system ] \
        && systemd-run --quiet --on-active="${seconds}s" --unit="$unit" \
               /bin/bash "$_EXTRAS_ROLLBACK_DIR/rollback.sh" "$arm_id" 2>/dev/null; then
        echo "$unit" > "$_EXTRAS_ROLLBACK_DIR/unit"
        timer_ok=1
    fi
    # Spawn in a subshell that closes the lock fd first (see _extras_with_lock).
    if ( [ -n "${_EXTRAS_LOCK_FD:-}" ] && eval "exec ${_EXTRAS_LOCK_FD}>&-" 2>/dev/null
         nohup bash -c 'sleep "$1"; shift; exec "$@"' _ "$seconds" \
               /bin/bash "$_EXTRAS_ROLLBACK_DIR/rollback.sh" "$arm_id" \
               >> "$_EXTRAS_ROLLBACK_DIR/rollback.log" 2>&1 &
         echo "$!" > "$_EXTRAS_ROLLBACK_DIR/pid" ); then
        timer_ok=1
    fi
    if [ "$timer_ok" -ne 1 ]; then
        ui_error "Could not start the rollback timer — not armed, nothing changed."
        rm -rf "$_EXTRAS_ROLLBACK_DIR"
        return 1
    fi

    ui_warning "Timed rollback armed: ${#files[@]} file(s) will be restored in ${seconds}s unless confirmed."
    ui_note "Test the change (e.g. a NEW SSH login), then run: confirm_timed_rollback"
    return 0
}

# confirm_timed_rollback — the change is good; cancel the timer and keep
# the backups as undo points in changes.log.
confirm_timed_rollback() { _extras_with_lock _extras_confirm_timed_rollback "$@"; }
_extras_confirm_timed_rollback() {
    local state="$_EXTRAS_ROLLBACK_DIR"
    if [ ! -d "$state" ]; then
        ui_error "No timed rollback is armed."
        return 1
    fi
    if [ -e "$state/rolled_back" ]; then
        ui_error "Too late — the rollback already ran. See $state/rollback.log"
        return 1
    fi
    # Mark confirmed under the same lock the rollback script takes.
    (
        exec 9> "$state/lock"
        command -v flock >/dev/null 2>&1 && flock 9
        [ -e "$state/rolled_back" ] && exit 2
        touch "$state/confirmed"
    )
    case "$?" in
        0) ;;
        2) ui_error "Too late — the rollback already ran. See $state/rollback.log"; return 1 ;;
        *) ui_error "Could not confirm the rollback."; return 1 ;;
    esac
    # Neutralize the timer (the confirmed marker already makes it a no-op).
    if [ -r "$state/unit" ]; then
        local unit; unit="$(cat "$state/unit")"
        systemctl stop "$unit.timer" "$unit.service" 2>/dev/null || true
    fi
    _extras_kill_timer_pid "$state/pid"
    # Keep backups as undo points.
    local keep="$_EXTRAS_UNDO_DIR/timed-$(date +%Y%m%d-%H%M%S)-$$-$RANDOM$RANDOM"
    mkdir -p "$_EXTRAS_UNDO_DIR" && chmod 700 "$_EXTRAS_UNDO_DIR" 2>/dev/null
    if mv "$state/backups" "$keep" 2>/dev/null; then
        local backup original existed
        while IFS="$(printf '\t')" read -r backup original existed; do
            [ "$existed" = "1" ] || continue
            _extras_record_change "Timed-rollback backup" "$keep/$(basename "$backup")" "$original" || true
        done < "$state/manifest.tsv"
    fi
    if [ -d "$state/backups" ]; then
        ui_warning "Confirmed, but backups could not be kept for Undo."
        rm -rf "$state"
        return 0
    fi
    rm -rf "$state"
    ui_success "Confirmed — timed rollback cancelled. Backups kept for Undo."
    return 0
}

# timed_rollback_status — armed? how long left? (also used by the menu)
timed_rollback_status() {
    local state="$_EXTRAS_ROLLBACK_DIR"
    if [ ! -d "$state" ]; then
        ui_kv_state "Timed rollback" off "Not armed"
        return 1
    fi
    if [ -e "$state/rolled_back" ]; then
        ui_kv_state "Timed rollback" bad "Rolled back" "see $state/rollback.log"
        return 2
    fi
    if [ -e "$state/confirmed" ]; then
        ui_kv_state "Timed rollback" ok "Confirmed" "timer cancelled"
        return 0
    fi
    local deadline now left
    deadline="$(cat "$state/deadline" 2>/dev/null || echo 0)"
    case "$deadline" in ''|*[!0-9]*) deadline=0 ;; esac
    now="$(date +%s)"
    left=$(( deadline - now ))
    [ "$left" -lt 0 ] && left=0
    ui_kv_state "Timed rollback" warn "Armed" "${left}s left to confirm"
    return 0
}

# ─── Menu ────────────────────────────────────────────────────────────────────

extras_safety_menu() {
    local opt
    while true; do
        ui_header "Safety: Rollback & Undo" "Timed rollback · undo MRM changes"
        timed_rollback_status || true
        _extras_load_changes
        ui_kv "Undo points" "${#_EXTRAS_CH_LINE[@]}" "$MRM_CHANGES_LOG"
        echo ""
        ui_menu_item 1 "Confirm timed rollback" "change is good, cancel the timer"
        ui_menu_item 2 "Undo a change" "restore one recorded backup"
        ui_menu_item 3 "Undo all changes" "newest first"
        ui_menu_item 4 "View changes log"
        ui_menu_back
        ui_select opt
        case "$opt" in
            1)
                confirm_timed_rollback
                ui_pause
                ;;
            2)
                _extras_load_changes
                if [ "${#_EXTRAS_CH_LINE[@]}" -eq 0 ]; then
                    ui_note "No recorded changes to undo."
                    ui_pause
                    continue
                fi
                local i choice idx
                for i in "${!_EXTRAS_CH_LINE[@]}"; do
                    ui_text "$((i + 1))) ${_EXTRAS_CH_TIME[$i]} — ${_EXTRAS_CH_DESC[$i]} → ${_EXTRAS_CH_ORIGINAL[$i]}"
                done
                echo ""
                ui_ask choice "Number to undo (0 = cancel)"
                if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "${#choice}" -gt 6 ] || [ "$((10#$choice))" -lt 1 ] || [ "$((10#$choice))" -gt "${#_EXTRAS_CH_LINE[@]}" ]; then
                    [ "$choice" = "0" ] || ui_error "Invalid number."
                    ui_pause
                    continue
                fi
                idx=$((10#$choice - 1))
                if ui_confirm "Restore ${_EXTRAS_CH_ORIGINAL[$idx]} from the backup of ${_EXTRAS_CH_TIME[$idx]}?"; then
                    if _extras_undo_one "$idx"; then
                        _extras_remove_change_lines "${_EXTRAS_CH_LINE[$idx]}"
                    fi
                else
                    ui_cancelled
                fi
                ui_pause
                ;;
            3)
                _extras_load_changes
                if [ "${#_EXTRAS_CH_LINE[@]}" -eq 0 ]; then
                    ui_note "No recorded changes to undo."
                    ui_pause
                    continue
                fi
                ui_warning "This restores ${#_EXTRAS_CH_LINE[@]} file(s), newest first."
                if ui_confirm "Undo ALL recorded changes?"; then
                    local -a done_lines=()
                    local j ok=0 fail=0
                    for (( j=${#_EXTRAS_CH_LINE[@]}-1; j>=0; j-- )); do
                        if _extras_undo_one "$j"; then
                            done_lines+=("${_EXTRAS_CH_LINE[$j]}")
                            ok=$((ok + 1))
                        else
                            fail=$((fail + 1))
                        fi
                    done
                    [ "${#done_lines[@]}" -gt 0 ] && _extras_remove_change_lines "${done_lines[@]}"
                    ui_info "Undo all finished: $ok restored, $fail failed."
                else
                    ui_cancelled
                fi
                ui_pause
                ;;
            4)
                if [ -s "$MRM_CHANGES_LOG" ]; then
                    local line
                    while IFS= read -r line || [ -n "$line" ]; do
                        ui_text "$line"
                    done < "$MRM_CHANGES_LOG"
                else
                    ui_note "changes.log is empty."
                fi
                ui_pause
                ;;
            0) return 0 ;;
            *) ui_invalid ;;
        esac
    done
}

# Run directly → open the menu. Sourced → only define functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    extras_safety_menu
fi
