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
# VLAN-aware bridge configuration
# ---------------------------------------------------------------------------
configure_vlan() {
    local RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' NC='\033[0m'
    local IFACES=/etc/network/interfaces
    local BACKUP_FILE="$IFACES.backup.$(date +%Y%m%d_%H%M%S)"
    local BRIDGE_PORT="" PRIMARY_IFACE="" CURRENT_IP="" CURRENT_GATEWAY=""
    local CURRENT_VLAN="" CURRENT_VLAN_RANGE=""
    local MGMT_VLAN MGMT_IP GATEWAY_IP VLAN_RANGE CONFIRM BANNER_IP HOST_NAME

    echo -e "${GREEN}=== Proxmox VLAN Configuration ===${NC}\n"

    echo -e "${YELLOW}Creating backup of current configuration...${NC}"
    cp "$IFACES" "$BACKUP_FILE" || return
    echo -e "${GREEN}Backup created: $BACKUP_FILE${NC}\n"

    echo -e "${YELLOW}Detecting primary network interface...${NC}"
    # On Proxmox we need the physical interface, not the bridge
    BRIDGE_PORT=$(grep -A 10 "^iface vmbr0" "$IFACES" | grep "bridge-ports" | awk '{print $2}' | head -n 1)
    if [ -n "$BRIDGE_PORT" ] && [ "$BRIDGE_PORT" != "none" ]; then
        PRIMARY_IFACE="$BRIDGE_PORT"
    else
        PRIMARY_IFACE=$(ip -o link show | awk -F': ' '{print $2}' | grep -E '^eth|^enp|^eno|^ens' | head -n 1)
    fi

    if [ -z "$PRIMARY_IFACE" ]; then
        echo -e "${RED}Error: Could not detect primary network interface${NC}"
        echo "Available interfaces:"
        ip -o link show | awk -F': ' '{print $2}' | grep -v '^lo$'
        return 1
    fi
    echo -e "${GREEN}Detected physical interface: $PRIMARY_IFACE${NC}\n"

    # Current IP: VLAN interface first, then vmbr0, then the physical interface
    CURRENT_IP=$(ip -4 addr show | grep -A 2 "vmbr0\." | grep -oE 'inet [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+' | awk '{print $2}' | head -n 1)
    if [ -z "$CURRENT_IP" ]; then
        CURRENT_IP=$(ip -4 addr show vmbr0 2>/dev/null | grep -oE 'inet [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+' | awk '{print $2}' | head -n 1)
    fi
    if [ -z "$CURRENT_IP" ]; then
        CURRENT_IP=$(ip -4 addr show "$PRIMARY_IFACE" | grep -oE 'inet [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+' | awk '{print $2}' | head -n 1)
    fi
    CURRENT_GATEWAY=$(ip route | grep default | awk '{print $3}' | head -n 1)

    if grep -q "bridge-vlan-aware yes" "$IFACES" 2>/dev/null; then
        CURRENT_VLAN=$(grep -E "^auto vmbr0\.[0-9]+" "$IFACES" | head -n 1 | sed 's/auto vmbr0\.//')
        CURRENT_VLAN=${CURRENT_VLAN:-1}
    fi
    CURRENT_VLAN_RANGE=$(grep "bridge-vids" "$IFACES" 2>/dev/null | awk '{print $2}' | head -n 1)
    CURRENT_VLAN_RANGE=${CURRENT_VLAN_RANGE:-1-4094}

    echo -e "${YELLOW}Current network configuration:${NC}"
    echo "  Interface: $PRIMARY_IFACE"
    echo "  IP/Mask: $CURRENT_IP"
    echo "  Gateway: $CURRENT_GATEWAY"
    if [ -n "$CURRENT_VLAN" ]; then
        echo "  Management VLAN: $CURRENT_VLAN"
        echo "  VLAN Range: $CURRENT_VLAN_RANGE"
    fi
    echo

    MGMT_VLAN=$(ask "Enter management VLAN ID (default: ${CURRENT_VLAN:-1}): ")
    MGMT_VLAN=${MGMT_VLAN:-${CURRENT_VLAN:-1}}
    MGMT_IP=$(ask "Enter management IP/mask (default: $CURRENT_IP): ")
    MGMT_IP=${MGMT_IP:-$CURRENT_IP}
    GATEWAY_IP=$(ask "Enter gateway IP (default: $CURRENT_GATEWAY): ")
    GATEWAY_IP=${GATEWAY_IP:-$CURRENT_GATEWAY}
    VLAN_RANGE=$(ask "Enter VLAN range to allow (default: $CURRENT_VLAN_RANGE): ")
    VLAN_RANGE=${VLAN_RANGE:-$CURRENT_VLAN_RANGE}

    echo
    echo -e "${YELLOW}Configuration Summary:${NC}"
    echo "  Physical Interface: $PRIMARY_IFACE"
    echo "  Management VLAN: $MGMT_VLAN"
    echo "  Management IP: $MGMT_IP"
    echo "  Gateway: $GATEWAY_IP"
    echo "  Allowed VLANs: $VLAN_RANGE"
    echo

    CONFIRM=$(ask "Apply this configuration? (yes/no): ")
    if [ "$CONFIRM" != "yes" ]; then
        echo -e "${RED}Configuration cancelled${NC}"
        return 0
    fi

    echo -e "\n${YELLOW}Writing new network configuration...${NC}"
    cat > "$IFACES" <<EOF
# Loopback interface
auto lo
iface lo inet loopback

# Physical interface
auto $PRIMARY_IFACE
iface $PRIMARY_IFACE inet manual

# VLAN-aware bridge
auto vmbr0
iface vmbr0 inet manual
        bridge-ports $PRIMARY_IFACE
        bridge-stp off
        bridge-fd 0
        bridge-vlan-aware yes
        bridge-vids $VLAN_RANGE

# Management VLAN interface
auto vmbr0.$MGMT_VLAN
iface vmbr0.$MGMT_VLAN inet static
        address $MGMT_IP
        gateway $GATEWAY_IP

# Source additional interface configurations
source /etc/network/interfaces.d/*
EOF
    echo -e "${GREEN}Configuration written successfully${NC}\n"

    echo -e "${YELLOW}Updating /etc/hosts with new IP...${NC}"
    BANNER_IP=${MGMT_IP%%/*}
    HOST_NAME=$(hostname)
    cp /etc/hosts "/etc/hosts.backup.$(date +%Y%m%d_%H%M%S)"
    if grep -q "^[0-9].*$HOST_NAME" /etc/hosts; then
        sed -i "s/^[0-9].*$HOST_NAME.*/$BANNER_IP $HOST_NAME.local $HOST_NAME pvelocalhost/" /etc/hosts
    else
        echo "$BANNER_IP $HOST_NAME.local $HOST_NAME pvelocalhost" >> /etc/hosts
    fi
    echo -e "${GREEN}/etc/hosts updated${NC}\n"

    echo -e "${YELLOW}The new configuration has been written but not yet applied.${NC}"
    echo -e "${YELLOW}You can either:${NC}"
    echo "  1) Reboot the system (safest option)"
    echo "  2) Apply with 'ifreload -a' (may lose connection temporarily)"
    echo

    if [ "$(ask 'Would you like to reboot now? (yes/no): ')" = "yes" ]; then
        echo -e "${GREEN}Rebooting system...${NC}"
        reboot
    else
        echo -e "${YELLOW}Configuration complete but not applied.${NC}"
        echo -e "To apply the changes, run: ${GREEN}ifreload -a${NC} or reboot"
        echo -e "To restore the previous configuration: ${GREEN}cp $BACKUP_FILE $IFACES${NC}"
    fi
}

# ---------------------------------------------------------------------------
# Cleanup (old kernels, apt cache, script backups)
# ---------------------------------------------------------------------------
cleanup_pve() {
    echo "Removing unused packages and old kernels..."
    apt-get -y autoremove --purge
    apt-get -y clean

    local backups
    backups=$(ls -1 /etc/network/interfaces.backup.* /etc/hosts.backup.* 2>/dev/null)
    if [[ -n "$backups" ]]; then
        echo
        echo "Backups left by the VLAN option:"
        echo "$backups"
        if [[ "$(ask 'Delete these backups? [y/N] ')" =~ ^[Yy]$ ]]; then
            echo "$backups" | xargs rm -f
            echo "Deleted."
        fi
    fi

    if [[ -f "$JS.bak" ]]; then
        echo
        echo "Found $JS.bak (backup from the nag patch)."
        if [[ "$(ask 'Delete it? [y/N] ')" =~ ^[Yy]$ ]]; then
            rm -f "$JS.bak"
            echo "Deleted."
        fi
    fi
    echo "Cleanup done."
}

# ---------------------------------------------------------------------------
# Format (wipe) drives so they are blank
# ---------------------------------------------------------------------------
disk_protect_reason() { # prints a reason if the disk must not be wiped
    local dev="$1"
    if lsblk -nro MOUNTPOINTS "$dev" | grep -q .; then
        echo "mounted or swap"; return
    fi
    if command -v zpool >/dev/null &&
       zpool status -LP 2>/dev/null | grep -Eq "${dev}(p?[0-9]+)?([[:space:]]|$)"; then
        echo "in a ZFS pool"; return
    fi
}

format_drive() {
    local -a devs=()
    local dev size model reason tag i choice target confirm vg p
    echo
    echo "Disks:"
    while read -r dev size; do
        [[ "$dev" == /dev/loop* || "$dev" == /dev/zd* || "$dev" == /dev/rbd* ]] && continue
        model=$(lsblk -dno MODEL "$dev" 2>/dev/null | sed 's/ *$//')
        reason=$(disk_protect_reason "$dev")
        tag=""
        if [[ -n "$reason" ]]; then
            tag="  [PROTECTED: $reason]"
        elif [[ -n "$(lsblk -nro FSTYPE "$dev" | tr -d '[:space:]')" ]]; then
            tag="  [has data]"
        fi
        devs+=("$dev")
        printf " %2d) %-14s %8s  %s%s\n" "${#devs[@]}" "$dev" "$size" "$model" "$tag"
    done < <(lsblk -dpnr -o NAME,SIZE,TYPE | awk '$3=="disk"{print $1, $2}')

    if [[ ${#devs[@]} -eq 0 ]]; then
        echo "No disks found."
        return 0
    fi

    choice=$(ask "Disk number to wipe (blank to cancel): ")
    [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#devs[@]} )) || { echo "Cancelled."; return 0; }
    target="${devs[choice-1]}"

    reason=$(disk_protect_reason "$target")
    if [[ -n "$reason" ]]; then
        echo "Refusing: $target is $reason."
        return 1
    fi

    echo
    lsblk "$target"
    echo
    echo "This will PERMANENTLY ERASE everything on $target."
    confirm=$(ask "Type the device path ($target) to confirm: ")
    if [[ "$confirm" != "$target" ]]; then
        echo "Does not match. Cancelled."
        return 0
    fi

    # Remove any LVM volume groups that live on this disk
    for p in $(lsblk -nrpo NAME "$target"); do
        vg=$(pvs --noheadings -o vg_name "$p" 2>/dev/null | tr -d ' ')
        [[ -n "$vg" ]] && { echo "Removing volume group $vg"; vgremove -ff -y "$vg"; }
    done

    echo "Wiping $target ..."
    # shellcheck disable=SC2046
    wipefs -af $(lsblk -nrpo NAME "$target" | tac) || return
    sgdisk --zap-all "$target" >/dev/null 2>&1 || true
    dd if=/dev/zero of="$target" bs=1M count=100 conv=fsync status=none
    partprobe "$target" 2>/dev/null || true
    udevadm settle

    echo "Done. $target is blank."
}

# ---------------------------------------------------------------------------
# Add a node to node-restricted storage (NAS, NFS, CIFS...)
# A node that joins the cluster is not added to a storage's "nodes" list
# automatically, so restricted storage shows as unavailable on it.
# ---------------------------------------------------------------------------
add_node_to_storage() {
    local cfg=/etc/pve/storage.cfg node line id type nodes pick backup i n
    local -a cand_id=() cand_nodes=() todo_id=() todo_nodes=() restricted=() sel=()

    command -v pvesm >/dev/null && [[ -r "$cfg" ]] || { echo "Not a Proxmox VE node ($cfg not found)."; return 1; }

    node=$(ask "Node to add [$(hostname)]: ")
    node=${node:-$(hostname)}
    if [[ -d /etc/pve/nodes && ! -d "/etc/pve/nodes/$node" ]]; then
        echo "Warning: '$node' not found in /etc/pve/nodes - has it joined the cluster?"
    fi

    # "id<TAB>type<TAB>nodes" for each storage that has a nodes restriction
    mapfile -t restricted < <(awk '
        /^[A-Za-z0-9_-]+:[ \t]+/ {
            if (id != "" && nodes != "") print id "\t" type "\t" nodes
            type = $1; sub(/:$/, "", type); id = $2; nodes = ""; next
        }
        /^[ \t]+nodes[ \t]+/ { nodes = $2 }
        END { if (id != "" && nodes != "") print id "\t" type "\t" nodes }
    ' "$cfg")

    if [[ ${#restricted[@]} -eq 0 ]]; then
        echo "No storage is restricted to specific nodes - nothing to do."
        return 0
    fi

    echo
    for line in "${restricted[@]}"; do
        IFS=$'\t' read -r id type nodes <<<"$line"
        if [[ ",$nodes," == *",$node,"* ]]; then
            echo "     $id ($type): already includes $node  [$nodes]"
        else
            cand_id+=("$id")
            cand_nodes+=("$nodes,$node")
            printf " %2d) %s (%s): %s  ->  %s,%s\n" "${#cand_id[@]}" "$id" "$type" "$nodes" "$nodes" "$node"
        fi
    done
    echo

    if [[ ${#cand_id[@]} -eq 0 ]]; then
        echo "$node is already in every restricted storage - nothing to do."
        return 0
    fi

    pick=$(ask "Storage number(s) to update, e.g. 2 or 1,2 ('all' for every one, blank to cancel): ")
    pick=${pick// /}
    if [[ "${pick,,}" == "all" ]]; then
        for ((i = 0; i < ${#cand_id[@]}; i++)); do todo_id+=("${cand_id[i]}"); todo_nodes+=("${cand_nodes[i]}"); done
    elif [[ -n "$pick" ]]; then
        IFS=',' read -ra sel <<<"$pick"
        for n in "${sel[@]}"; do
            if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#cand_id[@]} )); then
                todo_id+=("${cand_id[n-1]}"); todo_nodes+=("${cand_nodes[n-1]}")
            else
                echo "Invalid selection: '$n'. Cancelled."; return 1
            fi
        done
    fi
    [[ ${#todo_id[@]} -gt 0 ]] || { echo "Cancelled."; return 0; }

    echo "Will update: ${todo_id[*]}"
    [[ "$(ask 'Apply? [y/N] ')" =~ ^[Yy]$ ]] || { echo "Cancelled."; return 0; }

    backup="/root/storage.cfg.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$cfg" "$backup" && echo "Backed up storage.cfg to $backup"

    for i in "${!todo_id[@]}"; do
        if pvesm set "${todo_id[$i]}" --nodes "${todo_nodes[$i]}"; then
            echo "Updated ${todo_id[$i]}"
        else
            echo "Failed to update ${todo_id[$i]}"
        fi
    done
    echo
    pvesm status 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Menu
# ---------------------------------------------------------------------------
while true; do
    echo
    echo "=== Proxmox VE Scripts ==="
    echo " 1) Remove subscription nag"
    echo " 2) Update PVE (no-subscription repos + full-upgrade)"
    echo " 3) Configure VLAN-aware bridge (vmbr0)"
    echo " 4) Cleanup (old kernels, apt cache, leftover backups)"
    echo " 5) Format a drive (wipe)"
    echo " 6) Add a node to NAS/restricted storage"
    echo " q) Quit"
    case "$(ask 'Select: ')" in
        1) remove_nag ;;
        2) update_pve ;;
        3) configure_vlan ;;
        4) cleanup_pve ;;
        5) format_drive ;;
        6) add_node_to_storage ;;
        q|Q|"") exit 0 ;;
        *) echo "Invalid choice." ;;
    esac
done
