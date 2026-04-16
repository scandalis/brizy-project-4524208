#!/usr/bin/env bash
# =============================================================================
# wp-rollback.sh - WordPress Rollback Utility
# Version: 1.0.0
#
# Restores a WordPress site from the most recent backup created by wp-update.sh.
#
# Usage:
#   ./wp-rollback.sh SITE_NAME             Interactive rollback (prompts for confirmation)
#   ./wp-rollback.sh SITE_NAME --no-confirm  Skip confirmation (used by wp-update.sh automatically)
#
# The script reads LATEST pointer files written by backup.sh to find the most
# recent database and file archives.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/verify.sh"
source "${SCRIPT_DIR}/config/sites.conf"

# -----------------------------------------------------------------------------
# Argument parsing
# -----------------------------------------------------------------------------

SITE_NAME_ARG=""
NO_CONFIRM="false"

parse_args() {
    if [[ $# -lt 1 ]]; then
        echo "Usage: $0 SITE_NAME [--no-confirm]" >&2
        exit 1
    fi

    SITE_NAME_ARG="$1"
    shift

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --no-confirm)
                # Only honour --no-confirm when called from the parent update script
                if [[ -n "${WP_UPDATE_PARENT_PID:-}" ]] && kill -0 "${WP_UPDATE_PARENT_PID}" 2>/dev/null; then
                    NO_CONFIRM="true"
                else
                    echo "WARN: --no-confirm ignored (not called from wp-update.sh). Proceeding interactively." >&2
                fi
                shift
                ;;
            *)
                echo "Unknown argument: $1" >&2
                exit 1
                ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# Resolve site config by name
# -----------------------------------------------------------------------------

load_site_by_name() {
    local target="$1"
    local found="false"

    for i in $(seq 1 "${SITE_COUNT:-0}"); do
        local name
        name="$(eval echo "\${SITE_${i}_NAME:-}")"
        if [[ "$name" == "$target" ]]; then
            SITE_NAME="$(eval echo "\${SITE_${i}_NAME}")"
            SITE_PATH="$(eval echo "\${SITE_${i}_PATH}")"
            SITE_URL="$(eval echo "\${SITE_${i}_URL:-}")"
            SITE_BACKUP_DIR="$(eval echo "\${SITE_${i}_BACKUP_DIR}")"
            SITE_WP_CLI_USER="$(eval echo "\${SITE_${i}_WP_CLI_USER:-root}")"
            found="true"
            break
        fi
    done

    if [[ "$found" != "true" ]]; then
        echo "ERROR: No site named '$target' found in config/sites.conf" >&2
        exit 1
    fi
}

# -----------------------------------------------------------------------------
# Main rollback logic
# -----------------------------------------------------------------------------

main() {
    parse_args "$@"
    load_site_by_name "$SITE_NAME_ARG"

    # Set up rollback-specific log
    local rollback_log_dir="${LOG_DIR}/${SITE_NAME}"
    mkdir -p "$rollback_log_dir"
    LOG_FILE="${rollback_log_dir}/rollback-$(date +%Y%m%d-%H%M%S).log"
    touch "$LOG_FILE"
    ln -sf "$LOG_FILE" "${rollback_log_dir}/latest-rollback.log"

    log INFO "============================================================"
    log INFO "WordPress Rollback - Site: $SITE_NAME"
    log INFO "============================================================"

    # --- Find latest backup files ---
    local db_latest="${SITE_BACKUP_DIR}/db/LATEST"
    local files_latest="${SITE_BACKUP_DIR}/files/LATEST"

    if [[ ! -f "$db_latest" || ! -f "$files_latest" ]]; then
        log ERROR "No LATEST backup pointer found. Has a backup been created yet?"
        log ERROR "  DB pointer:    $db_latest"
        log ERROR "  Files pointer: $files_latest"
        exit 1
    fi

    local db_backup files_backup
    db_backup="$(cat "$db_latest")"
    files_backup="$(cat "$files_latest")"

    if [[ ! -f "$db_backup" ]]; then
        log ERROR "DB backup file not found: $db_backup"
        exit 1
    fi

    if [[ ! -f "$files_backup" ]]; then
        log ERROR "Files backup not found: $files_backup"
        exit 1
    fi

    log INFO "Will restore from:"
    log INFO "  DB backup:    $db_backup"
    log INFO "  Files backup: $files_backup"

    # --- Confirmation ---
    if [[ "$NO_CONFIRM" != "true" ]]; then
        echo ""
        echo "WARNING: This will OVERWRITE the current site '$SITE_NAME' at:"
        echo "  $SITE_PATH"
        echo ""
        echo "DB backup:    $db_backup"
        echo "Files backup: $files_backup"
        echo ""
        read -r -p "Are you sure you want to proceed? [y/N] " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo "Rollback cancelled."
            exit 0
        fi
    fi

    # --- Read DB credentials from config before wiping files ---
    log INFO "Reading DB credentials before restoring files..."
    local db_name db_user db_pass db_host
    db_name="$(wp_cmd "$SITE_PATH" config get DB_NAME 2>/dev/null)"
    db_user="$(wp_cmd "$SITE_PATH" config get DB_USER 2>/dev/null)"
    db_pass="$(wp_cmd "$SITE_PATH" config get DB_PASSWORD 2>/dev/null)"
    db_host="$(wp_cmd "$SITE_PATH" config get DB_HOST 2>/dev/null)"

    if [[ -z "$db_name" || -z "$db_user" ]]; then
        log ERROR "Could not read DB credentials. Cannot safely rollback."
        exit 1
    fi

    # --- Enter maintenance mode ---
    MAINTENANCE_ACTIVATED="false"
    log INFO "Activating maintenance mode..."
    wp_cmd "$SITE_PATH" maintenance-mode activate 2>/dev/null && MAINTENANCE_ACTIVATED="true" || true

    # --- Restore files ---
    local parent_dir
    parent_dir="$(dirname "$SITE_PATH")"

    log INFO "Removing current WordPress files at: $SITE_PATH"
    rm -rf "$SITE_PATH"

    log INFO "Extracting file archive..."
    tar -xzf "$files_backup" -C "$parent_dir" 2>/dev/null || {
        log ERROR "File restore failed. Site may be in a broken state."
        log ERROR "Manually restore from: $files_backup"
        exit 1
    }

    log INFO "File restore complete."

    # --- Restore database ---
    log INFO "Restoring database '$db_name'..."
    gunzip < "$db_backup" | mysql \
        -h "$db_host" \
        -u "$db_user" \
        -p"$db_pass" \
        "$db_name" \
        2>/dev/null || {
        log ERROR "Database restore failed."
        log ERROR "Manually restore from: $db_backup"
        exit 1
    }

    log INFO "Database restore complete."

    # --- Flush cache ---
    log INFO "Flushing WordPress object cache..."
    wp_cmd "$SITE_PATH" cache flush &>/dev/null && log INFO "Cache flushed." || log WARN "Cache flush failed (non-fatal)."

    # --- Exit maintenance mode ---
    log INFO "Deactivating maintenance mode..."
    wp_cmd "$SITE_PATH" maintenance-mode deactivate 2>/dev/null || true
    MAINTENANCE_ACTIVATED="false"

    # --- Health check ---
    if run_health_check "$SITE_PATH" "$SITE_URL"; then
        log INFO "Rollback SUCCESSFUL. Site '$SITE_NAME' is healthy."
    else
        log ERROR "Rollback completed but health check failed. Manual inspection required."
        log ERROR "Site path: $SITE_PATH"
        exit 1
    fi

    log INFO "Rollback log: $LOG_FILE"
}

main "$@"
