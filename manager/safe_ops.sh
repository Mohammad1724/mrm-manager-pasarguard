#!/bin/bash
# MRM Manager v1.5.27
# safe_ops.sh — restore points for risky operations
# (theme install/activate, domain split, …): snapshot → change → roll back.

# ─── Shared libraries ────────────────────────────────────────────────────────
MRM_DIR="${MRM_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)}"
[ -r "$MRM_DIR/utils.sh" ] || MRM_DIR="/opt/mrm-manager"
# shellcheck source=/dev/null
if [ -z "$PANEL_DIR" ]; then source "$MRM_DIR/utils.sh"; fi
# shellcheck source=/dev/null
if ! declare -f ui_header >/dev/null 2>&1 && [ -r "$MRM_DIR/ui.sh" ]; then source "$MRM_DIR/ui.sh"; fi

SAFE_OPS_ROOT="/opt/mrm-manager/restore-points"


mrm_ensure_restore_root() {
    # Restore points can contain .env files with secrets — root-only.
    mkdir -p "$SAFE_OPS_ROOT" && chmod 700 "$SAFE_OPS_ROOT"
}

mrm_sanitize_restore_label() {
    printf '%s' "$1" | tr ' /' '__' | tr -cd '[:alnum:]_.-'
}

mrm_create_restore_point() {
    local LABEL="$1"
    local HOOKS="$2"
    shift 2 || true

    local SAFE_LABEL
    local RP_ID
    local RP_DIR
    local MANIFEST
    local TARGET
    local BACKUP_PATH

    mrm_ensure_restore_root || return 1

    SAFE_LABEL="$(mrm_sanitize_restore_label "$LABEL")"
    [ -n "$SAFE_LABEL" ] || SAFE_LABEL="restore-point"

    # Unique dir even for two restore points in the same second — the old
    # timestamp-only name merged them and overwrote the first manifest.
    RP_DIR="$(mktemp -d "$SAFE_OPS_ROOT/$(date +%Y%m%d_%H%M%S)_${SAFE_LABEL}.XXXXXX")" || return 1
    RP_ID="$(basename "$RP_DIR")"
    MANIFEST="$RP_DIR/manifest.txt"
    chmod 700 "$RP_DIR" || return 1
    mkdir -p "$RP_DIR/files" || return 1

    {
        printf 'id=%s\n' "$RP_ID"
        printf 'label=%s\n' "$LABEL"
        printf 'created_at=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'hooks=%s\n' "$HOOKS"
    } > "$RP_DIR/meta.env" || return 1
    chmod 600 "$RP_DIR/meta.env" 2>/dev/null || true
    : > "$MANIFEST" || return 1
    chmod 600 "$MANIFEST" 2>/dev/null || true

    for TARGET in "$@"; do
        # A skipped target must not become a silent false success: the
        # caller believes it is protected when it is not.
        if [ -z "$TARGET" ]; then
            ui_error "Restore point: empty target path — aborting" >&2
            rm -rf "$RP_DIR"; return 1
        fi
        case "$TARGET" in
            /*) ;;
            *) ui_error "Restore point: target is not absolute: $TARGET — aborting" >&2
               rm -rf "$RP_DIR"; return 1 ;;
        esac
        # FIX (MRM-100): mirror the restore-side "/" guard — without it,
        # a caller passing "/" would trigger "cp -a / <restore-point>/files/"
        if [ "$TARGET" = "/" ]; then
            ui_error "Restore point: refusing to snapshot / — aborting" >&2
            rm -rf "$RP_DIR"; return 1
        fi
        case "$RP_DIR" in
            "$TARGET"|"$TARGET"/*)
                ui_error "Restore point: target contains the restore point itself: $TARGET — aborting" >&2
                rm -rf "$RP_DIR"; return 1 ;;
        esac

        if [ -e "$TARGET" ]; then
            BACKUP_PATH="$RP_DIR/files$TARGET"
            mkdir -p "$(dirname "$BACKUP_PATH")" || return 1
            if ! cp -a "$TARGET" "$BACKUP_PATH" 2>/dev/null; then
                ui_error "Restore point: could not copy $TARGET — aborting" >&2
                rm -rf "$RP_DIR"; return 1
            fi
            printf 'present|%s\n' "$TARGET" >> "$MANIFEST" || { rm -rf "$RP_DIR"; return 1; }
        else
            printf 'absent|%s\n' "$TARGET" >> "$MANIFEST" || { rm -rf "$RP_DIR"; return 1; }
        fi
    done

    printf '%s\n' "$RP_ID"
}

mrm_get_latest_restore_point() {
    local CANDIDATE
    for CANDIDATE in $(ls -1dt "$SAFE_OPS_ROOT"/* 2>/dev/null); do
        if [ -d "$CANDIDATE" ] && [ -f "$CANDIDATE/manifest.txt" ]; then
            printf '%s\n' "$CANDIDATE"
            return 0
        fi
    done
    return 1
}

mrm_latest_restore_point_text() {
    local LATEST
    LATEST="$(mrm_get_latest_restore_point)"

    if [ -n "$LATEST" ] && [ -d "$LATEST" ]; then
        basename "$LATEST"
    else
        echo "None"
    fi
}

mrm_apply_restore_hooks() {
    local HOOKS="$1"
    local HOOK RC=0

    IFS=',' read -r -a _HOOK_ARRAY <<< "$HOOKS"
    for HOOK in "${_HOOK_ARRAY[@]}"; do
        case "$HOOK" in
            panel)
                if declare -f restart_service >/dev/null 2>&1; then
                    restart_service "panel" >/dev/null 2>&1 || { ui_error "Restore hook failed: panel restart" >&2; RC=1; }
                fi
                ;;
            nginx)
                if command -v nginx >/dev/null 2>&1; then
                    if ! nginx -t >/dev/null 2>&1; then
                        ui_error "Restore hook failed: nginx config test" >&2; RC=1
                    elif ! systemctl restart nginx >/dev/null 2>&1; then
                        ui_error "Restore hook failed: nginx restart" >&2; RC=1
                    fi
                fi
                ;;
            panel+nginx|nginx+panel)
                if declare -f restart_service >/dev/null 2>&1; then
                    restart_service "panel" >/dev/null 2>&1 || { ui_error "Restore hook failed: panel restart" >&2; RC=1; }
                fi
                if command -v nginx >/dev/null 2>&1; then
                    if ! nginx -t >/dev/null 2>&1; then
                        ui_error "Restore hook failed: nginx config test" >&2; RC=1
                    elif ! systemctl restart nginx >/dev/null 2>&1; then
                        ui_error "Restore hook failed: nginx restart" >&2; RC=1
                    fi
                fi
                ;;
            none|"")
                ;;
            *)
                ui_error "Restore hook unknown: $HOOK" >&2; RC=1
                ;;
        esac
    done
    return $RC
}

mrm_restore_point_by_dir() {
    local RP_DIR="$1"
    local MANIFEST="$RP_DIR/manifest.txt"
    local META_FILE="$RP_DIR/meta.env"
    local STATE
    local TARGET
    local BACKUP_PATH
    local HOOKS="none"

    [ -d "$RP_DIR" ] || return 1
    [ -f "$MANIFEST" ] || return 1

    if [ -f "$META_FILE" ]; then
        HOOKS="$(awk -F= '/^hooks=/{sub(/^hooks=/, ""); print $0}' "$META_FILE" 2>/dev/null)"
        [ -n "$HOOKS" ] || HOOKS="none"
    fi

    # FIX (MRM-101): pre-flight - every "present" entry's backup must exist
    # BEFORE anything is touched (the loop used to rm -rf the live target first
    # and then fail on a missing/corrupt backup, losing the live file).
    while IFS='|' read -r STATE TARGET; do
        case "$STATE" in
            present|absent) ;;
            *) ui_error "Aborting without changes: corrupt manifest entry: ${STATE}|${TARGET}"; return 1 ;;
        esac
        case "$TARGET" in
            /*) ;;
            *) ui_error "Aborting without changes: manifest target is not absolute: $TARGET"; return 1 ;;
        esac
        if [ "$TARGET" = "/" ]; then
            ui_error "Aborting without changes: manifest target is /"
            return 1
        fi
        case "$RP_DIR" in
            "$TARGET"|"$TARGET"/*)
                ui_error "Aborting without changes: target contains the restore point itself: $TARGET"
                return 1 ;;
        esac
        if [ "$STATE" = "present" ] && [ ! -e "$RP_DIR/files$TARGET" ] && [ ! -L "$RP_DIR/files$TARGET" ]; then
            ui_error "Aborting without changes: restore point incomplete — backup missing: $TARGET"
            return 1
        fi
    done < "$MANIFEST"

    while IFS='|' read -r STATE TARGET; do
        if [ "$STATE" = "present" ]; then
            BACKUP_PATH="$RP_DIR/files$TARGET"
            # Checked rm: an unchecked failure made cp nest the backup
            # inside the still-existing target and report success.
            if ! rm -rf "$TARGET" 2>/dev/null || [ -e "$TARGET" ] || [ -L "$TARGET" ]; then
                ui_error "Restore failed: could not remove current $TARGET"
                return 1
            fi
            mkdir -p "$(dirname "$TARGET")" 2>/dev/null || {
                ui_error "Restore failed: could not create $(dirname "$TARGET")"
                return 1
            }
            cp -a "$BACKUP_PATH" "$TARGET" 2>/dev/null || {
                ui_error "Restore failed: could not copy back $TARGET"
                return 1
            }
        else
            if ! rm -rf "$TARGET" 2>/dev/null || [ -e "$TARGET" ] || [ -L "$TARGET" ]; then
                ui_error "Restore failed: could not remove $TARGET (was absent at snapshot time)"
                return 1
            fi
        fi
    done < "$MANIFEST"

    # Files restored but a hook failed is not a full success.
    mrm_apply_restore_hooks "$HOOKS"
    return $?
}

