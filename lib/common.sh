#!/usr/bin/env bash
# =============================================================================
# lib/common.sh - Shared infrastructure: logging, locking, prerequisites
# Source this file; do not execute it directly.
# =============================================================================

# Guard against double-sourcing
[[ -n "${_WP_COMMON_SH:-}" ]] && return 0
_WP_COMMON_SH=1

# Script version
WP_UPDATE_VERSION="1.0.0"

# Will be set by log_init
LOG_FILE=""

# -----------------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------------

log_init() {
    local site_name="$1"
    local site_log_dir="${LOG_DIR}/${site_name}"

    mkdir -p "$site_log_dir" || {
        echo "[ERROR] Cannot create log directory: $site_log_dir" >&2
        return 1
    }

    LOG_FILE="${site_log_dir}/update-$(date +%Y%m%d-%H%M%S).log"
    local latest_link="${site_log_dir}/latest.log"

    # Touch the log file
    touch "$LOG_FILE" || {
        echo "[ERROR] Cannot create log file: $LOG_FILE" >&2
        return 1
    }

    # Update the stable symlink
    ln -sf "$LOG_FILE" "$latest_link"

    log INFO "Log initialized: $LOG_FILE"
}

log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local line="[${timestamp}] [${level}] ${message}"

    if [[ -n "$LOG_FILE" ]]; then
        echo "$line" >> "$LOG_FILE"
    fi

    if [[ "$level" == "ERROR" ]]; then
        echo "$line" >&2
        notify_error "$message"
    else
        echo "$line"
    fi
}

# Stub — operators can override with email/Slack webhook
notify_error() {
    local message="$1"
    # Example: mail -s "WP Update Error" ops@example.com <<< "$message"
    : # no-op by default
}

# -----------------------------------------------------------------------------
# Locking — prevent concurrent runs on the same site
# -----------------------------------------------------------------------------

acquire_lock() {
    local site_name="$1"
    local lock_file="${LOCK_DIR}/wp-update-${site_name}.pid"

    mkdir -p "$LOCK_DIR" || {
        log ERROR "Cannot create lock directory: $LOCK_DIR"
        return 1
    }

    if [[ -f "$lock_file" ]]; then
        local existing_pid
        existing_pid="$(cat "$lock_file" 2>/dev/null)"
        if [[ -n "$existing_pid" ]] && kill -0 "$existing_pid" 2>/dev/null; then
            log ERROR "Another instance is running for site '$site_name' (PID $existing_pid). Skipping."
            return 1
        else
            log WARN "Stale lock file found for '$site_name' (PID $existing_pid). Removing."
            rm -f "$lock_file"
        fi
    fi

    echo "$$" > "$lock_file" || {
        log ERROR "Cannot write lock file: $lock_file"
        return 1
    }

    log INFO "Lock acquired for site '$site_name' (PID $$)"
    return 0
}

release_lock() {
    local site_name="$1"
    local lock_file="${LOCK_DIR}/wp-update-${site_name}.pid"
    rm -f "$lock_file"
    log INFO "Lock released for site '$site_name'"
}

# -----------------------------------------------------------------------------
# Prerequisites check
# -----------------------------------------------------------------------------

check_prerequisites() {
    local missing=0

    if [[ ! -x "${WP_CLI_BIN}" ]]; then
        echo "[ERROR] wp-cli not found or not executable at: ${WP_CLI_BIN}" >&2
        echo "[ERROR] Install it with: curl -O https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar && chmod +x wp-cli.phar && mv wp-cli.phar ${WP_CLI_BIN}" >&2
        missing=1
    fi

    for cmd in tar mysqldump gzip curl; do
        if ! command -v "$cmd" &>/dev/null; then
            echo "[ERROR] Required command not found: $cmd" >&2
            missing=1
        fi
    done

    return $missing
}

# -----------------------------------------------------------------------------
# WP-CLI wrapper
# Centralizes the user + path flags so they're never forgotten.
# -----------------------------------------------------------------------------

wp_cmd() {
    local site_path="$1"
    shift
    local wp_user="${SITE_WP_CLI_USER:-root}"

    if [[ "$wp_user" == "root" ]] || [[ "$(id -un)" == "$wp_user" ]]; then
        "${WP_CLI_BIN}" --path="$site_path" --allow-root "$@"
    else
        sudo -u "$wp_user" "${WP_CLI_BIN}" --path="$site_path" "$@"
    fi
}

# -----------------------------------------------------------------------------
# Utility: human-readable duration
# Usage: duration_fmt $start_epoch
# -----------------------------------------------------------------------------

duration_fmt() {
    local start="$1"
    local end
    end="$(date +%s)"
    local secs=$(( end - start ))
    local mins=$(( secs / 60 ))
    secs=$(( secs % 60 ))
    printf "%dm %02ds" "$mins" "$secs"
}
