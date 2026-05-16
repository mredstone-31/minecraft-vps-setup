# Minecraft VPS Setup

Automated Bash scripts for secure Ubuntu VPS provisioning and Minecraft server deployment.

Built for self-hosted Minecraft servers on cloud VPS providers like Linode, Oracle Cloud, Hetzner, and DigitalOcean.

---

# Features

## Ubuntu VPS Hardening
- System updates and upgrades
- Non-root sudo user creation
- SSH key authentication
- Disable root login
- Disable password authentication
- UFW firewall configuration
- Fail2Ban protection
- Automatic security updates
- Swap setup

## Minecraft Server Deployment
- Java installation
- Paper/Purpur Minecraft server setup
- Systemd service creation
- Automatic server startup
- Basic optimization

## Backups
- Automated Minecraft server backups
- Backup directory creation
- Easy restoration workflow

---

# Scripts

## ubuntu_vps_setup.sh
Initial Ubuntu VPS provisioning and security hardening.

## minecraft_setup.sh
Installs and configures a Minecraft server.

## backup.sh
Creates backups for Minecraft server data.

---

# Requirements

- Ubuntu 24.04
- Root SSH access
- SSH public key

---

# Usage

## Clone repository

```bash
git clone https://github.com/mredstone-31/minecraft-vps-setup.git
cd minecraft-vps-setup
```

## Run Ubuntu VPS setup

```bash
sudo bash ubuntu_vps_setup.sh
```

## Run Minecraft setup

```bash
sudo bash minecraft_setup.sh
```

---

# Screenshots

See the screenshots folder for setup examples and service status outputs.

---

# Disclaimer

These scripts are intended for learning, self-hosting, and automation purposes.
Always review scripts before running them on production systems.
