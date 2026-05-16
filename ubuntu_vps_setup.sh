#!/usr/bin/env bash
# =============================================================================
# ubuntu_vps_setup.sh
# =============================================================================
# PURPOSE:
#   Initial hardening and provisioning of a fresh Ubuntu 24.04 VPS.
#   - System update/upgrade
#   - Create a sudo user with SSH key authentication
#   - Harden SSH (disable root login, password auth)
#   - Configure UFW firewall
#   - Install and configure Fail2Ban
#   - Enable unattended security upgrades
#   - Create a swap file
#   - Install essential utilities
#   - Verify all services at the end
#
# USAGE:
#   Run as root on a fresh Ubuntu 24.04 VPS:
#     curl -O https://yourhost/ubuntu_vps_setup.sh
#     chmod +x ubuntu_vps_setup.sh
#     sudo bash ubuntu_vps_setup.sh
#
#   Or with environment variable overrides:
#     NEW_USER=deploy SSH_PUBLIC_KEY="ssh-ed25519 AAAA..." sudo -E bash ubuntu_vps_setup.sh
#
# SECURITY NOTES:
#   - SSH password authentication will be DISABLED after this script runs.
#     Ensure your SSH public key is correct before running, or you will be
#     locked out of the server.
#   - Root SSH login will be DISABLED.
#   - Only ports 22 (SSH), 80 (HTTP), 443 (HTTPS) are opened by default.
#     Adjust ALLOWED_PORTS to match your needs.
#   - Fail2Ban protects against brute-force login attempts.
#
# VERIFICATION COMMANDS (run after script):
#   systemctl status ssh
#   systemctl status ufw
#   systemctl status fail2ban
#   systemctl status unattended-upgrades
#   ufw status verbose
#   swapon --show
#   id <NEW_USER>
#
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# =============================================================================
# CONFIGURATION — Edit these values before running
# =============================================================================

# The non-root sudo user to create
NEW_USER="${NEW_USER:-devops}"

# The SSH public key for the new user (REQUIRED — paste your full public key here)
# Example: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... user@host"
SSH_PUBLIC_KEY="${SSH_PUBLIC_KEY:-}"

# SSH port (default 22; change to reduce automated scans)
SSH_PORT="${SSH_PORT:-22}"

# Firewall: space-separated list of TCP ports to allow (besides SSH)
ALLOWED_PORTS="${ALLOWED_PORTS:-80,443}"

# Swap file configuration
SWAP_SIZE="${SWAP_SIZE:-2G}"         # e.g. 2G, 4G
SWAP_FILE="${SWAP_FILE:-/swapfile}"
SWAPPINESS="${SWAPPINESS:-10}"       # Lower = use swap less aggressively

# Timezone
TIMEZONE="${TIMEZONE:-UTC}"

# Log file for this script
LOG_FILE="/var/log/vps_setup.log"

# =============================================================================
# COLOUR HELPERS
# =============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Colour

log()     { echo -e "${GREEN}[INFO]${NC}  $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
error()   { echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
section() { echo -e "\n${CYAN}========== $* ==========${NC}" | tee -a "$LOG_FILE"; }

# =============================================================================
# PRE-FLIGHT CHECKS
# =============================================================================

preflight_checks() {
    section "Pre-flight Checks"

    # Must be root
    if [[ "$EUID" -ne 0 ]]; then
        error "This script must be run as root. Use: sudo bash $0"
        exit 1
    fi

    # Must be Ubuntu 24.04
    if ! grep -q "Ubuntu 24" /etc/os-release 2>/dev/null; then
        warn "This script is designed for Ubuntu 24.04. Detected OS:"
        grep PRETTY_NAME /etc/os-release || true
        warn "Continuing anyway, but some commands may fail."
    fi

    # SSH public key must be provided
    if [[ -z "$SSH_PUBLIC_KEY" ]]; then
        error "SSH_PUBLIC_KEY is not set. Set it before running this script."
        error "Example: SSH_PUBLIC_KEY='ssh-ed25519 AAAA...' sudo -E bash $0"
        exit 1
    fi

    # Validate SSH key format (basic check)
    if ! echo "$SSH_PUBLIC_KEY" | grep -qE '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|sk-ssh-ed25519) '; then
        error "SSH_PUBLIC_KEY does not appear to be a valid public key."
        error "Expected format: 'ssh-ed25519 AAAA... comment'"
        exit 1
    fi

    log "Pre-flight checks passed."
    log "New user    : $NEW_USER"
    log "SSH port    : $SSH_PORT"
    log "Swap size   : $SWAP_SIZE"
    log "Timezone    : $TIMEZONE"
}

# =============================================================================
# STEP 1 — SYSTEM UPDATE & UPGRADE
# =============================================================================

system_update() {
    section "System Update & Upgrade"

    log "Setting timezone to $TIMEZONE..."
    timedatectl set-timezone "$TIMEZONE"

    log "Updating package lists..."
    DEBIAN_FRONTEND=noninteractive apt-get update -y

    log "Upgrading installed packages..."
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold"

    log "Removing unused packages..."
    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y
    apt-get clean

    log "System update complete."
}

# =============================================================================
# STEP 2 — INSTALL ESSENTIAL UTILITIES
# =============================================================================

install_utilities() {
    section "Installing Essential Utilities"

    PACKAGES=(
        curl
        wget
        git
        vim
        htop
        tree
        unzip
        net-tools
        dnsutils
        nmap
        ncdu
        lsof
        rsync
        screen
        tmux
        jq
        ca-certificates
        gnupg
	git
        lsb-release
        software-properties-common
        apt-transport-https
        ufw
        fail2ban
        unattended-upgrades
        apt-listchanges
        logrotate
        chrony
    )

    log "Installing packages: ${PACKAGES[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${PACKAGES[@]}"

    log "Enabling and starting chrony (NTP time sync)..."
    systemctl enable --now chrony

    log "Utilities installed."
}

# =============================================================================
# STEP 3 — CREATE SUDO USER WITH SSH KEY
# =============================================================================

create_sudo_user() {
    section "Creating Sudo User: $NEW_USER"

    # Create user only if it doesn't already exist (idempotent)
    if id "$NEW_USER" &>/dev/null; then
        warn "User '$NEW_USER' already exists. Skipping user creation."
    else
        log "Creating user '$NEW_USER'..."
        # --disabled-password: no password set, SSH-key only
        adduser --disabled-password --gecos "" "$NEW_USER"
        log "User '$NEW_USER' created."
    fi

    # Add to sudo group
    log "Adding '$NEW_USER' to sudo group..."
    usermod -aG sudo "$NEW_USER"

    # Allow sudo without password (optional — remove NOPASSWD for stricter setups)
    SUDOERS_FILE="/etc/sudoers.d/$NEW_USER"
    if [[ ! -f "$SUDOERS_FILE" ]]; then
        echo "$NEW_USER ALL=(ALL) NOPASSWD:ALL" > "$SUDOERS_FILE"
        chmod 0440 "$SUDOERS_FILE"
        log "Sudoers entry created: $SUDOERS_FILE"
    else
        warn "Sudoers entry already exists: $SUDOERS_FILE"
    fi

    # Set up SSH directory
    SSH_DIR="/home/$NEW_USER/.ssh"
    AUTH_KEYS="$SSH_DIR/authorized_keys"

    log "Configuring SSH directory for '$NEW_USER'..."
    install -d -m 700 -o "$NEW_USER" -g "$NEW_USER" "$SSH_DIR"

    # Append key only if not already present
    if ! grep -qF "$SSH_PUBLIC_KEY" "$AUTH_KEYS" 2>/dev/null; then
        echo "$SSH_PUBLIC_KEY" >> "$AUTH_KEYS"
        log "SSH public key added to $AUTH_KEYS"
    else
        warn "SSH public key already present in $AUTH_KEYS"
    fi

    # Fix permissions
    chmod 600 "$AUTH_KEYS"
    chown -R "$NEW_USER:$NEW_USER" "$SSH_DIR"

    log "Sudo user '$NEW_USER' configured successfully."
}

# =============================================================================
# STEP 4 — HARDEN SSH CONFIGURATION
# =============================================================================

harden_ssh() {
    section "Hardening SSH Configuration"

    SSH_CONFIG="/etc/ssh/sshd_config"

    # Back up original config (idempotent: only once)
    if [[ ! -f "${SSH_CONFIG}.original" ]]; then
        cp "$SSH_CONFIG" "${SSH_CONFIG}.original"
        log "Backed up SSH config to ${SSH_CONFIG}.original"
    fi

    # Write a drop-in hardening file (Ubuntu 24.04 supports /etc/ssh/sshd_config.d/)
    DROPINFILE="/etc/ssh/sshd_config.d/99-hardening.conf"

    log "Writing SSH hardening config to $DROPINFILE..."
    cat > "$DROPINFILE" << EOF
# ============================================================
# SSH Hardening — managed by ubuntu_vps_setup.sh
# ============================================================

Port $SSH_PORT

# Authentication
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
ChallengeResponseAuthentication no
UsePAM yes

# Restrictions
PermitEmptyPasswords no
MaxAuthTries 4
MaxSessions 5
LoginGraceTime 30

# Forwarding (disable what you don't need)
AllowAgentForwarding no
AllowTcpForwarding no
X11Forwarding no
GatewayPorts no
PermitTunnel no

# Show banner and log level
PrintLastLog yes
LogLevel VERBOSE

# Keep alive — prevent dropped connections
ClientAliveInterval 300
ClientAliveCountMax 2
EOF

    log "SSH hardening config written."

    # Validate the config before restarting
    log "Validating SSH configuration..."
    if ! sshd -t; then
        error "SSH configuration test FAILED. Check $DROPINFILE"
        error "Restoring original config..."
        cp "${SSH_CONFIG}.original" "$SSH_CONFIG"
        exit 1
    fi

    log "SSH config valid. Restarting SSH service..."
    systemctl restart ssh

    log "SSH hardened on port $SSH_PORT."
    warn "IMPORTANT: Password authentication is now DISABLED."
    warn "IMPORTANT: Root SSH login is now DISABLED."
    warn "Ensure you can log in as '$NEW_USER' with your SSH key before closing this session!"
}

# =============================================================================
# STEP 5 — CONFIGURE UFW FIREWALL
# =============================================================================

configure_ufw() {
    section "Configuring UFW Firewall"

    log "Resetting UFW to defaults..."
    ufw --force reset

    log "Setting default policies (deny incoming, allow outgoing)..."
    ufw default deny incoming
    ufw default allow outgoing

    log "Allowing SSH on port $SSH_PORT..."
    ufw allow "$SSH_PORT/tcp" comment "SSH"

    # Allow additional ports
    for port in $ALLOWED_PORTS; do
        log "Allowing port $port/tcp..."
        ufw allow "$port/tcp" comment "Custom allow"
    done

    # Rate-limit SSH to protect against brute force (works alongside Fail2Ban)
    log "Applying rate limit to SSH port $SSH_PORT..."
    ufw limit "$SSH_PORT/tcp" comment "SSH rate limit"

    log "Enabling UFW..."
    ufw --force enable

    log "UFW configured."
    ufw status verbose | tee -a "$LOG_FILE"
}

# =============================================================================
# STEP 6 — CONFIGURE FAIL2BAN
# =============================================================================

configure_fail2ban() {
    section "Configuring Fail2Ban"

    F2B_LOCAL="/etc/fail2ban/jail.local"

    # Write local config only if it doesn't exist (preserves manual changes)
    if [[ -f "$F2B_LOCAL" ]]; then
        warn "Fail2Ban jail.local already exists. Skipping write."
    else
        log "Writing Fail2Ban jail.local..."
        cat > "$F2B_LOCAL" << EOF
# ============================================================
# Fail2Ban local configuration — managed by ubuntu_vps_setup.sh
# ============================================================

[DEFAULT]
# Ban duration (seconds). 3600 = 1 hour
bantime  = 3600

# Time window to count failures (seconds)
findtime = 600

# Number of failures before ban
maxretry = 5

# Use systemd backend for Ubuntu 24.04
backend = systemd

# Send email alerts (requires a configured MTA — set to empty to disable)
destemail =
sendername = Fail2Ban
mta = sendmail
action = %(action_)s

# ---- SSH jail ----
[sshd]
enabled  = true
port     = $SSH_PORT
logpath  = %(sshd_log)s
backend  = %(sshd_backend)s
maxretry = 4
bantime  = 7200
EOF
        log "Fail2Ban jail.local written."
    fi

    log "Enabling and starting Fail2Ban..."
    systemctl enable fail2ban
    systemctl restart fail2ban

    log "Fail2Ban configured."
}

# =============================================================================
# STEP 7 — ENABLE UNATTENDED SECURITY UPGRADES
# =============================================================================

configure_unattended_upgrades() {
    section "Configuring Unattended Upgrades"

    # Ensure the package is installed (already done in install_utilities)
    dpkg-reconfigure -plow unattended-upgrades <<< "yes" 2>/dev/null || true

    AUTO_UPGRADES="/etc/apt/apt.conf.d/20auto-upgrades"
    log "Writing auto-upgrade config..."
    cat > "$AUTO_UPGRADES" << EOF
// Auto-upgrades — managed by ubuntu_vps_setup.sh
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::CleanInterval "1";
EOF

    UNATTENDED_CONF="/etc/apt/apt.conf.d/50unattended-upgrades"
    # Only write if not already customised
    if ! grep -q "ubuntu_vps_setup" "$UNATTENDED_CONF" 2>/dev/null; then
        log "Configuring unattended-upgrades policy..."
        cat > "$UNATTENDED_CONF" << 'EOF'
// Unattended-upgrades policy — managed by ubuntu_vps_setup.sh
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}";
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};

// Remove unused kernel packages automatically
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";

// Remove unused dependencies automatically
Unattended-Upgrade::Remove-Unused-Dependencies "true";

// Reboot automatically if required (e.g. kernel updates) at 3am
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Automatic-Reboot-Time "03:00";

// Log to syslog
Unattended-Upgrade::SyslogEnable "true";
EOF
    else
        warn "Unattended-upgrades already configured. Skipping."
    fi

    systemctl enable unattended-upgrades
    systemctl start unattended-upgrades

    log "Unattended upgrades configured."
}

# =============================================================================
# STEP 8 — CREATE SWAP FILE
# =============================================================================

create_swapfile() {
    section "Creating Swap File ($SWAP_SIZE)"

    if swapon --show | grep -q "$SWAP_FILE"; then
        warn "Swap file $SWAP_FILE already active. Skipping creation."
        return 0
    fi

    if [[ -f "$SWAP_FILE" ]]; then
        warn "Swap file $SWAP_FILE exists but is not active. Activating..."
    else
        log "Allocating $SWAP_SIZE swap file at $SWAP_FILE..."
        fallocate -l "$SWAP_SIZE" "$SWAP_FILE"

        log "Setting swap file permissions (root-only)..."
        chmod 600 "$SWAP_FILE"

        log "Formatting as swap..."
        mkswap "$SWAP_FILE"
    fi

    log "Enabling swap..."
    swapon "$SWAP_FILE"

    # Make permanent across reboots
    if ! grep -q "$SWAP_FILE" /etc/fstab; then
        echo "$SWAP_FILE none swap sw 0 0" >> /etc/fstab
        log "Added swap entry to /etc/fstab."
    fi

    # Tune swappiness (lower = RAM preferred over swap)
    log "Setting swappiness to $SWAPPINESS..."
    sysctl -w vm.swappiness="$SWAPPINESS"

    # Persist swappiness across reboots
    if ! grep -q "vm.swappiness" /etc/sysctl.conf; then
        echo "vm.swappiness=$SWAPPINESS" >> /etc/sysctl.conf
    else
        sed -i "s/^vm.swappiness=.*/vm.swappiness=$SWAPPINESS/" /etc/sysctl.conf
    fi

    log "Swap file created and enabled."
    swapon --show | tee -a "$LOG_FILE"
}

# =============================================================================
# STEP 9 — KERNEL / SYSCTL HARDENING
# =============================================================================

harden_sysctl() {
    section "Kernel Hardening (sysctl)"

    SYSCTL_FILE="/etc/sysctl.d/99-hardening.conf"

    if [[ -f "$SYSCTL_FILE" ]]; then
        warn "$SYSCTL_FILE already exists. Skipping."
        return 0
    fi

    log "Writing kernel hardening parameters to $SYSCTL_FILE..."
    cat > "$SYSCTL_FILE" << 'EOF'
# ============================================================
# Kernel hardening — managed by ubuntu_vps_setup.sh
# ============================================================

# Disable IP source routing (prevents IP spoofing)
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0

# Disable ICMP redirects
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0

# Enable SYN flood protection
net.ipv4.tcp_syncookies = 1

# Disable packet forwarding (not a router)
net.ipv4.ip_forward = 0

# Ignore ICMP broadcast requests
net.ipv4.icmp_echo_ignore_broadcasts = 1

# Protect against time-wait assassination hazards
net.ipv4.tcp_rfc1337 = 1

# Log suspicious packets (martians)
net.ipv4.conf.all.log_martians = 1

# Randomise memory layout (ASLR)
kernel.randomize_va_space = 2

# Restrict dmesg to root
kernel.dmesg_restrict = 1

# Restrict kernel pointers
kernel.kptr_restrict = 2
EOF

    sysctl --system | tee -a "$LOG_FILE"
    log "Kernel hardening applied."
}

# =============================================================================
# STEP 10 — VERIFY ALL SERVICES
# =============================================================================

verify_services() {
    section "Verifying Services"

    SERVICES=(ssh ufw fail2ban unattended-upgrades chrony)
    ALL_OK=true

    for svc in "${SERVICES[@]}"; do
        if systemctl is-active --quiet "$svc"; then
            log "  ✔ $svc is active"
        else
            error "  ✘ $svc is NOT active"
            ALL_OK=false
        fi
    done

    log ""
    log "Swap status:"
    swapon --show | tee -a "$LOG_FILE"

    log ""
    log "UFW status:"
    ufw status verbose | tee -a "$LOG_FILE"

    log ""
    log "Disk usage:"
    df -h / | tee -a "$LOG_FILE"

    log ""
    if [[ "$ALL_OK" == true ]]; then
        log "✔ All services are running correctly."
    else
        error "✘ One or more services failed. Review the log: $LOG_FILE"
        exit 1
    fi
}

# =============================================================================
# MAIN — Run all steps in order
# =============================================================================

main() {
    # Ensure log file exists and is root-owned
    touch "$LOG_FILE"
    chmod 640 "$LOG_FILE"

    log "=== ubuntu_vps_setup.sh started ==="
    log "Log file: $LOG_FILE"

    preflight_checks
    system_update
    install_utilities
    create_sudo_user
    harden_ssh
    configure_ufw
    configure_fail2ban
    configure_unattended_upgrades
    create_swapfile
    harden_sysctl
    verify_services

    section "Setup Complete"
    log "VPS provisioning finished successfully."
    log ""
    log "Next steps:"
    log "  1. Open a NEW terminal and test SSH login as '$NEW_USER' BEFORE closing this session."
    log "     ssh -p $SSH_PORT $NEW_USER@<YOUR_SERVER_IP>"
    log "  2. Review the full setup log: $LOG_FILE"
    log "  3. Run 'ufw status verbose' to confirm firewall rules."
    log "  4. Run 'fail2ban-client status sshd' to verify Fail2Ban."
    log ""
    warn "DO NOT close this session until you have confirmed SSH access works!"
}

main "$@"
