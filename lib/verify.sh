#!/usr/bin/env bash
# =============================================================================
# lib/verify.sh - Post-update health checks
# Source this file; do not execute it directly.
# =============================================================================

[[ -n "${_WP_VERIFY_SH:-}" ]] && return 0
_WP_VERIFY_SH=1

# -----------------------------------------------------------------------------
# check_wp_functional SITE_PATH
# Verifies WordPress can bootstrap by running a minimal PHP eval.
# Returns 0 on success, 1 on failure.
# -----------------------------------------------------------------------------

check_wp_functional() {
    local site_path="$1"

    log INFO "Health check: testing WordPress bootstrap..."
    local result
    result="$(wp_cmd "$site_path" eval 'echo "OK";' 2>/dev/null)"

    if [[ "$result" == "OK" ]]; then
        log INFO "Health check: WordPress bootstrap OK"
        return 0
    else
        log ERROR "Health check: WordPress bootstrap FAILED (output: '$result')"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# check_no_fatal_errors SITE_PATH
# Verifies core WP operations work (option get + active plugin count).
# Returns 0 on success, 1 on failure.
# -----------------------------------------------------------------------------

check_no_fatal_errors() {
    local site_path="$1"

    log INFO "Health check: verifying no fatal errors..."

    local siteurl
    siteurl="$(wp_cmd "$site_path" option get siteurl 2>/dev/null)"
    if [[ -z "$siteurl" ]]; then
        log ERROR "Health check: could not retrieve siteurl — WP may be broken"
        return 1
    fi

    local active_count
    active_count="$(wp_cmd "$site_path" plugin list --status=active --format=count 2>/dev/null)"
    if ! [[ "$active_count" =~ ^[0-9]+$ ]]; then
        log ERROR "Health check: plugin list returned unexpected output: '$active_count'"
        return 1
    fi

    log INFO "Health check: siteurl='$siteurl', active plugins=$active_count — OK"
    return 0
}

# -----------------------------------------------------------------------------
# check_site_reachable URL
# Sends an HTTP request and verifies a successful response code.
# Returns 0 on success, 1 on failure (or if URL is empty, skips gracefully).
# -----------------------------------------------------------------------------

check_site_reachable() {
    local url="$1"

    if [[ -z "$url" ]]; then
        log WARN "Health check: no URL configured, skipping HTTP reachability check"
        return 0
    fi

    log INFO "Health check: checking HTTP reachability of $url ..."
    local http_code
    http_code="$(curl -s -o /dev/null -w "%{http_code}" --max-time 15 --location "$url" 2>/dev/null)"

    case "$http_code" in
        200|301|302|303)
            log INFO "Health check: HTTP $http_code — site is reachable"
            return 0
            ;;
        000)
            log ERROR "Health check: no response from $url (connection refused or timeout)"
            return 1
            ;;
        *)
            log ERROR "Health check: unexpected HTTP $http_code from $url"
            return 1
            ;;
    esac
}

# -----------------------------------------------------------------------------
# run_health_check SITE_PATH URL
# Orchestrates all health checks.
# Returns 0 if all pass, 1 if any fail.
# -----------------------------------------------------------------------------

run_health_check() {
    local site_path="$1"
    local url="$2"

    log INFO "=== Running post-update health checks ==="

    check_wp_functional "$site_path" || {
        log ERROR "Health check FAILED: WordPress is not functional"
        return 1
    }

    check_no_fatal_errors "$site_path" || {
        log ERROR "Health check FAILED: Fatal errors detected"
        return 1
    }

    check_site_reachable "$url" || {
        log ERROR "Health check FAILED: Site is not reachable over HTTP"
        return 1
    }

    log INFO "=== Health checks PASSED ==="
    return 0
}
