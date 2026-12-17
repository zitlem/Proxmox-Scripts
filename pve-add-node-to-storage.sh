#!/bin/bash

# Add a PVE node to restricted storages
#
# When a storage (NAS/NFS/CIFS/etc.) is limited to specific nodes, a node that
# joins the cluster is NOT added to that list automatically, so the storage
# shows up as unavailable ("?") on the new node. This script finds every
# storage with a "nodes" restriction and adds the node to it.
#
# Run as root on any cluster node (storage.cfg is cluster-wide).
#
# Usage:
#   pve-add-node-to-storage.sh                  # add THIS node, ask before changing
#   pve-add-node-to-storage.sh -n pve3          # add node pve3
#   pve-add-node-to-storage.sh -n pve3 -s NAS   # only the storage named NAS
#   pve-add-node-to-storage.sh -y               # no confirmation prompt
#   pve-add-node-to-storage.sh --dry-run        # show what would change

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

print_info()    { echo -e "${GREEN}[INFO]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1"; }

STORAGE_CFG="/etc/pve/storage.cfg"
NODE="$(hostname)"
ONLY_STORAGE=""
ASSUME_YES=0
DRY_RUN=0

while [ $# -gt 0 ]; do
    case "$1" in
        -n|--node)    NODE="$2"; shift 2 ;;
        -s|--storage) ONLY_STORAGE="$2"; shift 2 ;;
        -y|--yes)     ASSUME_YES=1; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -h|--help)    sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) print_error "Unknown option: $1"; exit 1 ;;
    esac
done

if [ "$EUID" -ne 0 ]; then
    print_error "This script must be run as root"
    exit 1
fi

if ! command -v pvesm &>/dev/null || [ ! -r "$STORAGE_CFG" ]; then
    print_error "This does not look like a Proxmox VE node ($STORAGE_CFG not found)"
    exit 1
fi

# Warn (don't block) if the node isn't known to the cluster yet
if [ -d /etc/pve/nodes ] && [ ! -d "/etc/pve/nodes/$NODE" ]; then
    print_warning "Node '$NODE' not found in /etc/pve/nodes - has it joined the cluster?"
fi

print_info "Node to add: $NODE"
echo

# Parse storage.cfg -> "id<TAB>type<TAB>nodes" for each storage that has a nodes line
mapfile -t RESTRICTED < <(awk '
    /^[A-Za-z0-9_-]+:[ \t]+/ {
        if (id != "" && nodes != "") print id "\t" type "\t" nodes
        type = $1; sub(/:$/, "", type); id = $2; nodes = ""; next
    }
    /^[ \t]+nodes[ \t]+/ { nodes = $2 }
    END { if (id != "" && nodes != "") print id "\t" type "\t" nodes }
' "$STORAGE_CFG")

if [ ${#RESTRICTED[@]} -eq 0 ]; then
    print_info "No storage is restricted to specific nodes - nothing to do."
    exit 0
fi

# Work out which storages need the node added
declare -a TODO_ID TODO_NODES
for line in "${RESTRICTED[@]}"; do
    IFS=$'\t' read -r id type nodes <<<"$line"

    if [ -n "$ONLY_STORAGE" ] && [ "$id" != "$ONLY_STORAGE" ]; then
        continue
    fi

    if [[ ",$nodes," == *",$NODE,"* ]]; then
        echo "  $id ($type): already includes $NODE  [$nodes]"
        continue
    fi

    echo "  $id ($type): $nodes  ->  $nodes,$NODE"
    TODO_ID+=("$id")
    TODO_NODES+=("$nodes,$NODE")
done
echo

if [ -n "$ONLY_STORAGE" ] && ! printf '%s\n' "${RESTRICTED[@]}" | cut -f1 | grep -qx "$ONLY_STORAGE"; then
    print_error "Storage '$ONLY_STORAGE' not found, or it is not restricted to specific nodes"
    exit 1
fi

if [ ${#TODO_ID[@]} -eq 0 ]; then
    print_info "$NODE is already in every restricted storage - nothing to do."
    exit 0
fi

if [ "$DRY_RUN" -eq 1 ]; then
    print_info "Dry run - no changes made."
    exit 0
fi

if [ "$ASSUME_YES" -ne 1 ]; then
    read -p "Apply these changes? (y/n): " CONFIRM
    if [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]]; then
        print_warning "Cancelled by user"
        exit 0
    fi
fi

BACKUP="/root/storage.cfg.backup.$(date +%Y%m%d_%H%M%S)"
cp "$STORAGE_CFG" "$BACKUP"
print_info "Backed up storage.cfg to $BACKUP"

FAILED=0
for i in "${!TODO_ID[@]}"; do
    if pvesm set "${TODO_ID[$i]}" --nodes "${TODO_NODES[$i]}"; then
        print_info "Updated ${TODO_ID[$i]}"
    else
        print_error "Failed to update ${TODO_ID[$i]}"
        FAILED=1
    fi
done

echo
print_info "Current status on $NODE:"
pvesm status 2>/dev/null || true

[ "$FAILED" -eq 0 ] || exit 1
