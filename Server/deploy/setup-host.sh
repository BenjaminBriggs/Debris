#!/bin/sh
# Prepares a fresh Ubuntu server (24.04 LTS or later) to run Debris from this
# checkout. Run it as root; deploy/cloud-init.yaml does that on a new
# server's first boot. docs/deploy.md has the steps before and after.
#
# It installs Docker (Ubuntu's own packages, patched by Ubuntu) and Caddy
# (from Caddy's repository, its signing key checked), turns on a firewall
# that lets in only SSH and the web, turns on automatic security updates,
# and writes a starter Server/.env with its secrets generated.
#
# Safe to run again: it never replaces an existing .env, daemon.json or
# Caddyfile it didn't write.
set -eu

log() {
    echo "==> $*"
}

fail() {
    echo "setup-host: $*" >&2
    exit 1
}

[ "$(id -u)" -eq 0 ] || fail "run as root"
# shellcheck source=/dev/null
. /etc/os-release
[ "${ID:-}" = ubuntu ] && [ "${VERSION_ID%%.*}" -ge 24 ] ||
    fail "needs Ubuntu 24.04 or later, not ${PRETTY_NAME:-this system}"

server_dir="$(cd "$(dirname "$0")/.." && pwd)"
export DEBIAN_FRONTEND=noninteractive

log "Installing Docker, the firewall and automatic updates"
apt-get update -q
apt-get install -y -q docker.io docker-compose-v2 ufw unattended-upgrades \
    curl gnupg openssl git

log "Installing Caddy from its own repository"
caddy_fingerprint=65760C51EDEA2017CEA2CA15155B6D79CA56EA34
keyring=/usr/share/keyrings/caddy-stable-archive-keyring.gpg
if [ ! -s "$keyring" ]; then
    key="$(mktemp)"
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key -o "$key"
    found="$(gpg --show-keys --with-colons "$key" 2> /dev/null | awk -F: '/^fpr/ { print $10; exit }')"
    [ "$found" = "$caddy_fingerprint" ] ||
        fail "Caddy's signing key is ${found:-unreadable}, expected ${caddy_fingerprint}"
    gpg --batch --yes --dearmor -o "$keyring" "$key"
    rm -f "$key"
fi
echo "deb [signed-by=${keyring}] https://dl.cloudsmith.io/public/caddy/stable/deb/debian any-version main" \
    > /etc/apt/sources.list.d/caddy-stable.list
apt-get update -q
apt-get install -y -q caddy

log "Configuring Docker"
# live-restore keeps the containers running while an update restarts
# Docker. Every container's log is capped, whatever its compose file says.
if [ ! -e /etc/docker/daemon.json ]; then
    mkdir -p /etc/docker
    cat > /etc/docker/daemon.json << 'EOF'
{
  "live-restore": true,
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "5" }
}
EOF
    systemctl restart docker
fi
systemctl enable --now docker

log "Turning on automatic security updates"
cat > /etc/apt/apt.conf.d/20auto-upgrades << 'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
# Ubuntu's security updates (Docker's included), Caddy's releases, and a
# restart at 04:00 UTC when an update needs one. The containers come back
# by themselves; phones keep their reports until the server answers.
cat > /etc/apt/apt.conf.d/52debris-unattended-upgrades << 'EOF'
// Written by Debris's Server/deploy/setup-host.sh.
Unattended-Upgrade::Allowed-Origins { "cloudsmith/caddy/stable:any-version"; };
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
EOF
systemctl enable --now unattended-upgrades

log "Turning on the firewall"
# Every port SSH may be listening on, so none is locked out: sshd's own
# settings, the systemd socket that starts it on Ubuntu 24.04 and later, and
# the port this session came in on.
ssh_ports="$(
    {
        sshd -T 2> /dev/null | awk '
            $1 == "port" { print $2 }
            $1 == "listenaddress" { sub(/.*:/, "", $2); print $2 }'
        systemctl show -p Listen ssh.socket 2> /dev/null |
            sed -nE 's/.*:([0-9]+) \(Stream\).*/\1/p'
        [ -z "${SSH_CONNECTION:-}" ] || echo "${SSH_CONNECTION##* }"
    } | grep -E '^[0-9]+$' | sort -un
)"
for port in ${ssh_ports:-22}; do
    ufw allow "${port}/tcp" > /dev/null
done
ufw allow 80/tcp > /dev/null  # certificates, and the redirect to https
ufw allow 443/tcp > /dev/null
ufw allow 443/udp > /dev/null # HTTP/3
ufw default deny incoming > /dev/null
ufw default allow outgoing > /dev/null
# ufw's log lists blocked packets with their sender's address, and a phone's
# late packets after a connection closes are among them.
ufw logging off > /dev/null
ufw --force enable

log "Checking SSH sign-in"
key_found=""
for keys in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    if [ -s "$keys" ]; then key_found=1; fi
done
if [ ! -d /etc/ssh/sshd_config.d ]; then
    echo "    no SSH server installed; nothing to change"
elif [ -n "$key_found" ]; then
    cat > /etc/ssh/sshd_config.d/10-debris.conf << 'EOF'
# Written by Debris's Server/deploy/setup-host.sh: keys only.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
    systemctl try-reload-or-restart ssh 2> /dev/null || true
    echo "    passwords are off; sign in with your SSH key"
else
    echo "    WARNING: no SSH key installed, so password sign-in stays on." >&2
    echo "    Add a key to ~/.ssh/authorized_keys and run this again." >&2
fi

log "Writing a starter .env"
env_file="${server_dir}/.env"
if [ -e "$env_file" ]; then
    echo "    ${env_file} exists; left as it is"
else
    # The image built from this checkout: a release's own tag, else the
    # commit's (CI publishes sha-<commit> for every commit on main).
    image_tag="$(git -C "$server_dir" describe --exact-match --tags --match 'v*' 2> /dev/null ||
        { commit="$(git -C "$server_dir" rev-parse --short=7 HEAD 2> /dev/null)" && echo "sha-${commit}"; } ||
        true)"
    (
        umask 077
        sed -e "s|^DEBRIS_IMAGE_TAG=.*|DEBRIS_IMAGE_TAG=${image_tag}|" \
            -e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$(openssl rand -hex 32)|" \
            -e "s|^OIDC_CLIENT_ID=.*|OIDC_CLIENT_ID=debris|" \
            -e "s|^OIDC_CLIENT_SECRET=.*|OIDC_CLIENT_SECRET=$(openssl rand -hex 32)|" \
            -e "s|^COMPOSE_FILE=.*|COMPOSE_FILE=docker-compose.prod.yml:deploy/docker-compose.dex.yml:deploy/docker-compose.offsite.yml|" \
            "${server_dir}/deploy/prod.env.example" > "$env_file"
    )
    chmod 600 "$env_file"
    echo "    wrote ${env_file}: database password and sign-in secret generated"
fi

log "Done. Next: fill in ${env_file}; docs/deploy.md has the steps"
