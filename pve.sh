#!/usr/bin/env bash
# Proxmox VE helper menu. Add new options as functions and list them in the menu.
set -uo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run as root." >&2
    exit 1
fi

SRC_DIR=/etc/apt/sources.list.d
JS=/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js
HOOK=/etc/apt/apt.conf.d/99-pve-no-nag

ask() { # ask "prompt" -> reads from the terminal even when piped through curl
    local ans
    read -rp "$1" ans </dev/tty || ans=""
    echo "$ans"
}

# ---------------------------------------------------------------------------
# Remove subscription nag
# ---------------------------------------------------------------------------
patch_nag() {
    [[ -f "$JS" ]] || { echo "Not found: $JS"; return 1; }
    if grep -q "void({ //Ext.Msg.show" "$JS"; then
        echo "Subscription nag is already removed."
        return 0
    fi
    cp -n "$JS" "$JS.bak"
    sed -Ezi "s/(Ext.Msg.show\(\{\s+title: gettext\('No valid sub)/void\(\{ \/\/\1/g" "$JS"
    if grep -q "void({ //Ext.Msg.show" "$JS"; then
        echo "Patched $JS (backup: $JS.bak)"
        systemctl restart pveproxy.service
        echo "Restarted pveproxy. Hard-refresh the browser (Ctrl+Shift+R)."
    else
        echo "Patch did not match; this PVE version may differ. File left unchanged."
        return 1
    fi
}

remove_nag() {
    patch_nag || return
    # Re-apply automatically after package upgrades overwrite proxmoxlib.js
    cat > /usr/local/bin/pve-no-nag <<'NAGEOF'
#!/bin/sh
JS=/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js
[ -f "$JS" ] || exit 0
grep -q 'void({ //Ext.Msg.show' "$JS" && exit 0
sed -Ezi 's/(Ext.Msg.show\(\{\s+title: gettext\(.No valid sub)/void\(\{ \/\/\1/g' "$JS"
systemctl restart pveproxy.service
NAGEOF
    chmod +x /usr/local/bin/pve-no-nag
    echo 'DPkg::Post-Invoke { "/usr/local/bin/pve-no-nag || true"; };' > "$HOOK"
    echo "Installed apt hook to re-apply the patch after upgrades ($HOOK)"
}

# ---------------------------------------------------------------------------
# Update PVE (no-subscription repos + full-upgrade)
# ---------------------------------------------------------------------------
disable_repo() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    sed -i '/^Enabled:/d' "$file"
    [[ -n "$(tail -c1 "$file")" ]] && echo >> "$file"
    echo "Enabled: false" >> "$file"
    echo "Disabled $file"
}

update_pve() {
    local codename
    codename=$(. /etc/os-release && echo "$VERSION_CODENAME")

    disable_repo "$SRC_DIR/pve-enterprise.sources"
    disable_repo "$SRC_DIR/ceph.sources"

    cat > "$SRC_DIR/pve-no-subscription.sources" <<REPO
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: $codename
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
REPO
    echo "Added pve-no-subscription repo"

    if [[ -f "$SRC_DIR/ceph.sources" ]]; then
        local ceph
        ceph=$(grep -oE 'ceph-[a-z]+' "$SRC_DIR/ceph.sources" | head -n1 | sed 's/ceph-//')
        ceph=${ceph:-squid}
        cat > "$SRC_DIR/ceph-no-subscription.sources" <<REPO
Types: deb
URIs: http://download.proxmox.com/debian/ceph-$ceph
Suites: $codename
Components: no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
REPO
        echo "Added ceph-$ceph no-subscription repo"
    fi

    echo
    apt-get update || return
    echo
    apt-get -y full-upgrade || return
    apt-get -y autoremove

    echo
    pveversion

    local running latest
    running=$(uname -r)
    latest=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n1)
    if [[ -n "$latest" && "$running" != "$latest" ]]; then
        echo
        echo "A new kernel ($latest) is installed; running $running."
        if [[ "$(ask 'Reboot now? [y/N] ')" =~ ^[Yy]$ ]]; then
            reboot
        fi
    fi
}

# ---------------------------------------------------------------------------
# Menu
# ---------------------------------------------------------------------------
while true; do
    echo
    echo "=== Proxmox VE Scripts ==="
    echo " 1) Remove subscription nag"
    echo " 2) Update PVE (no-subscription repos + full-upgrade)"
    echo " q) Quit"
    case "$(ask 'Select: ')" in
        1) remove_nag ;;
        2) update_pve ;;
        q|Q|"") exit 0 ;;
        *) echo "Invalid choice." ;;
    esac
done
