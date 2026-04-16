#!/usr/bin/env bash
# =============================================================================
# lib/backup.sh - Database and file backup functions
# Source this file; do not execute it directly.
# =============================================================================

[[ -n "${_WP_BACKUP_SH:-}" ]] && return 0
_WP_BACKUP_SH=1

# -----------------------------------------------------------------------------
# backup_database SITE_PATH BACKUP_DIR
# Exports the WordPress database to a gzipped SQL file.
# Writes the backup path to $BACKUP_DIR/db/LATEST on success.
# Returns 0 on success, 1 on failure.
# -----------------------------------------------------------------------------

backup_database() {
    local site_path="$1"
    local backup_dir="$2"
    local db_dir="${backup_dir}/db"

    mkdir -p "$db_dir" || { log ERROR "Cannot create DB backup dir: $db_dir"; return 1; }

    log INFO "Reading database credentials from wp-config..."

    local db_name db_user db_pass db_host
    db_name="$(wp_cmd "$site_path" config get DB_NAME 2>/dev/null)"
    db_user="$(wp_cmd "$site_path" config get DB_USER 2>/dev/null)"
    db_pass="$(wp_cmd "$site_path" config get DB_PASSWORD 2>/dev/null)"
    db_host="$(wp_cmd "$site_path" config get DB_HOST 2>/dev/null)"

    if [[ -z "$db_name" || -z "$db_user" ]]; then
        log ERROR "Could not read DB credentials from wp-config at: $site_path"
        return 1
    fi

    local backup_file="${db_dir}/db-$(date +%Y%m%d-%H%M%S).sql.gz"

    log INFO "Backing up database '$db_name' to: $backup_file"

    mysqldump \
        --single-transaction \
        --quick \
        --lock-tables=false \
        -h "$db_host" \
        -u "$db_user" \
        -p"$db_pass" \
        "$db_name" \
        2>/dev/null \
        | gzip > "$backup_file"

    if [[ "${PIPESTATUS[0]}" -ne 0 || ! -s "$backup_file" ]]; then
        log ERROR "Database backup failed or produced an empty file: $backup_file"
        rm -f "$backup_file"
        return 1
    fi

    local size
    size="$(du -sh "$backup_file" | cut -f1)"
    log INFO "Database backup complete: $backup_file ($size)"

    echo "$backup_file" > "${db_dir}/LATEST"
    return 0
}

# -----------------------------------------------------------------------------
# backup_files SITE_PATH BACKUP_DIR
# Archives the WordPress installation directory (excluding caches).
# Writes the archive path to $BACKUP_DIR/files/LATEST on success.
# Returns 0 on success, 1 on failure.
# -----------------------------------------------------------------------------

backup_files() {
    local site_path="$1"
    local backup_dir="$2"
    local files_dir="${backup_dir}/files"

    mkdir -p "$files_dir" || { log ERROR "Cannot create files backup dir: $files_dir"; return 1; }

    local archive="${files_dir}/files-$(date +%Y%m%d-%H%M%S).tar.gz"
    local parent_dir
    parent_dir="$(dirname "$site_path")"
    local site_dir
    site_dir="$(basename "$site_path")"

    log INFO "Archiving WordPress files from: $site_path"
    log INFO "Destination: $archive"

    tar -czf "$archive" \
        --exclude="${site_dir}/wp-content/cache" \
        --exclude="${site_dir}/wp-content/uploads/cache" \
        --exclude="${site_dir}/wp-content/backups" \
        -C "$parent_dir" \
        "$site_dir" \
        2>/dev/null

    if [[ $? -ne 0 ]]; then
        log ERROR "File archive creation failed: $archive"
        rm -f "$archive"
        return 1
    fi

    # Verify archive integrity
    if ! tar -tzf "$archive" &>/dev/null; then
        log ERROR "File archive integrity check failed: $archive"
        rm -f "$archive"
        return 1
    fi

    local size
    size="$(du -sh "$archive" | cut -f1)"
    log INFO "File backup complete: $archive ($size)"

    echo "$archive" > "${files_dir}/LATEST"
    return 0
}

# -----------------------------------------------------------------------------
# run_backup SITE_PATH SITE_NAME BACKUP_DIR
# Orchestrates DB + file backups. Returns 1 if either fails.
# -----------------------------------------------------------------------------

run_backup() {
    local site_path="$1"
    local site_name="$2"
    local backup_dir="$3"

    log INFO "=== Starting backup for site: $site_name ==="

    backup_database "$site_path" "$backup_dir" || {
        log ERROR "Database backup failed for '$site_name'. Aborting update."
        return 1
    }

    backup_files "$site_path" "$backup_dir" || {
        log ERROR "File backup failed for '$site_name'. Aborting update."
        return 1
    }

    log INFO "=== Backup complete for site: $site_name ==="
    return 0
}

# -----------------------------------------------------------------------------
# purge_old_backups BACKUP_DIR RETENTION_DAYS
# Removes backup files older than RETENTION_DAYS.
# -----------------------------------------------------------------------------

purge_old_backups() {
    local backup_dir="$1"
    local retention_days="$2"

    log INFO "Purging backups older than ${retention_days} days from: $backup_dir"

    local db_removed files_removed
    db_removed="$(find "${backup_dir}/db" -name "*.sql.gz" -mtime +"$retention_days" -print -delete 2>/dev/null | wc -l)"
    files_removed="$(find "${backup_dir}/files" -name "*.tar.gz" -mtime +"$retention_days" -print -delete 2>/dev/null | wc -l)"

    log INFO "Purged: $db_removed DB backup(s), $files_removed file archive(s)"
}
