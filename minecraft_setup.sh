#!/usr/bin/env bash
# =============================================================================
# minecraft_setup.sh
# =============================================================================
# PURPOSE:
#   Provision a production-ready PaperMC Minecraft server on Ubuntu 24.04.
#   - Installs Java (Eclipse Temurin)
#   - Creates a dedicated 'minecraft' system user (no login shell)
#   - Downloads and configures the latest PaperMC server JAR
#   - Accepts EULA automatically
#   - Applies production-grade JVM flags (Aikar's flags)
#   - Creates a systemd service for auto-start on reboot
#   - Configures backup directory
#   - Opens the Minecraft port in UFW
#
# USAGE:
#   sudo bash minecraft_setup.sh
#
#   Customise via environment variables:
#     MC_VERSION=1.21.1 MC_PORT=25565 sudo -E bash minecraft_setup.sh
#
# SECURITY NOTES:
#   - The server runs as an unprivileged 'minecraft' system account.
#   - The systemd service runs with strict sandboxing (NoNewPrivileges,
#     ProtectSystem, PrivateTmp, etc.).
#   - Only the MC_PORT is opened in UFW. RCON is disabled by default.
#   - Do not run the server as root.
#
# VERIFICATION COMMANDS (run after script):
#   systemctl status minecraft
#   journalctl -u minecraft -f
#   ss -tlnp | grep :25565
#   ufw status verbose
#   java -version
#
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# =============================================================================
# CONFIGURATION
# =============================================================================

# Minecraft server version (must match a PaperMC release)
MC_VERSION="${MC_VERSION:-1.21.4}"

# PaperMC build number — "latest" will query the API for the newest build
MC_PAPER_BUILD="${MC_PAPER_BUILD:-latest}"

# Minecraft network port (default 25565)
MC_PORT="${MC_PORT:-25565}"

# Dedicated system user for the server process
MC_USER="${MC_USER:-minecraft}"

# Installation directory
MC_DIR="${MC_DIR:-/opt/minecraft}"

# Directory for world backups
MC_BACKUP_DIR="${MC_BACKUP_DIR:-/opt/minecraft/backups}"

# Amount of RAM to allocate to the server (in MB)
# Aikar's flags work best with at least 4096 MB
MC_RAM_MB="${MC_RAM_MB:-512}"

# Server operator (admin) username — leave empty to skip
MC_OP_USERNAME="${MC_OP_USERNAME:-}"

# Accept EULA automatically (required to run a Minecraft server)
MC_ACCEPT_EULA="${MC_ACCEPT_EULA:-true}"

# Java version (Temurin)
JAVA_VERSION="${JAVA_VERSION:-21}"

# PaperMC API base URL
PAPERMC_API="https://api.papermc.io/v2"

# Log file
LOG_FILE="/var/log/minecraft_setup.log"

# =============================================================================
# COLOUR HELPERS
# =============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log()     { echo -e "${GREEN}[INFO]${NC}  $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
error()   { echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
section() { echo -e "\n${CYAN}========== $* ==========${NC}" | tee -a "$LOG_FILE"; }

# =============================================================================
# PRE-FLIGHT CHECKS
# =============================================================================

preflight_checks() {
    section "Pre-flight Checks"

    if [[ "$EUID" -ne 0 ]]; then
        error "This script must be run as root. Use: sudo bash $0"
        exit 1
    fi

    if ! grep -q "Ubuntu 24" /etc/os-release 2>/dev/null; then
        warn "Designed for Ubuntu 24.04. Detected:"
        grep PRETTY_NAME /etc/os-release || true
    fi

    # Check internet access
    if ! curl -fsSL --max-time 10 https://api.papermc.io >/dev/null 2>&1; then
        error "Cannot reach PaperMC API. Check internet connectivity."
        exit 1
    fi

    # Verify MC_VERSION exists in PaperMC API
    log "Verifying Minecraft version $MC_VERSION exists in PaperMC..."
    local versions_json
    versions_json=$(curl -fsSL "$PAPERMC_API/projects/paper")
    if ! echo "$versions_json" | grep -q "\"$MC_VERSION\""; then
        error "Minecraft version '$MC_VERSION' not found in PaperMC API."
        error "Available versions:"
        echo "$versions_json" | grep -o '"[0-9][^"]*"' | tail -10
        exit 1
    fi

    log "Version $MC_VERSION is available."

    log "Configuration:"
    log "  MC Version   : $MC_VERSION"
    log "  MC Port      : $MC_PORT"
    log "  Install Dir  : $MC_DIR"
    log "  RAM          : ${MC_RAM_MB}MB"
    log "  System User  : $MC_USER"
}

# =============================================================================
# STEP 1 — INSTALL JAVA (ECLIPSE TEMURIN)
# =============================================================================

install_java() {
    section "Installing Java $JAVA_VERSION (Eclipse Temurin)"

    # Check if the correct Java version is already installed
    if java -version 2>&1 | grep -q "version \"$JAVA_VERSION"; then
        warn "Java $JAVA_VERSION already installed. Skipping."
        java -version 2>&1 | tee -a "$LOG_FILE"
        return 0
    fi

    log "Adding Eclipse Temurin APT repository..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y wget apt-transport-https gnupg

    # Import Adoptium GPG key
    local GPG_KEY="/etc/apt/keyrings/adoptium.gpg"
    install -m 0755 -d /etc/apt/keyrings
    wget -qO- https://packages.adoptium.net/artifactory/api/gpg/key/public \
        | gpg --dearmor > "$GPG_KEY"
    chmod a+r "$GPG_KEY"

    # Add repository
    local CODENAME
    CODENAME=$(. /etc/os-release && echo "$VERSION_CODENAME")
    echo "deb [signed-by=$GPG_KEY] https://packages.adoptium.net/artifactory/deb $CODENAME main" \
        > /etc/apt/sources.list.d/adoptium.list

    log "Updating package lists..."
    DEBIAN_FRONTEND=noninteractive apt-get update -y

    log "Installing temurin-${JAVA_VERSION}-jdk..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y "temurin-${JAVA_VERSION}-jdk"

    log "Java installed:"
    java -version 2>&1 | tee -a "$LOG_FILE"
}

# =============================================================================
# STEP 2 — CREATE MINECRAFT SYSTEM USER
# =============================================================================

create_minecraft_user() {
    section "Creating Minecraft System User: $MC_USER"

    if id "$MC_USER" &>/dev/null; then
        warn "User '$MC_USER' already exists. Skipping creation."
    else
        log "Creating system user '$MC_USER'..."
        # --system           : system account (no home directory login)
        # --shell /usr/sbin/nologin : cannot log in interactively
        # --home-dir        : set the home directory to MC_DIR
        useradd \
            --system \
            --shell /usr/sbin/nologin \
            --home-dir "$MC_DIR" \
            --create-home \
            "$MC_USER"
        log "System user '$MC_USER' created."
    fi
}

# =============================================================================
# STEP 3 — CREATE DIRECTORY STRUCTURE
# =============================================================================

create_directories() {
    section "Creating Directory Structure"

    local DIRS=(
        "$MC_DIR"
        "$MC_DIR/config"
        "$MC_DIR/plugins"
        "$MC_DIR/worlds"
        "$MC_BACKUP_DIR"
        "/var/log/minecraft"
    )

    for dir in "${DIRS[@]}"; do
        if [[ -d "$dir" ]]; then
            log "  Directory exists: $dir"
        else
            log "  Creating: $dir"
            mkdir -p "$dir"
        fi
    done

    # Set ownership
    chown -R "$MC_USER:$MC_USER" "$MC_DIR"
    chown -R "$MC_USER:$MC_USER" "/var/log/minecraft"
    # Backups are readable by root/admin as well
    chown -R root:"$MC_USER" "$MC_BACKUP_DIR"
    chmod 775 "$MC_BACKUP_DIR"

    log "Directory structure created."
}

# =============================================================================
# STEP 4 — DOWNLOAD PAPERMC JAR
# =============================================================================

download_papermc() {
    section "Downloading PaperMC $MC_VERSION"

    local BUILD="$MC_PAPER_BUILD"

    # Resolve 'latest' to an actual build number
    if [[ "$BUILD" == "latest" ]]; then
        log "Fetching latest build number for $MC_VERSION..."
        local BUILDS_JSON
        BUILDS_JSON=$(curl -fsSL "$PAPERMC_API/projects/paper/versions/$MC_VERSION/builds")

        # Use python3 for reliable JSON parsing (avoids brittle grep on varying whitespace)
        BUILD=$(echo "$BUILDS_JSON" | python3 -c "
import sys, json
builds = json.load(sys.stdin).get('builds', [])
if not builds:
    raise SystemExit('No builds found for this version')
print(builds[-1]['build'])
")
        if [[ -z "$BUILD" ]]; then
            error "Failed to resolve latest build number for $MC_VERSION."
            exit 1
        fi
        log "Latest build: $BUILD"
    fi

    local JAR_NAME="paper-${MC_VERSION}-${BUILD}.jar"
    local DOWNLOAD_URL="$PAPERMC_API/projects/paper/versions/$MC_VERSION/builds/$BUILD/downloads/$JAR_NAME"
    local TARGET_JAR="$MC_DIR/server.jar"

    if [[ -f "$TARGET_JAR" ]]; then
        warn "server.jar already exists at $TARGET_JAR."
        warn "To re-download, remove it and re-run this script."
        return 0
    fi

    # Fetch expected SHA256 from the PaperMC API before downloading
    log "Fetching expected SHA256 checksum..."
    local EXPECTED_SHA256
    EXPECTED_SHA256=$(curl -fsSL "$PAPERMC_API/projects/paper/versions/$MC_VERSION/builds/$BUILD" \
        | python3 -c "
import sys, json
data = json.load(sys.stdin)
print(data['downloads']['application']['sha256'])
")
    if [[ -z "$EXPECTED_SHA256" ]]; then
        error "Could not retrieve expected SHA256 from PaperMC API."
        exit 1
    fi
    log "Expected SHA256: $EXPECTED_SHA256"

    log "Downloading PaperMC from:"
    log "  $DOWNLOAD_URL"

    # Write curl HTTP response code to a temp file so we can inspect it
    local HTTP_CODE
    HTTP_CODE=$(curl -sSL --retry 3 --retry-delay 5 \
        --write-out "%{http_code}" \
        -o "$TARGET_JAR" "$DOWNLOAD_URL")

    # Check HTTP status explicitly (curl -f suppresses the body on error; we want it for diagnostics)
    if [[ "$HTTP_CODE" != "200" ]]; then
        error "Download failed: HTTP $HTTP_CODE from PaperMC CDN."
        error "Response body (first 500 chars):"
        head -c 500 "$TARGET_JAR" | tee -a "$LOG_FILE" || true
        rm -f "$TARGET_JAR"
        exit 1
    fi

    # Sanity-check file size — a real PaperMC JAR is always several MB
    local FILE_SIZE
    FILE_SIZE=$(stat -c%s "$TARGET_JAR" 2>/dev/null || echo 0)
    log "Downloaded file size: ${FILE_SIZE} bytes"
    if [[ "$FILE_SIZE" -lt 1048576 ]]; then   # less than 1 MB → definitely wrong
        error "Downloaded file is only ${FILE_SIZE} bytes — expected a ~50 MB JAR."
        error "This usually means a proxy or firewall intercepted the request."
        error "File content (first 500 chars):"
        head -c 500 "$TARGET_JAR" | tee -a "$LOG_FILE" || true
        rm -f "$TARGET_JAR"
        exit 1
    fi

    # SHA256 is the authoritative check — run it before the file-type heuristic
    log "Verifying SHA256 checksum..."
    local ACTUAL_SHA256
    ACTUAL_SHA256=$(sha256sum "$TARGET_JAR" | awk '{print $1}')
    if [[ "$EXPECTED_SHA256" != "$ACTUAL_SHA256" ]]; then
        error "SHA256 mismatch — the downloaded file is corrupt or was intercepted."
        error "  Expected : $EXPECTED_SHA256"
        error "  Actual   : $ACTUAL_SHA256"
        error "  File type: $(file "$TARGET_JAR")"
        error "  Size     : ${FILE_SIZE} bytes"
        rm -f "$TARGET_JAR"
        exit 1
    fi
    log "SHA256 verified ✔"

    # Belt-and-suspenders: confirm archive magic bytes (Ubuntu 24.04 reports
    # PaperMC JARs as "Java archive data (JAR)" rather than "Zip archive")
    if ! file "$TARGET_JAR" | grep -qE "Zip archive|Java archive"; then
        error "SHA256 matched but file does not appear to be a JAR/ZIP archive."
        error "  file output: $(file "$TARGET_JAR")"
        rm -f "$TARGET_JAR"
        exit 1
    fi

    chown "$MC_USER:$MC_USER" "$TARGET_JAR"
    chmod 640 "$TARGET_JAR"

    log "PaperMC $MC_VERSION (build $BUILD) downloaded to $TARGET_JAR"

    # Store version info for reference
    echo "$MC_VERSION build $BUILD" > "$MC_DIR/.server_version"
    chown "$MC_USER:$MC_USER" "$MC_DIR/.server_version"
}

# =============================================================================
# STEP 5 — ACCEPT EULA
# =============================================================================

accept_eula() {
    section "EULA Configuration"

    local EULA_FILE="$MC_DIR/eula.txt"

    if [[ "$MC_ACCEPT_EULA" != "true" ]]; then
        warn "MC_ACCEPT_EULA is not set to 'true'."
        warn "You must accept the Minecraft EULA to run the server."
        warn "Set MC_ACCEPT_EULA=true and re-run, or edit $EULA_FILE manually."
        # Create the eula.txt with eula=false so the operator must manually accept
        echo -e "# Minecraft EULA\n# https://aka.ms/MinecraftEULA\neula=false" > "$EULA_FILE"
        chown "$MC_USER:$MC_USER" "$EULA_FILE"
        return 0
    fi

    log "Accepting Minecraft EULA..."
    log "By setting MC_ACCEPT_EULA=true you agree to the Minecraft EULA:"
    log "  https://aka.ms/MinecraftEULA"

    cat > "$EULA_FILE" << EOF
# Minecraft End User License Agreement
# https://aka.ms/MinecraftEULA
# By setting eula=true you indicate your agreement to the Minecraft EULA.
eula=true
EOF

    chown "$MC_USER:$MC_USER" "$EULA_FILE"
    log "EULA accepted."
}

# =============================================================================
# STEP 6 — WRITE SERVER.PROPERTIES (BASELINE CONFIG)
# =============================================================================

write_server_properties() {
    section "Writing server.properties"

    local PROPS_FILE="$MC_DIR/server.properties"

    if [[ -f "$PROPS_FILE" ]]; then
        warn "server.properties already exists. Skipping write."
        warn "Edit $PROPS_FILE to change server settings."
        return 0
    fi

    log "Writing baseline server.properties..."
    cat > "$PROPS_FILE" << EOF
# ============================================================
# Minecraft Server Properties — managed by minecraft_setup.sh
# ============================================================

server-port=$MC_PORT
max-players=20
online-mode=true
white-list=false
gamemode=survival
difficulty=normal
level-name=world
motd=Welcome to the Minecraft Server
view-distance=10
simulation-distance=8
max-world-size=29999984

# RCON (remote console) — DISABLED by default for security
enable-rcon=false
rcon.password=
rcon.port=25575

# Performance
network-compression-threshold=256
entity-broadcast-range-percentage=100

# Logging
log-ips=true
EOF

    chown "$MC_USER:$MC_USER" "$PROPS_FILE"
    log "server.properties written."
}

# =============================================================================
# STEP 7 — CREATE STARTUP SCRIPT WITH JVM FLAGS
# =============================================================================

create_startup_script() {
    section "Creating Startup Script"

    local STARTUP_SCRIPT="$MC_DIR/start.sh"

    log "Writing startup script with Aikar's optimised JVM flags..."

    # Aikar's JVM flags: https://aikar.co/2018/07/02/tuning-the-jvm-g1gc-garbage-collector-flags-for-minecraft/
    # These flags significantly improve performance and reduce GC pause times.
    cat > "$STARTUP_SCRIPT" << EOF
#!/usr/bin/env bash
# =============================================================
# Minecraft Server Startup Script
# JVM: Aikar's G1GC optimisation flags
# RAM: ${MC_RAM_MB}MB heap
# =============================================================

set -euo pipefail

MC_DIR="$MC_DIR"
MC_JAR="\$MC_DIR/server.jar"
MC_RAM="${MC_RAM_MB}"

cd "\$MC_DIR"

exec java \\
    -Xms\${MC_RAM}M \\
    -Xmx\${MC_RAM}M \\
    -XX:+UseG1GC \\
    -XX:+ParallelRefProcEnabled \\
    -XX:MaxGCPauseMillis=200 \\
    -XX:+UnlockExperimentalVMOptions \\
    -XX:+DisableExplicitGC \\
    -XX:+AlwaysPreTouch \\
    -XX:G1NewSizePercent=30 \\
    -XX:G1MaxNewSizePercent=40 \\
    -XX:G1HeapRegionSize=8M \\
    -XX:G1ReservePercent=20 \\
    -XX:G1HeapWastePercent=5 \\
    -XX:G1MixedGCCountTarget=4 \\
    -XX:InitiatingHeapOccupancyPercent=15 \\
    -XX:G1MixedGCLiveThresholdPercent=90 \\
    -XX:G1RSetUpdatingPauseTimePercent=5 \\
    -XX:SurvivorRatio=32 \\
    -XX:+PerfDisableSharedMem \\
    -XX:MaxTenuringThreshold=1 \\
    -Dusing.aikars.flags=https://mcflags.emc.gs \\
    -Daikars.new.flags=true \\
    -jar "\$MC_JAR" \\
    --nogui \\
    "\$@"
EOF

    chmod 750 "$STARTUP_SCRIPT"
    chown "$MC_USER:$MC_USER" "$STARTUP_SCRIPT"

    log "Startup script written: $STARTUP_SCRIPT"
}

# =============================================================================
# STEP 8 — CREATE SYSTEMD SERVICE
# =============================================================================

create_systemd_service() {
    section "Creating systemd Service"

    local SERVICE_FILE="/etc/systemd/system/minecraft.service"

    if [[ -f "$SERVICE_FILE" ]]; then
        warn "systemd service already exists at $SERVICE_FILE. Skipping write."
    else
        log "Writing systemd service file..."
        cat > "$SERVICE_FILE" << EOF
# ============================================================
# Minecraft Server systemd Service
# Managed by minecraft_setup.sh
# ============================================================

[Unit]
Description=PaperMC Minecraft Server ($MC_VERSION)
Documentation=https://docs.papermc.io
After=network.target
Wants=network-online.target

[Service]
Type=simple
User=$MC_USER
Group=$MC_USER
WorkingDirectory=$MC_DIR

# Start the server
ExecStart=$MC_DIR/start.sh

# Graceful shutdown: send 'stop' command to stdin
ExecStop=/bin/bash -c 'kill -SIGTERM \$MAINPID'

# Restart on failure (not on clean stop)
Restart=on-failure
RestartSec=30s
TimeoutStartSec=120s
TimeoutStopSec=60s

# Log to journald
StandardOutput=journal
StandardError=journal
SyslogIdentifier=minecraft

# ---- Security hardening ----
NoNewPrivileges=true
ProtectSystem=strict
# Allow write access only to the server and log directories
ReadWritePaths=$MC_DIR /var/log/minecraft
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
MemoryDenyWriteExecute=false
RestrictRealtime=true

[Install]
WantedBy=multi-user.target
EOF

        log "systemd service file written: $SERVICE_FILE"
    fi

    log "Reloading systemd daemon..."
    systemctl daemon-reload

    log "Enabling Minecraft service (auto-start on reboot)..."
    systemctl enable minecraft

    log "Starting Minecraft service..."
    systemctl start minecraft

    log "Minecraft service started."
}

# =============================================================================
# STEP 9 — OPEN FIREWALL PORT
# =============================================================================

configure_firewall() {
    section "Configuring UFW for Minecraft (Port $MC_PORT)"

    if ! command -v ufw &>/dev/null; then
        warn "UFW is not installed. Install it with: apt-get install ufw"
        warn "Skipping firewall configuration."
        return 0
    fi

    if ufw status | grep -q "inactive"; then
        warn "UFW is inactive. Skipping firewall rule (enable UFW first)."
        return 0
    fi

    # Check if rule already exists (idempotent)
    if ufw status | grep -q "$MC_PORT/tcp"; then
        warn "UFW rule for port $MC_PORT/tcp already exists. Skipping."
    else
        log "Opening port $MC_PORT/tcp for Minecraft..."
        ufw allow "$MC_PORT/tcp" comment "Minecraft"
        log "Firewall rule added for port $MC_PORT/tcp."
    fi

    ufw status | grep "$MC_PORT" | tee -a "$LOG_FILE"
}

# =============================================================================
# STEP 10 — SET OP USER (OPTIONAL)
# =============================================================================

set_server_op() {
    section "Server Operator Configuration"

    if [[ -z "$MC_OP_USERNAME" ]]; then
        log "MC_OP_USERNAME not set. Skipping OP configuration."
        log "To add an operator later: Add the username to $MC_DIR/ops.json"
        return 0
    fi

    local OPS_FILE="$MC_DIR/ops.json"

    # ops.json is populated by the server itself on first run.
    # The safest approach is to add a placeholder and let the server handle it.
    log "MC_OP_USERNAME is set to '$MC_OP_USERNAME'."
    log "To grant operator status after the server first starts, run:"
    log "  /op $MC_OP_USERNAME (from Minecraft client or server console)"
    log ""
    log "For a running server, send commands via:"
    log "  systemctl status minecraft"
    log "  journalctl -u minecraft -f"
}

# =============================================================================
# STEP 11 — VERIFY INSTALLATION
# =============================================================================

verify_installation() {
    section "Verifying Installation"

    # Give the server 15 seconds to initialise before checking
    log "Waiting 15 seconds for server to initialise..."
    sleep 15

    if systemctl is-active --quiet minecraft; then
        log "✔ Minecraft service is running."
    else
        error "✘ Minecraft service is NOT running."
        log "Check logs with: journalctl -u minecraft -n 50"
        exit 1
    fi

    log ""
    log "Listening port check:"
    if ss -tlnp | grep -q ":$MC_PORT"; then
        log "✔ Server is listening on port $MC_PORT."
    else
        warn "Port $MC_PORT not yet open — the server may still be loading."
        warn "Wait a minute and check: ss -tlnp | grep :$MC_PORT"
    fi

    log ""
    log "Java version:"
    java -version 2>&1 | tee -a "$LOG_FILE"

    log ""
    log "Disk usage for $MC_DIR:"
    du -sh "$MC_DIR" | tee -a "$LOG_FILE"

    log ""
    log "Server version info:"
    cat "$MC_DIR/.server_version" 2>/dev/null | tee -a "$LOG_FILE" || true
}

# =============================================================================
# MAIN
# =============================================================================

main() {
    touch "$LOG_FILE"
    chmod 640 "$LOG_FILE"

    log "=== minecraft_setup.sh started ==="
    log "Log file: $LOG_FILE"

    preflight_checks
    install_java
    create_minecraft_user
    create_directories
    download_papermc
    accept_eula
    write_server_properties
    create_startup_script
    create_systemd_service
    configure_firewall
    set_server_op
    verify_installation

    section "Minecraft Server Setup Complete"
    log ""
    log "Server management commands:"
    log "  systemctl start   minecraft   # start the server"
    log "  systemctl stop    minecraft   # graceful stop"
    log "  systemctl restart minecraft   # restart"
    log "  systemctl status  minecraft   # check status"
    log "  journalctl -u minecraft -f    # follow live logs"
    log ""
    log "Important paths:"
    log "  Server directory  : $MC_DIR"
    log "  Server JAR        : $MC_DIR/server.jar"
    log "  Startup script    : $MC_DIR/start.sh"
    log "  server.properties : $MC_DIR/server.properties"
    log "  Backups           : $MC_BACKUP_DIR"
    log "  Log (setup)       : $LOG_FILE"
    log ""
    log "Next steps:"
    log "  1. Edit $MC_DIR/server.properties to customise your server."
    log "  2. Add plugins to $MC_DIR/plugins/"
    log "  3. Run backup.sh to back up your server regularly."
    log "  4. Monitor with: journalctl -u minecraft -f"
}

main "$@"
