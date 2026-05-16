#!/usr/bin/env bash
# =============================================================================
# backup.sh
# =============================================================================
# PURPOSE:
#   Create compressed, timestamped backups of the Minecraft server directory.
#   - Safely stops the server before backup (optional), restarts after
#   - Creates a .tar.gz archive with a timestamp in the filename
#   - Enforces a retention policy (keeps last N backups, removes older ones)
#   - Logs all operations with timestamps
#   - Reports backup size and disk usage
#   - Designed to be run by cron on a schedule
#
# USAGE:
#   Manual run:
#     sudo bash backup.sh
#
#   With overrides:
#     MC_DIR=/opt/minecraft BACKUP_KEEP=14 sudo -E bash backup.sh
#
#   As a cron job (daily at 4am, as root):
#     0 4 * * * /opt/minecraft/backup.sh >> /var/log/minecraft_backup.log 2>&1
#
# SECURITY NOTES:
#   - Run as root or as the minecraft user (with write access to BACKUP_DIR).
#   - Backup archives are created with mode 640 (root-readable, group-readable).
#   - Avoid backing up to the same disk as the server — use a separate
#     partition, remote mount (NFS/SFTP), or object storage (rclone + S3).
#
# VERIFICATION COMMANDS:
#   ls -lh /opt/minecraft/backups/
#   tar -tzf /opt/minecraft/backups/<latest>.tar.gz | head -20
#   cat /var/log/minecraft_backup.log
#
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# =============================================================================
# CONFIGURATION
# =============================================================================

# Minecraft server directory to back up
MC_DIR="${MC_DIR:-/opt/minecraft}"

# Directory where backups will be stored
BACKUP_DIR="${BACKUP_DIR:-/opt/minecraft/backups}"

# Number of backups to retain (older ones are deleted automatically)
BACKUP_KEEP="${BACKUP_KEEP:-7}"

# Minecraft systemd service name (used for stop/start around backup)
MC_SERVICE="${MC_SERVICE:-minecraft}"

# Whether to stop the server during backup (true = cleaner backup, requires downtime)
# For zero-downtime backups, set to false and use world save-off (Paper-specific).
STOP_SERVER_FOR_BACKUP="${STOP_SERVER_FOR_BACKUP:-false}"

# If not stopping the server, issue save-all before backup (reduces corruption risk)
MC_SAVE_BEFORE_BACKUP="${MC_SAVE_BEFORE_BACKUP:-true}"

# Log file for backup operations
LOG_FILE="${LOG_FILE:-/var/log/minecraft_backup.log}"

# Timestamp format for archive filenames
TIMESTAMP=$(date '+%Y-%m-%d_%H-%M-%S')

# Archive name
ARCHIVE_NAME="minecraft_backup_${TIMESTAMP}.tar.gz"
ARCHIVE_PATH="$BACKUP_DIR/$ARCHIVE_NAME"

# Paths to EXCLUDE from backup (e.g., cache dirs, tmp files)
EXCLUDE_PATTERNS=(
    "*/backups/*"
    "*/cache/*"
    "*/.git/*"
    "*/logs/latest.log"
)

# =============================================================================
# COLOUR HELPERS
# =============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log()     { echo -e "${GREEN}[BACKUP]${NC} $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}   $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
error()   { echo -e "${RED}[ERROR]${NC}  $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
section() { echo -e "\n${CYAN}--- $* ---${NC}" | tee -a "$LOG_FILE"; }

# =============================================================================
# PRE-FLIGHT CHECKS
# =============================================================================

preflight_checks() {
    section "Pre-flight Checks"

    # Source directory must exist
    if [[ ! -d "$MC_DIR" ]]; then
        error "Minecraft directory not found: $MC_DIR"
        error "Set MC_DIR to the correct path and re-run."
        exit 1
    fi

    # Create backup directory if it doesn't exist
    if [[ ! -d "$BACKUP_DIR" ]]; then
        log "Creating backup directory: $BACKUP_DIR"
        mkdir -p "$BACKUP_DIR"
        chmod 750 "$BACKUP_DIR"
    fi

    # Check available disk space (warn if less than 5GB free)
    local FREE_KB
    FREE_KB=$(df -k "$BACKUP_DIR" | awk 'NR==2 {print $4}')
    local FREE_GB=$(( FREE_KB / 1024 / 1024 ))

    if (( FREE_GB < 5 )); then
        warn "Low disk space! Only ~${FREE_GB}GB free on backup volume."
        warn "Consider reducing BACKUP_KEEP or moving backups off-server."
    else
        log "Disk space available: ~${FREE_GB}GB"
    fi

    # Check source size
    local SRC_SIZE
    SRC_SIZE=$(du -sh "$MC_DIR" --exclude="$BACKUP_DIR" 2>/dev/null | awk '{print $1}')
    log "Minecraft directory size: $SRC_SIZE"

    log "Pre-flight checks passed."
}

# =============================================================================
# STEP 1 — OPTIONALLY STOP SERVER BEFORE BACKUP
# =============================================================================

pre_backup_server_control() {
    section "Pre-backup Server Handling"

    # Check if server service is actually running
    if ! systemctl is-active --quiet "$MC_SERVICE" 2>/dev/null; then
        log "Minecraft service '$MC_SERVICE' is not running. No stop/start needed."
        return 0
    fi

    if [[ "$STOP_SERVER_FOR_BACKUP" == "true" ]]; then
        log "Stopping Minecraft server for a clean backup..."
        systemctl stop "$MC_SERVICE"
        log "Server stopped."

    elif [[ "$MC_SAVE_BEFORE_BACKUP" == "true" ]]; then
        log "Issuing 'save-all' to Minecraft server before backup..."
        # PaperMC/Bukkit allows commands via stdin on some setups.
        # The safest cross-platform approach is signalling the process.
        # If you use mcrcon or a FIFO, adapt this section.
        log "(Note: Full save-all via systemd stdin requires mcrcon or a named pipe.)"
        log "Skipping RCON command — relying on periodic auto-save instead."
        log "For guaranteed consistency, set STOP_SERVER_FOR_BACKUP=true."
    fi
}

# =============================================================================
# STEP 2 — CREATE BACKUP ARCHIVE
# =============================================================================

create_backup() {
    section "Creating Backup Archive"

    log "Starting backup: $ARCHIVE_NAME"
    log "Source        : $MC_DIR"
    log "Destination   : $ARCHIVE_PATH"

    # Build exclude flags for tar
    local EXCLUDE_FLAGS=()
    for pattern in "${EXCLUDE_PATTERNS[@]}"; do
        EXCLUDE_FLAGS+=(--exclude="$pattern")
    done

    # Create the archive
    # -C: change to parent directory so the archive uses relative paths
    # -z: gzip compression
    # -p: preserve permissions
    local PARENT_DIR
    PARENT_DIR=$(dirname "$MC_DIR")
    local BASE_DIR
    BASE_DIR=$(basename "$MC_DIR")

    tar -czp \
        "${EXCLUDE_FLAGS[@]}" \
        -C "$PARENT_DIR" \
        -f "$ARCHIVE_PATH" \
        "$BASE_DIR"

    # Secure the archive
    chmod 640 "$ARCHIVE_PATH"

    # Report archive size
    local ARCHIVE_SIZE
    ARCHIVE_SIZE=$(du -sh "$ARCHIVE_PATH" | awk '{print $1}')
    log "Backup complete: $ARCHIVE_PATH ($ARCHIVE_SIZE)"
}

# =============================================================================
# STEP 3 — RESTART SERVER IF IT WAS STOPPED
# =============================================================================

post_backup_server_control() {
    section "Post-backup Server Handling"

    if [[ "$STOP_SERVER_FOR_BACKUP" != "true" ]]; then
        log "Server was not stopped. No restart needed."
        return 0
    fi

    log "Restarting Minecraft service..."
    systemctl start "$MC_SERVICE"

    # Wait a few seconds and confirm it's running
    sleep 5
    if systemctl is-active --quiet "$MC_SERVICE"; then
        log "✔ Minecraft server restarted successfully."
    else
        error "✘ Minecraft server FAILED to restart after backup."
        error "Check: journalctl -u $MC_SERVICE -n 30"
        exit 1
    fi
}

# =============================================================================
# STEP 4 — ENFORCE RETENTION POLICY
# =============================================================================

enforce_retention() {
    section "Enforcing Retention Policy (keep last $BACKUP_KEEP backups)"

    # List backups sorted by modification time (oldest first)
    mapfile -t ALL_BACKUPS < <(find "$BACKUP_DIR" -maxdepth 1 -name "minecraft_backup_*.tar.gz" \
        -printf '%T@ %p\n' | sort -n | awk '{print $2}')

    local TOTAL_BACKUPS="${#ALL_BACKUPS[@]}"
    log "Total backups found: $TOTAL_BACKUPS"

    if (( TOTAL_BACKUPS <= BACKUP_KEEP )); then
        log "No backups to remove (have $TOTAL_BACKUPS, keeping $BACKUP_KEEP)."
        return 0
    fi

    local TO_REMOVE=$(( TOTAL_BACKUPS - BACKUP_KEEP ))
    log "Removing $TO_REMOVE old backup(s)..."

    for (( i = 0; i < TO_REMOVE; i++ )); do
        local OLD_BACKUP="${ALL_BACKUPS[$i]}"
        log "  Removing: $(basename "$OLD_BACKUP")"
        rm -f "$OLD_BACKUP"
    done

    log "Retention policy enforced. $BACKUP_KEEP backups retained."
}

# =============================================================================
# STEP 5 — VERIFY BACKUP INTEGRITY
# =============================================================================

verify_backup() {
    section "Verifying Backup Integrity"

    log "Testing archive integrity: $ARCHIVE_NAME"

    if tar -tzf "$ARCHIVE_PATH" >/dev/null 2>&1; then
        log "✔ Archive integrity check passed."
    else
        error "✘ Archive integrity check FAILED: $ARCHIVE_PATH"
        error "The backup may be corrupt. Investigate immediately."
        exit 1
    fi

    # Show a sample of archived files
    log "Archive contents (first 10 entries):"
    tar -tzf "$ARCHIVE_PATH" | head -10 | tee -a "$LOG_FILE"
}

# =============================================================================
# STEP 6 — LOG BACKUP SUMMARY
# =============================================================================

log_summary() {
    section "Backup Summary"

    log "Timestamp       : $TIMESTAMP"
    log "Archive         : $ARCHIVE_PATH"
    log "Archive size    : $(du -sh "$ARCHIVE_PATH" | awk '{print $1}')"
    log "Backups kept    : $BACKUP_KEEP"

    log ""
    log "All backups in $BACKUP_DIR:"
    find "$BACKUP_DIR" -maxdepth 1 -name "minecraft_backup_*.tar.gz" \
        -printf '  %TY-%Tm-%Td %TH:%TM  %s bytes  %f\n' | sort | tee -a "$LOG_FILE"

    log ""
    log "Disk usage on backup volume:"
    df -h "$BACKUP_DIR" | tee -a "$LOG_FILE"
}

# =============================================================================
# MAIN
# =============================================================================

main() {
    # Ensure log directory exists
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE"

    log "============================================================"
    log "=== backup.sh started ==="
    log "============================================================"

    preflight_checks
    pre_backup_server_control
    create_backup
    post_backup_server_control
    enforce_retention
    verify_backup
    log_summary

    log ""
    log "=== Backup completed successfully: $ARCHIVE_NAME ==="
}

main "$@"
