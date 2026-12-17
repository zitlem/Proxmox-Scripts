#!/usr/bin/env bash
# Switch a Proxmox VE 9 (Debian trixie) node from the enterprise repos to the
# no-subscription repos, then update to the latest packages.
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run as root." >&2
    exit 1
fi

SRC_DIR=/etc/apt/sources.list.d
CODENAME=$(. /etc/os-release && echo "$VERSION_CODENAME")

disable_repo() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    # Drop any existing Enabled line, then add Enabled: false
    sed -i '/^Enabled:/d' "$file"
    # Ensure the file ends with a newline before appending
    [[ -n "$(tail -c1 "$file")" ]] && echo >> "$file"
    echo "Enabled: false" >> "$file"
    echo "Disabled $file"
}

# Disable enterprise repos (they need a paid subscription key)
disable_repo "$SRC_DIR/pve-enterprise.sources"
disable_repo "$SRC_DIR/ceph.sources"

# Add PVE no-subscription repo
cat > "$SRC_DIR/pve-no-subscription.sources" <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: $CODENAME
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
echo "Added pve-no-subscription repo"

# Add Ceph no-subscription repo (only if Ceph was configured on this node)
if [[ -f "$SRC_DIR/ceph.sources" ]]; then
    CEPH_RELEASE=$(grep -oE 'ceph-[a-z]+' "$SRC_DIR/ceph.sources" | head -n1 | sed 's/ceph-//')
    CEPH_RELEASE=${CEPH_RELEASE:-squid}
    cat > "$SRC_DIR/ceph-no-subscription.sources" <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/ceph-$CEPH_RELEASE
Suites: $CODENAME
Components: no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
    echo "Added ceph-$CEPH_RELEASE no-subscription repo"
fi

echo
apt-get update
echo
apt-get -y full-upgrade
apt-get -y autoremove

echo
pveversion

# Reboot prompt if the running kernel is not the newest installed
RUNNING=$(uname -r)
LATEST=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n1)
if [[ -n "$LATEST" && "$RUNNING" != "$LATEST" ]]; then
    echo
    echo "A new kernel ($LATEST) is installed; running $RUNNING."
    read -rp "Reboot now? [y/N] " ans </dev/tty || ans=n
    if [[ "$ans" =~ ^[Yy]$ ]]; then
        reboot
    fi
fi
