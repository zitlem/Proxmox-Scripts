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
# Move node-local data (backups, guest disks) to another storage
# Works with any storage type: dir, LVM-thin, ZFS, Ceph, NFS, CIFS...
# Nothing is deleted from the source unless you say so.
# ---------------------------------------------------------------------------
pick_storage() { # pick_storage "prompt" content [exclude-id] [host-ip] -> prints the chosen storage id
    local title=$1 content=$2 exclude=${3:-} host=${4:-} id type n i=0
    local -a ids=() run=()
    [[ -n "$host" ]] && ! is_local "$host" && run=(ssh -n $(ssh_opts "$host") "root@$host")
    while read -r id type; do
        [[ "$id" == "$exclude" ]] && continue
        ids+=("$id"); i=$((i + 1))
        printf " %2d) %s (%s)\n" "$i" "$id" "$type" >&2
    done < <("${run[@]}" pvesm status --content "$content" 2>/dev/null | awk 'NR>1 && $3=="active" {print $1, $2}')
    [[ ${#ids[@]} -gt 0 ]] || { echo "No active storage with '$content' content." >&2; return 1; }
    n=$(ask "$title: ")
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#ids[@]} )) || return 1
    echo "${ids[n-1]}"
}

move_backups() {
    local src dst dstdir volid srcfile stem f n i size
    local -a vols=() sel=() todo=()

    echo "Backups on which storage?"
    src=$(pick_storage "Source storage" backup) || { echo "Cancelled."; return 1; }
    echo "Copy them to which storage?"
    dst=$(pick_storage "Destination storage" backup "$src") || { echo "Cancelled."; return 1; }

    mapfile -t vols < <(pvesm list "$src" --content backup 2>/dev/null | awk 'NR>1 {print $1}')
    [[ ${#vols[@]} -gt 0 ]] || { echo "No backups on $src."; return 0; }
    echo
    for i in "${!vols[@]}"; do
        srcfile=$(pvesm path "${vols[$i]}" 2>/dev/null)
        size=$([[ -f "$srcfile" ]] && du -h "$srcfile" | cut -f1 || echo "?")
        printf " %2d) %s  [%s]\n" "$((i + 1))" "${vols[$i]}" "$size"
    done
    n=$(ask "Backup number(s), e.g. 1,3 ('all' for every one, blank to cancel): ")
    n=${n// /}
    if [[ "${n,,}" == "all" ]]; then
        todo=("${vols[@]}")
    elif [[ -n "$n" ]]; then
        IFS=',' read -ra sel <<<"$n"
        for i in "${sel[@]}"; do
            [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#vols[@]} )) || { echo "Invalid selection '$i'."; return 1; }
            todo+=("${vols[i-1]}")
        done
    fi
    [[ ${#todo[@]} -gt 0 ]] || { echo "Cancelled."; return 0; }

    dstdir=$(dirname "$(pvesm path "$dst:backup/vzdump-qemu-0-2000_01_01-00_00_00.vma.zst" 2>/dev/null)")
    [[ "$dstdir" == "." || -z "$dstdir" ]] && dstdir="/mnt/pve/$dst/dump"
    mkdir -p "$dstdir" || { echo "Cannot create $dstdir"; return 1; }

    echo "Will copy ${#todo[@]} backup(s) (plus .log/.notes) from $src to $dstdir."
    [[ "$(ask 'Continue? [y/N] ')" =~ ^[Yy]$ ]] || { echo "Cancelled."; return 0; }

    for volid in "${todo[@]}"; do
        srcfile=$(pvesm path "$volid" 2>/dev/null)
        [[ -f "$srcfile" ]] || { echo "Skip $volid (not a local file)."; continue; }
        stem=$(sed -E 's/\.(vma|tar)(\.[a-z0-9]+)?$//' <<<"$srcfile")
        for f in "$stem".*; do
            [[ -f "$f" ]] || continue
            if command -v rsync >/dev/null; then rsync -ah --progress "$f" "$dstdir/"; else cp -av "$f" "$dstdir/"; fi
            if [[ "$(stat -c%s "$f")" != "$(stat -c%s "$dstdir/$(basename "$f")")" ]]; then
                echo "SIZE MISMATCH: $(basename "$f") - do not delete the original."
            fi
        done
    done
    echo
    echo "Done. Originals were left on $src. Check they appear on the VM's Backup tab,"
    echo "then delete the originals yourself once you have confirmed."
}

move_guest_disks() {
    local src dst id key val vol kind cmd del status n i
    local -a lines=() sel=() todo=()

    echo "Move disks away from which storage?"
    src=$(pick_storage "Source storage" images) || { echo "Cancelled."; return 1; }
    echo "Move them to which storage?"
    dst=$(pick_storage "Destination storage" images "$src") || { echo "Cancelled."; return 1; }

    # "kind|id|key|name" for every disk of a guest on THIS node that lives on $src
    for id in $(qm list 2>/dev/null | awk 'NR>1 {print $1}'); do
        while IFS=': ' read -r key val; do
            [[ "$key" =~ ^(scsi|sata|ide|virtio|efidisk|tpmstate)[0-9]*$ ]] || continue
            [[ "$val" == "$src:"* && "$val" != *media=cdrom* ]] && lines+=("qm|$id|$key|${val%%,*}")
        done < <(qm config "$id" 2>/dev/null)
    done
    for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
        while IFS=': ' read -r key val; do
            [[ "$key" =~ ^(rootfs|mp[0-9]+)$ ]] || continue
            [[ "$val" == "$src:"* ]] && lines+=("pct|$id|$key|${val%%,*}")
        done < <(pct config "$id" 2>/dev/null)
    done
    [[ ${#lines[@]} -gt 0 ]] || { echo "No guest disks on $src on this node."; return 0; }

    echo
    for i in "${!lines[@]}"; do
        IFS='|' read -r kind id key vol <<<"${lines[$i]}"
        printf " %2d) %s %s  %s  %s\n" "$((i + 1))" "$kind" "$id" "$key" "$vol"
    done
    n=$(ask "Disk number(s), e.g. 1,3 ('all' for every one, blank to cancel): ")
    n=${n// /}
    if [[ "${n,,}" == "all" ]]; then
        todo=("${lines[@]}")
    elif [[ -n "$n" ]]; then
        IFS=',' read -ra sel <<<"$n"
        for i in "${sel[@]}"; do
            [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#lines[@]} )) || { echo "Invalid selection '$i'."; return 1; }
            todo+=("${lines[i-1]}")
        done
    fi
    [[ ${#todo[@]} -gt 0 ]] || { echo "Cancelled."; return 0; }

    del=0
    [[ "$(ask "Delete each source disk after a successful copy? [y/N] ")" =~ ^[Yy]$ ]] && del=1
    echo "Will move ${#todo[@]} disk(s) from $src to $dst (delete source: $del)."
    echo "VMs move live. Containers must be stopped and are skipped if running."
    [[ "$(ask 'Continue? [y/N] ')" =~ ^[Yy]$ ]] || { echo "Cancelled."; return 0; }

    for n in "${todo[@]}"; do
        IFS='|' read -r kind id key vol <<<"$n"
        if [[ "$kind" == "qm" ]]; then
            qm disk move "$id" "$key" "$dst" --delete "$del"
        else
            status=$(pct status "$id" | awk '{print $2}')
            [[ "$status" == "stopped" ]] || { echo "Skip CT $id: running (stop it first)."; continue; }
            pct move-volume "$id" "$key" "$dst" --delete "$del"
        fi
    done
    echo
    echo "Done. The guests are on shared storage now only if $dst is shared (Ceph, NFS...)."
    echo "If $dst is node-local (ZFS, LVM), migrate the guest with --with-local-disks afterwards."
}

is_local() { # is_local <ip-or-name>: true when it refers to this node
    [[ "$1" == "$(hostname)" ]] || hostname -I 2>/dev/null | tr ' ' '\n' | grep -qx "$1"
}

ssh_opts() { # ssh options PVE uses between nodes (per-node known_hosts + HostKeyAlias)
    local n
    n=$(sed -nE "s/^[[:space:]]*\"([^\"]+)\": \{ \"id\": [0-9]+, \"online\": [01], \"ip\": \"$1\".*/\1/p" /etc/pve/.members 2>/dev/null | head -n1)
    echo "-o BatchMode=yes -o HostKeyAlias=$n -o UserKnownHostsFile=/etc/pve/nodes/$n/ssh_known_hosts"
}

nodecmd() { # nodecmd <ip> "command" : run on that node (locally if it is this node)
    local ip=$1; shift
    if is_local "$ip"; then bash -c "$*"; else ssh -n $(ssh_opts "$ip") "root@$ip" "$*"; fi
}

pick_node() { # prints "name ip" of a chosen online cluster node (this node included)
    local name ip n i=0 mark
    local -a nodes=()
    while read -r name ip; do
        nodes+=("$name $ip"); i=$((i + 1))
        mark=""; is_local "$ip" && mark="  <- this node"
        printf " %2d) %s (%s)%s\n" "$i" "$name" "$ip" "$mark" >&2
    done < <(sed -nE 's/^[[:space:]]*"([^"]+)": \{ "id": [0-9]+, "online": 1, "ip": "([0-9.]+)".*/\1 \2/p' /etc/pve/.members 2>/dev/null)
    [[ ${#nodes[@]} -gt 0 ]] || { echo "No online cluster node found." >&2; return 1; }
    n=$(ask "Node number: ")
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#nodes[@]} )) || return 1
    echo "${nodes[n-1]}"
}

copy_backups_to_node() {
    local snode sip dnode dip src dst dstdir volid srcfile stem f base n i size a b so ctype cprefix cdummy cfallback
    local -a vols=() sel=() todo=() files=()

    echo "What do you want to copy?"
    echo "  1) Backups (vzdump)"
    echo "  2) ISO images"
    echo "  3) Container templates"
    echo "  4) Snippets"
    echo "  5) Import images (disk images to import)"
    case "$(ask 'Select: ')" in
        1) ctype=backup;  cprefix=backup;  cdummy=vzdump-qemu-0-2000_01_01-00_00_00.vma.zst; cfallback=dump ;;
        2) ctype=iso;     cprefix=iso;     cdummy=x.iso;       cfallback=template/iso ;;
        3) ctype=vztmpl;  cprefix=vztmpl;  cdummy=x.tar.zst;   cfallback=template/cache ;;
        4) ctype=snippets; cprefix=snippets; cdummy=x;         cfallback=snippets ;;
        5) ctype=import;  cprefix=import;  cdummy=x.qcow2;    cfallback=import ;;
        *) echo "Cancelled."; return 0 ;;
    esac
    echo "Copy $ctype FROM which node?"
    read -r snode sip < <(pick_node) || { echo "Cancelled."; return 1; }
    echo "$ctype on which storage of $snode?"
    src=$(pick_storage "Source storage" "$ctype" "" "$sip") || { echo "Cancelled."; return 1; }
    echo "Copy TO which node?"
    read -r dnode dip < <(pick_node) || { echo "Cancelled."; return 1; }
    echo "Which storage on $dnode?"
    dst=$(pick_storage "Destination storage" "$ctype" "" "$dip") || { echo "Cancelled."; return 1; }
    [[ "$sip" == "$dip" && "$src" == "$dst" ]] && { echo "Source and destination are the same."; return 1; }

    mapfile -t vols < <(nodecmd "$sip" "pvesm list '$src' --content $ctype 2>/dev/null" | awk 'NR>1 {print $1}')
    [[ ${#vols[@]} -gt 0 ]] || { echo "No $ctype items on $snode:$src."; return 0; }
    echo
    for i in "${!vols[@]}"; do
        srcfile=$(nodecmd "$sip" "pvesm path '${vols[$i]}' 2>/dev/null")
        size=$(nodecmd "$sip" "du -h '$srcfile' 2>/dev/null | cut -f1")
        printf " %2d) %s  [%s]\n" "$((i + 1))" "${vols[$i]}" "${size:-?}"
    done
    n=$(ask "Item number(s), e.g. 1,3 ('all' for every one, blank to cancel): ")
    n=${n// /}
    if [[ "${n,,}" == "all" ]]; then
        todo=("${vols[@]}")
    elif [[ -n "$n" ]]; then
        IFS=',' read -ra sel <<<"$n"
        for i in "${sel[@]}"; do
            [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#vols[@]} )) || { echo "Invalid selection '$i'."; return 1; }
            todo+=("${vols[i-1]}")
        done
    fi
    [[ ${#todo[@]} -gt 0 ]] || { echo "Cancelled."; return 0; }

    dstdir=$(nodecmd "$dip" "dirname \"\$(pvesm path '$dst:$cprefix/$cdummy' 2>/dev/null)\"")
    [[ -z "$dstdir" || "$dstdir" == "." ]] && dstdir="/mnt/pve/$dst/$cfallback"
    nodecmd "$dip" "mkdir -p '$dstdir'" || { echo "Cannot create $dstdir on $dnode"; return 1; }

    echo "Will copy ${#todo[@]} item(s)$([[ $ctype == backup ]] && echo " (plus .log/.notes)") from $snode:$src to $dnode:$dstdir."
    [[ "$(ask 'Continue? [y/N] ')" =~ ^[Yy]$ ]] || { echo "Cancelled."; return 0; }

    for volid in "${todo[@]}"; do
        srcfile=$(nodecmd "$sip" "pvesm path '$volid' 2>/dev/null")
        if [[ "$ctype" == backup ]]; then
            stem=$(sed -E 's/\.(vma|tar)(\.[a-z0-9]+)?$//' <<<"$srcfile")
            mapfile -t files < <(nodecmd "$sip" "ls -1p '$stem'.* 2>/dev/null | grep -v '/\$'")
        else
            files=("$srcfile")
        fi
        [[ ${#files[@]} -gt 0 ]] || { echo "Skip $volid (no local file)."; continue; }
        for f in "${files[@]}"; do
            base=${f##*/}
            a=$(nodecmd "$sip" "stat -c%s '$f'"); b=$(nodecmd "$dip" "stat -c%s '$dstdir/$base' 2>/dev/null")
            [[ "$a" == "$b" ]] && { echo "Skip $base (already there, same size)."; continue; }
            if [[ "$sip" == "$dip" ]]; then
                nodecmd "$sip" "cp -a '$f' '$dstdir/'"
            else
                so=$(ssh_opts "$dip")
                nodecmd "$sip" "rsync -ah --progress -e 'ssh $so' '$f' 'root@$dip:$dstdir/' || scp $so '$f' 'root@$dip:$dstdir/'"
            fi
            a=$(nodecmd "$sip" "stat -c%s '$f'"); b=$(nodecmd "$dip" "stat -c%s '$dstdir/$base' 2>/dev/null")
            [[ "$a" == "$b" ]] || echo "SIZE MISMATCH: $base ($a vs ${b:-missing}) - do not delete the original."
        done
    done
    echo
    echo "Done. Originals were left on $snode. Check them on $dnode, then delete the originals yourself."
}

migrate_guests_to_node() {
    local snode sip dnode dip dst id kind name status cpu n i stopfirst cmd
    local -a lines=() sel=() todo=() args=()

    echo "Migrate guests FROM which node?"
    read -r snode sip < <(pick_node) || { echo "Cancelled."; return 1; }
    echo "Migrate TO which node?"
    read -r dnode dip < <(pick_node) || { echo "Cancelled."; return 1; }
    [[ "$sip" == "$dip" ]] && { echo "Source and target are the same node."; return 1; }
    echo "Storage on $dnode for any node-local disks (blank = keep the same storage name):"
    dst=$(pick_storage "Target storage" images,rootdir "" "$dip") || dst=""

    while read -r id name status; do lines+=("qm|$id|$name|$status"); done < <(nodecmd "$sip" "qm list 2>/dev/null" | awk 'NR>1 {print $1, $2, $3}')
    while read -r id status name; do lines+=("pct|$id|$name|$status"); done < <(nodecmd "$sip" "pct list 2>/dev/null" | awk 'NR>1 {print $1, $2, $NF}')
    [[ ${#lines[@]} -gt 0 ]] || { echo "No guests on $snode."; return 0; }
    echo
    for i in "${!lines[@]}"; do
        IFS='|' read -r kind id name status <<<"${lines[$i]}"
        printf " %2d) %-3s %-7s %-22s %s\n" "$((i + 1))" "$kind" "$id" "$name" "$status"
    done
    n=$(ask "Guest number(s), e.g. 1,3 ('all' for every one, blank to cancel): ")
    n=${n// /}
    if [[ "${n,,}" == "all" ]]; then
        todo=("${lines[@]}")
    elif [[ -n "$n" ]]; then
        IFS=',' read -ra sel <<<"$n"
        for i in "${sel[@]}"; do
            [[ "$i" =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#lines[@]} )) || { echo "Invalid selection '$i'."; return 1; }
            todo+=("${lines[i-1]}")
        done
    fi
    [[ ${#todo[@]} -gt 0 ]] || { echo "Cancelled."; return 0; }

    echo "Will migrate ${#todo[@]} guest(s) from $snode to $dnode${dst:+ (local disks -> $dst)}."
    echo "Running VMs with CPU type 'host' can be shut down first (live migration between different CPUs can crash them)."
    echo "Containers restart during migration. Guests on shared/Ceph storage move without copying disks."
    [[ "$(ask 'Continue? [y/N] ')" =~ ^[Yy]$ ]] || { echo "Cancelled."; return 0; }

    for n in "${todo[@]}"; do
        IFS='|' read -r kind id name status <<<"$n"
        echo "--- $kind $id ($name)"
        if [[ "$kind" == "qm" ]]; then
            args=("$id" "$dnode" --with-local-disks)
            [[ -n "$dst" ]] && args+=(--targetstorage "$dst")
            if [[ "$status" == "running" ]]; then
                cpu=$(awk -F': ' '/^cpu:/ {print $2; exit}' "/etc/pve/nodes/$snode/qemu-server/$id.conf" 2>/dev/null)
                if [[ "$cpu" == host* ]]; then
                    stopfirst=$(ask "VM $id uses cpu=host. Shut it down first? [Y/n] ")
                    if [[ ! "$stopfirst" =~ ^[Nn]$ ]]; then
                        nodecmd "$sip" "qm shutdown $id --timeout 180" || { echo "Shutdown failed, skipping $id."; continue; }
                    else
                        args+=(--online)
                    fi
                else
                    args+=(--online)
                fi
            fi
            nodecmd "$sip" "qm migrate ${args[*]}"
        else
            args=("$id" "$dnode")
            [[ "$status" == "running" ]] && args+=(--restart)
            [[ -n "$dst" ]] && args+=(--target-storage "$dst")
            nodecmd "$sip" "pct migrate ${args[*]}"
        fi
    done
    echo
    echo "Done. Check the guests on $dnode (and start any VM that was shut down for migration)."
}

move_local_storage() {
    echo
    echo " 1) Move backups to another storage (e.g. node-local -> CephFS/NAS)"
    echo " 2) Move guest disks to another storage (e.g. local-lvm -> Ceph or ZFS)"
    echo " 3) Copy backups/ISOs/templates/snippets between nodes (any to any)"
    echo " 4) Migrate guests between nodes (any to any, choose target storage)"
    case "$(ask 'Select: ')" in
        1) move_backups ;;
        2) move_guest_disks ;;
        3) copy_backups_to_node ;;
        4) migrate_guests_to_node ;;
        *) echo "Cancelled." ;;
    esac
}

# ---------------------------------------------------------------------------
# Remove a node from the cluster
# Follows the documented procedure: the node must already be powered off and
# must never be booted again on the cluster network with its old config.
# Run this on a DIFFERENT, healthy node of the cluster.
# ---------------------------------------------------------------------------
remove_node_from_cluster() {
    local node online ip t out guests=0 ceph_found="" ha_refs cfg=/etc/pve/storage.cfg separate=0 cephclean=0 i remote
    local id type nodes new backup line
    local -a others=() stor_id=() stor_nodes=()

    command -v pvecm >/dev/null && [[ -d /etc/pve/nodes ]] || { echo "Not a Proxmox VE cluster node."; return 1; }
    pvecm status 2>/dev/null | grep -q "Quorate:[[:space:]]*Yes" || { echo "This node has no quorum - cannot change the cluster. Fix quorum first."; return 1; }

    echo "Cluster nodes:"
    while read -r node ip online; do
        printf "   %s (%s) %s%s\n" "$node" "$ip" "$([[ $online == 1 ]] && echo online || echo OFFLINE)" "$([[ $node == "$(hostname)" ]] && echo '  <- this node')"
    done < <(sed -nE 's/^[[:space:]]*"([^"]+)": \{ "id": [0-9]+, "online": ([01]), "ip": "([0-9.]+)".*/\1 \3 \2/p' /etc/pve/.members)
    echo

    node=$(ask "Node to remove (blank to cancel): ")
    [[ -n "$node" ]] || { echo "Cancelled."; return 0; }
    [[ "$node" != "$(hostname)" ]] || { echo "Cannot remove the node you are running on. Run this from another node."; return 1; }
    [[ -d "/etc/pve/nodes/$node" ]] || { echo "'$node' is not a cluster node."; return 1; }

    online=$(sed -nE "s/^[[:space:]]*\"$node\": \{ \"id\": [0-9]+, \"online\": ([01]).*/\1/p" /etc/pve/.members)
    if [[ "$online" == "1" ]]; then
        ip=$(sed -nE "s/^.*\"$node\": \{ \"id\": [0-9]+, \"online\": [01], \"ip\": \"([0-9.]+)\".*/\1/p" /etc/pve/.members)
        echo "$node is still ONLINE. The normal procedure is to shut it down first."
        echo "Alternative: this script can separate it from the cluster while it keeps running:"
        echo "  - stops HA and cluster services on $node and makes it a standalone node"
        echo "  - deletes the other nodes' configs from $node (so it cannot start their guests)"
        echo "  - then removes it from the cluster from this node"
        echo "Afterwards reinstall it or keep it off the cluster network; do not reuse the old setup."
        [[ "$(ask "Separate the running node $node and remove it? [y/N] ")" =~ ^[Yy]$ ]] || { echo "Cancelled - shut it down and run this again."; return 0; }
        [[ -n "$ip" ]] || { echo "Cannot find the IP of $node."; return 1; }
        separate=1
    fi

    # 1) guests still configured on the node
    guests=$(ls /etc/pve/nodes/"$node"/qemu-server/*.conf /etc/pve/nodes/"$node"/lxc/*.conf 2>/dev/null | wc -l)
    if (( guests > 0 )); then
        echo "$node still has $guests guest config(s):"
        ls /etc/pve/nodes/"$node"/qemu-server/*.conf /etc/pve/nodes/"$node"/lxc/*.conf 2>/dev/null | sed 's|.*/|   |'
        echo "Migrate or restore them first (they will be lost from the cluster once the node is removed)."
        return 1
    fi

    # 2) Ceph daemons that belong to the node
    if command -v ceph >/dev/null; then
        for t in osd mon mds mgr; do
            out=$(timeout 15 ceph node ls "$t" 2>/dev/null | tr -d ' \n' | grep -o "\"$node\":\[[^]]*\]")
            [[ -n "$out" ]] && ceph_found+="   $t  $out"$'\n'
        done
    fi
    if [[ -n "$ceph_found" ]]; then
        echo "Ceph daemons still registered on $node:"
        printf "%s" "$ceph_found"
        echo "Remove them first (OSDs must be out, drained and destroyed; mons/mgrs/MDS destroyed),"
        echo "otherwise Ceph keeps waiting for a node that no longer exists."
        [[ "$(ask 'Continue anyway? [y/N] ')" =~ ^[Yy]$ ]] || { echo "Cancelled."; return 0; }
    fi

    # 3) HA rules/groups that name the node
    ha_refs=$(grep -ls "\b$node\b" /etc/pve/ha/groups.cfg /etc/pve/ha/rules.cfg 2>/dev/null)
    if [[ -n "$ha_refs" ]]; then
        echo "HA config names $node in: $ha_refs"
        echo "Edit those (Datacenter -> HA) after removal, or HA may keep trying to use it."
    fi

    if (( separate )); then
        echo "Also remove the Ceph config and keyrings from $node (stops it talking to the Ceph cluster)?"
        [[ "$(ask '[y/N] ')" =~ ^[Yy]$ ]] && cephclean=1
    fi
    echo
    (( separate )) && echo "About to separate $node ($ip) from the cluster, then run: pvecm delnode $node"
    (( separate )) || echo "About to run: pvecm delnode $node"
    echo "This cannot be undone. The node must not be powered on in this cluster again."
    [[ "$(ask "Type the node name ($node) to confirm: ")" == "$node" ]] || { echo "Cancelled."; return 0; }

    if (( separate )); then
        remote=$(cat <<REMOTE
NODE=$node
CEPHCLEAN=$cephclean
echo "[1/4] stopping HA and cluster services"
systemctl stop pve-ha-lrm pve-ha-crm 2>/dev/null
systemctl stop pve-cluster corosync || exit 10
echo "[2/4] making the node standalone"
pmxcfs -l || exit 11
rm /etc/pve/corosync.conf 2>/dev/null
rm -r /etc/corosync/* 2>/dev/null
killall pmxcfs
sleep 1
systemctl start pve-cluster || exit 12
sleep 3
# safety: only delete anything if the node is really standalone now
if [ -e /etc/pve/corosync.conf ] || [ -e /etc/corosync/corosync.conf ] || systemctl is-active --quiet corosync; then
    echo "Node still looks clustered - aborting before deleting anything."; exit 13
fi
echo "[3/4] removing other nodes' configs from this node"
for d in /etc/pve/nodes/*; do
    [ "\$(basename "\$d")" = "\$NODE" ] || rm -r "\$d"
done
if [ "\$CEPHCLEAN" = 1 ]; then
    echo "[4/4] removing Ceph config and keyrings"
    systemctl stop ceph.target 2>/dev/null
    rm /etc/pve/ceph.conf 2>/dev/null
    rm -r /etc/pve/priv/ceph /etc/pve/priv/ceph.* 2>/dev/null
fi
echo "Separated."
REMOTE
)
        echo "Separating $node ..."
        if ! ssh $(ssh_opts "$ip") "root@$ip" 'bash -s' <<<"$remote"; then
            echo "Separation failed on $node (see output above). Nothing was removed from the cluster."
            return 1
        fi
        echo "Waiting for the cluster to see $node as offline ..."
        for i in $(seq 1 30); do
            [[ "$(sed -nE "s/^[[:space:]]*\"$node\": \{ \"id\": [0-9]+, \"online\": ([01]).*/\1/p" /etc/pve/.members)" == "0" ]] && break
            sleep 2
        done
    fi

    if ! pvecm delnode "$node"; then
        echo "pvecm delnode failed - nothing else was changed."
        return 1
    fi
    echo "Removed $node from the cluster."

    # 4) leftovers: node folder and storage node lists
    if [[ -d "/etc/pve/nodes/$node" ]] && [[ "$(ask "Delete leftover /etc/pve/nodes/$node folder? [y/N] ")" =~ ^[Yy]$ ]]; then
        rm -r "/etc/pve/nodes/$node" && echo "Deleted /etc/pve/nodes/$node"
    fi

    while read -r id type nodes; do
        [[ ",$nodes," == *",$node,"* ]] || continue
        new=$(tr ',' '\n' <<<"$nodes" | grep -vx "$node" | paste -sd, -)
        stor_id+=("$id"); stor_nodes+=("$new")
        echo "Storage $id: nodes $nodes -> ${new:-<empty = all nodes>}"
    done < <(awk '
        /^[A-Za-z0-9_-]+:[ \t]+/ { if (id != "" && nodes != "") print id "\t" type "\t" nodes
            type = $1; sub(/:$/, "", type); id = $2; nodes = ""; next }
        /^[ \t]+nodes[ \t]+/ { nodes = $2 }
        END { if (id != "" && nodes != "") print id "\t" type "\t" nodes }' "$cfg" | tr '\t' ' ')
    if [[ ${#stor_id[@]} -gt 0 ]] && [[ "$(ask 'Remove the node from these storage node lists? [y/N] ')" =~ ^[Yy]$ ]]; then
        backup="/root/storage.cfg.backup.$(date +%Y%m%d_%H%M%S)"
        cp "$cfg" "$backup" && echo "Backed up storage.cfg to $backup"
        for id in "${!stor_id[@]}"; do
            if [[ -z "${stor_nodes[$id]}" ]]; then
                echo "Skip ${stor_id[$id]}: $node was its only node (an empty list would mean ALL nodes). Fix by hand."
            else
                pvesm set "${stor_id[$id]}" --nodes "${stor_nodes[$id]}" && echo "Updated ${stor_id[$id]}"
            fi
        done
    fi
    # 5) Ceph leftovers: empty CRUSH host bucket and the node's mgr/mds auth keys
    if command -v ceph >/dev/null && timeout 15 ceph -s >/dev/null 2>&1; then
        if timeout 15 ceph osd tree 2>/dev/null | grep -qE "[[:space:]]host[[:space:]]+$node[[:space:]]*$"; then
            echo "Ceph still has a CRUSH host bucket '$node' (Ceph refuses to remove it if it still holds OSDs)."
            if [[ "$(ask 'Remove it? [y/N] ')" =~ ^[Yy]$ ]]; then
                ceph osd crush remove "$node" || echo "Could not remove it - destroy the node's OSDs first."
            fi
        fi
        for t in "mgr.$node" "mds.$node"; do
            if ceph auth get "$t" >/dev/null 2>&1; then
                echo "Leftover Ceph key: $t"
                [[ "$(ask "Delete $t? [y/N] ")" =~ ^[Yy]$ ]] && ceph auth del "$t"
            fi
        done
    fi

    echo
    echo "Done. Also remove $node's SSH keys from /etc/pve/priv/authorized_keys if you want, and"
    echo "check Datacenter -> HA and Ceph (ceph -s) look healthy."
    pvecm status 2>/dev/null | grep -E "Nodes:|Quorate:|Expected votes:|Total votes:"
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
    echo " 7) Move local backups / guest disks (to another storage or node)"
    echo " 8) Remove a node from the cluster"
    echo " q) Quit"
    case "$(ask 'Select: ')" in
        1) remove_nag ;;
        2) update_pve ;;
        3) configure_vlan ;;
        4) cleanup_pve ;;
        5) format_drive ;;
        6) add_node_to_storage ;;
        7) move_local_storage ;;
        8) remove_node_from_cluster ;;
        q|Q|"") exit 0 ;;
        *) echo "Invalid choice." ;;
    esac
done
