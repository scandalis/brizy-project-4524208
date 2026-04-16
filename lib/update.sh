#!/usr/bin/env bash
# =============================================================================
# lib/update.sh - Update detection and application
# Source this file; do not execute it directly.
# =============================================================================

[[ -n "${_WP_UPDATE_SH:-}" ]] && return 0
_WP_UPDATE_SH=1

# Set by check_updates; consumed by apply_*_updates
PENDING_PLUGINS=""
PENDING_THEMES=""

# -----------------------------------------------------------------------------
# check_updates SITE_PATH
# Detects available plugin and theme updates.
# Populates $PENDING_PLUGINS and $PENDING_THEMES (space-separated slugs).
# Returns 0 if any updates are available, 1 if everything is current.
# -----------------------------------------------------------------------------

check_updates() {
    local site_path="$1"

    log INFO "Checking for plugin updates..."
    local plugin_json
    plugin_json="$(wp_cmd "$site_path" plugin list --update=available --format=json 2>/dev/null)"

    log INFO "Checking for theme updates..."
    local theme_json
    theme_json="$(wp_cmd "$site_path" theme list --update=available --format=json 2>/dev/null)"

    # Parse slugs from JSON without requiring jq
    # wp-cli JSON format: [{"name":"slug","status":"active","update":"available",...}]
    PENDING_PLUGINS="$(echo "$plugin_json" | grep -o '"name":"[^"]*"' | cut -d'"' -f4 | tr '\n' ' ' | xargs)"
    PENDING_THEMES="$(echo "$theme_json" | grep -o '"name":"[^"]*"' | cut -d'"' -f4 | tr '\n' ' ' | xargs)"

    local plugin_count theme_count
    plugin_count="$(echo "$PENDING_PLUGINS" | wc -w | xargs)"
    theme_count="$(echo "$PENDING_THEMES" | wc -w | xargs)"

    if [[ -n "$PENDING_PLUGINS" ]]; then
        log INFO "Plugin updates available ($plugin_count): $PENDING_PLUGINS"
    else
        log INFO "No plugin updates available."
    fi

    if [[ -n "$PENDING_THEMES" ]]; then
        log INFO "Theme updates available ($theme_count): $PENDING_THEMES"
    else
        log INFO "No theme updates available."
    fi

    # Also check core if enabled
    if [[ "${ENABLE_CORE_UPDATES:-false}" == "true" ]]; then
        local core_update
        core_update="$(wp_cmd "$site_path" core check-update --format=count 2>/dev/null)"
        if [[ "${core_update:-0}" -gt 0 ]]; then
            log INFO "WordPress core update available."
            PENDING_CORE="true"
        else
            log INFO "WordPress core is up to date."
            PENDING_CORE="false"
        fi
    fi

    [[ -n "$PENDING_PLUGINS" || -n "$PENDING_THEMES" || "${PENDING_CORE:-false}" == "true" ]]
}

# -----------------------------------------------------------------------------
# enter_maintenance SITE_PATH SITE_NAME
# Activates WordPress maintenance mode.
# -----------------------------------------------------------------------------

enter_maintenance() {
    local site_path="$1"
    local site_name="$2"

    log INFO "Activating maintenance mode for '$site_name'..."
    wp_cmd "$site_path" maintenance-mode activate 2>/dev/null

    local status
    status="$(wp_cmd "$site_path" maintenance-mode status 2>/dev/null)"
    if [[ "$status" == *"active"* ]]; then
        log INFO "Maintenance mode: active"
        MAINTENANCE_ACTIVATED="true"
    else
        log WARN "Could not confirm maintenance mode is active (status: $status)"
        MAINTENANCE_ACTIVATED="false"
    fi
}

# -----------------------------------------------------------------------------
# exit_maintenance SITE_PATH SITE_NAME
# Deactivates WordPress maintenance mode.
# -----------------------------------------------------------------------------

exit_maintenance() {
    local site_path="$1"
    local site_name="$2"

    if [[ "${MAINTENANCE_ACTIVATED:-false}" == "true" ]]; then
        log INFO "Deactivating maintenance mode for '$site_name'..."
        wp_cmd "$site_path" maintenance-mode deactivate 2>/dev/null
        MAINTENANCE_ACTIVATED="false"
        log INFO "Maintenance mode: deactivated"
    fi
}

# -----------------------------------------------------------------------------
# apply_plugin_updates SITE_PATH SKIP_PLUGINS
# Updates all pending plugins except those in the skip list.
# Continues past individual failures (partial update is still valuable).
# Returns 0 if all succeeded, 1 if any failed.
# -----------------------------------------------------------------------------

apply_plugin_updates() {
    local site_path="$1"
    local skip_plugins="$2"
    local failed=0

    if [[ -z "$PENDING_PLUGINS" ]]; then
        log INFO "No plugin updates to apply."
        return 0
    fi

    log INFO "=== Applying plugin updates ==="

    for slug in $PENDING_PLUGINS; do
        # Check skip list
        if echo " $skip_plugins " | grep -q " $slug "; then
            log INFO "  [SKIPPED] $slug (pinned in config)"
            continue
        fi

        log INFO "  Updating plugin: $slug"
        if wp_cmd "$site_path" plugin update "$slug" 2>&1 | tee -a "$LOG_FILE" | grep -q "Success"; then
            log INFO "  [OK] $slug updated successfully"
        else
            # wp-cli may still exit 0 on some edge cases; capture actual result
            wp_cmd "$site_path" plugin update "$slug" &>/dev/null
            local rc=$?
            if [[ $rc -ne 0 ]]; then
                log ERROR "  [FAILED] Plugin update failed: $slug"
                failed=1
            else
                log INFO "  [OK] $slug updated successfully"
            fi
        fi
    done

    [[ $failed -eq 0 ]]
}

# -----------------------------------------------------------------------------
# apply_theme_updates SITE_PATH SKIP_THEMES
# Updates all pending themes except those in the skip list.
# -----------------------------------------------------------------------------

apply_theme_updates() {
    local site_path="$1"
    local skip_themes="$2"
    local failed=0

    if [[ -z "$PENDING_THEMES" ]]; then
        log INFO "No theme updates to apply."
        return 0
    fi

    log INFO "=== Applying theme updates ==="

    for slug in $PENDING_THEMES; do
        if echo " $skip_themes " | grep -q " $slug "; then
            log INFO "  [SKIPPED] $slug (pinned in config)"
            continue
        fi

        log INFO "  Updating theme: $slug"
        wp_cmd "$site_path" theme update "$slug" &>/dev/null
        local rc=$?
        if [[ $rc -ne 0 ]]; then
            log ERROR "  [FAILED] Theme update failed: $slug"
            failed=1
        else
            log INFO "  [OK] $slug updated successfully"
        fi
    done

    [[ $failed -eq 0 ]]
}

# -----------------------------------------------------------------------------
# apply_core_update SITE_PATH
# Updates WordPress core and runs the DB schema migration.
# Only called when ENABLE_CORE_UPDATES=true in sites.conf.
# -----------------------------------------------------------------------------

apply_core_update() {
    local site_path="$1"

    if [[ "${PENDING_CORE:-false}" != "true" ]]; then
        return 0
    fi

    log INFO "=== Applying WordPress core update ==="
    wp_cmd "$site_path" core update 2>&1 | tee -a "$LOG_FILE"
    local rc=${PIPESTATUS[0]}

    if [[ $rc -ne 0 ]]; then
        log ERROR "WordPress core update failed."
        return 1
    fi

    log INFO "Running database schema migration (core update-db)..."
    wp_cmd "$site_path" core update-db 2>&1 | tee -a "$LOG_FILE"
    local db_rc=${PIPESTATUS[0]}

    if [[ $db_rc -ne 0 ]]; then
        log ERROR "WordPress core update-db failed."
        return 1
    fi

    log INFO "WordPress core update complete."
    return 0
}
