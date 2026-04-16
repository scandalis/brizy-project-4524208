#!/usr/bin/env bash
# =============================================================================
# wp-update.sh - WordPress Plugin & Theme Update Automation
# Version: 1.0.0
#
# Flow per site: backup → check for updates → apply updates → health check
#
# Usage:
#   ./wp-update.sh                      Update all configured sites
#   ./wp-update.sh --site production    Update a single site by name
#   ./wp-update.sh --dry-run            Report pending updates, make no changes
#   ./wp-update.sh --skip-backup        Skip backup step (use with caution)
#   ./wp-update.sh --no-maintenance     Skip maintenance mode
#   ./wp-update.sh --help               Show this help
#
# Configuration: config/sites.conf
# Logs:          $LOG_DIR/<site-name>/latest.log
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source libraries
source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/backup.sh"
source "${SCRIPT_DIR}/lib/update.sh"
source "${SCRIPT_DIR}/lib/verify.sh"

# Source site configuration
source "${SCRIPT_DIR}/config/sites.conf"

# -----------------------------------------------------------------------------
# Argument parsing
# -----------------------------------------------------------------------------

DRY_RUN="false"
SKIP_BACKUP="false"
NO_MAINTENANCE="false"
TARGET_SITE=""

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)
                DRY_RUN="true"
                shift
                ;;
            --skip-backup)
                SKIP_BACKUP="true"
                shift
                ;;
            --no-maintenance)
                NO_MAINTENANCE="true"
                shift
                ;;
            --site)
                shift
                TARGET_SITE="${1:-}"
                [[ -z "$TARGET_SITE" ]] && { echo "ERROR: --site requires a site name argument" >&2; exit 1; }
                shift
                ;;
            --help|-h)
                grep '^#' "$0" | grep -v '#!/' | sed 's/^# \?//'
                exit 0
                ;;
            *)
                echo "ERROR: Unknown argument: $1" >&2
                echo "Run with --help for usage." >&2
                exit 1
                ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# Load site variables by index into SITE_* globals
# -----------------------------------------------------------------------------

load_site_vars() {
    local idx="$1"
    SITE_NAME="$(eval echo "\${SITE_${idx}_NAME:-}")"
    SITE_PATH="$(eval echo "\${SITE_${idx}_PATH:-}")"
    SITE_URL="$(eval echo "\${SITE_${idx}_URL:-}")"
    SITE_BACKUP_DIR="$(eval echo "\${SITE_${idx}_BACKUP_DIR:-}")"
    SITE_WP_CLI_USER="$(eval echo "\${SITE_${idx}_WP_CLI_USER:-root}")"
    SITE_SKIP_PLUGINS="$(eval echo "\${SITE_${idx}_SKIP_PLUGINS:-}")"
    SITE_SKIP_THEMES="$(eval echo "\${SITE_${idx}_SKIP_THEMES:-}")"
    SITE_MAINTENANCE_MODE="$(eval echo "\${SITE_${idx}_MAINTENANCE_MODE:-true}")"

    if [[ -z "$SITE_NAME" || -z "$SITE_PATH" || -z "$SITE_BACKUP_DIR" ]]; then
        echo "ERROR: Site $idx is missing required config (NAME, PATH, or BACKUP_DIR)" >&2
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Process a single site
# -----------------------------------------------------------------------------

process_site() {
    local idx="$1"

    load_site_vars "$idx" || return 1

    # If --site was given, skip non-matching sites silently
    if [[ -n "$TARGET_SITE" && "$SITE_NAME" != "$TARGET_SITE" ]]; then
        return 0
    fi

    local start_time
    start_time="$(date +%s)"
    local site_status="SUCCESS"
    MAINTENANCE_ACTIVATED="false"
    PENDING_PLUGINS=""
    PENDING_THEMES=""
    PENDING_CORE="false"

    # --- Step 1: Acquire lock ---
    acquire_lock "$SITE_NAME" || return 1

    # --- Step 2: Initialize log ---
    log_init "$SITE_NAME" || { release_lock "$SITE_NAME"; return 1; }

    log INFO "============================================================"
    log INFO "WordPress Update Run - Site: $SITE_NAME"
    log INFO "Script version: $WP_UPDATE_VERSION"
    log INFO "Path: $SITE_PATH"
    log INFO "Dry-run: $DRY_RUN | Skip-backup: $SKIP_BACKUP | No-maintenance: $NO_MAINTENANCE"
    log INFO "============================================================"

    # --- Step 3: Verify WP installation ---
    if ! wp_cmd "$SITE_PATH" core is-installed &>/dev/null; then
        log ERROR "WordPress is not installed at: $SITE_PATH"
        site_status="FAILED"
        _site_cleanup "$SITE_NAME" "$start_time" "$site_status"
        return 1
    fi

    # --- Step 4: Check for updates ---
    if ! check_updates "$SITE_PATH"; then
        log INFO "Site '$SITE_NAME' is up to date. Nothing to do."
        site_status="UP_TO_DATE"
        _site_cleanup "$SITE_NAME" "$start_time" "$site_status"
        return 0
    fi

    # --- Step 5: Dry-run early exit ---
    if [[ "$DRY_RUN" == "true" ]]; then
        log INFO "[DRY-RUN] Would update plugins: ${PENDING_PLUGINS:-none}"
        log INFO "[DRY-RUN] Would update themes: ${PENDING_THEMES:-none}"
        [[ "${PENDING_CORE:-false}" == "true" ]] && log INFO "[DRY-RUN] Would update WordPress core"
        site_status="DRY_RUN"
        _site_cleanup "$SITE_NAME" "$start_time" "$site_status"
        return 0
    fi

    # --- Step 6: Backup ---
    if [[ "$SKIP_BACKUP" == "true" ]]; then
        log WARN "Backup skipped (--skip-backup flag set)"
    else
        if ! run_backup "$SITE_PATH" "$SITE_NAME" "$SITE_BACKUP_DIR"; then
            site_status="FAILED"
            _site_cleanup "$SITE_NAME" "$start_time" "$site_status"
            return 1
        fi
    fi

    # --- Step 7: Maintenance mode ---
    local use_maintenance="false"
    if [[ "$SITE_MAINTENANCE_MODE" == "true" && "$NO_MAINTENANCE" == "false" ]]; then
        use_maintenance="true"
        enter_maintenance "$SITE_PATH" "$SITE_NAME"
    fi

    # --- Step 8: Apply updates ---
    local update_failed="false"

    apply_plugin_updates "$SITE_PATH" "$SITE_SKIP_PLUGINS" || update_failed="true"
    apply_theme_updates  "$SITE_PATH" "$SITE_SKIP_THEMES"  || update_failed="true"

    if [[ "${ENABLE_CORE_UPDATES:-false}" == "true" ]]; then
        apply_core_update "$SITE_PATH" || update_failed="true"
    fi

    # --- Step 9: Flush cache ---
    log INFO "Flushing WordPress cache..."
    wp_cmd "$SITE_PATH" cache flush &>/dev/null && log INFO "Cache flushed." || log WARN "Cache flush failed (non-fatal)."

    # --- Step 10: Health check ---
    if ! run_health_check "$SITE_PATH" "$SITE_URL"; then
        log ERROR "Health check failed after updates. Triggering automatic rollback..."
        site_status="ROLLED_BACK"

        # Deactivate maintenance mode before rollback script re-activates it
        exit_maintenance "$SITE_PATH" "$SITE_NAME"

        WP_UPDATE_PARENT_PID="$$" \
            "${SCRIPT_DIR}/wp-rollback.sh" "$SITE_NAME" --no-confirm || {
            log ERROR "Rollback also failed. Manual intervention required."
            site_status="FAILED"
        }
    elif [[ "$update_failed" == "true" ]]; then
        site_status="PARTIAL"
    fi

    # --- Step 11: Exit maintenance mode ---
    exit_maintenance "$SITE_PATH" "$SITE_NAME"

    # --- Step 12: Purge old backups ---
    if [[ "$SKIP_BACKUP" == "false" ]]; then
        purge_old_backups "$SITE_BACKUP_DIR" "${BACKUP_RETENTION_DAYS:-14}"
    fi

    _site_cleanup "$SITE_NAME" "$start_time" "$site_status"
}

# Emit footer log and release lock
_site_cleanup() {
    local site_name="$1"
    local start_time="$2"
    local status="$3"
    local duration
    duration="$(duration_fmt "$start_time")"

    log INFO "------------------------------------------------------------"
    log INFO "Site: $site_name | Status: $status | Duration: $duration"
    log INFO "Log: $LOG_FILE"
    log INFO "------------------------------------------------------------"

    release_lock "$site_name"

    # Store for summary table
    SUMMARY_ROWS+=("$site_name|$status|$duration|${LOG_FILE:-n/a}")
}

# -----------------------------------------------------------------------------
# Summary table
# -----------------------------------------------------------------------------

SUMMARY_ROWS=()

print_summary() {
    echo ""
    echo "============================================================"
    printf "%-20s %-15s %-12s\n" "Site" "Status" "Duration"
    echo "------------------------------------------------------------"
    for row in "${SUMMARY_ROWS[@]:-}"; do
        IFS='|' read -r name status dur log_path <<< "$row"
        printf "%-20s %-15s %-12s\n" "$name" "$status" "$dur"
    done
    echo "============================================================"
    echo ""
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

main() {
    parse_args "$@"

    echo "WordPress Update Automation v${WP_UPDATE_VERSION}"
    echo "Started: $(date '+%Y-%m-%d %H:%M:%S')"
    echo ""

    # Global prerequisite check (before any site log is initialized)
    check_prerequisites || exit 1

    local overall_exit=0

    for i in $(seq 1 "${SITE_COUNT:-0}"); do
        process_site "$i" || overall_exit=1
    done

    print_summary

    if [[ $overall_exit -ne 0 ]]; then
        echo "One or more sites encountered errors. Check logs above." >&2
    fi

    exit $overall_exit
}

main "$@"
