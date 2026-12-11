#!/bin/bash

# ==============================================================================
# Script Name:  pci_topology_check.sh
# Description:  Shows CPU sockets, PCIe switches and attached NVMe, GPU and NIC
#               devices. Prints the three cross-type distance matrices and saves
#               indexed NVIDIA GPU/NVMe distances to JSON.
#
# Distance Metric:
#   - 0: Same Primary Bus (likely under the same PCIe Switch/Root Complex).
#   - 1: Same NUMA node, but on different primary buses.
#   - 2: Different NUMA nodes.
#   - ?: Unknown NUMA affinity (-1 in JSON).
#
# Dependencies: pciutils, lscpu, optional nvidia-smi (NVIDIA GPU indices)
# Usage:        sudo ./pci_topology_check.sh
# ==============================================================================

# --- Configuration ---
JSON_OUTPUT_FILE="/mnt/sys_GPU_NVMe_topology.json"

# --- Color Definitions ---
GREEN='\033[0;32m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

if [[ ! -t 1 || -n ${NO_COLOR:-} ]]; then
    GREEN='' CYAN='' MAGENTA='' YELLOW='' RED='' NC=''
fi

# --- Step 1: Dependency and Permission Checks ---
# Ensure the script is run as root for full accuracy and file write permissions
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}Error: This script must be run as root. Please use sudo.${NC}"
   exit 1
fi

# Check for dependencies
if ! command -v lspci &> /dev/null || ! command -v lscpu &> /dev/null; then
    echo -e "${RED}Error: Required command 'lspci' or 'lscpu' not found.${NC}"
    echo "Please install 'pciutils' and 'util-linux'."
    exit 1
fi

# Check if output file is writable
if ! touch "$JSON_OUTPUT_FILE" &>/dev/null; then
    echo -e "${RED}Error: Cannot write to output file ${JSON_OUTPUT_FILE}. Check permissions on /mnt/.${NC}"
    exit 1
fi

# --- Step 2: Find Devices and Collect Their Info ---

export LC_ALL=C
shopt -s nullglob
gpu_bdfs=() nvme_bdfs=() nic_bdfs=()
declare -A device_names nvme_paths parent_buses numa_nodes
declare -A gpu_indices gpu_models port_types pci_names labels socket_for_node

# A switch has one upstream port per visible hierarchy and many downstream
# ports. Only its upstream BDF represents the switch in the tree.
while read -r bdf port; do
    port_types[$bdf]=$port
done < <(lspci -Dvv -d ::0604 | awk '
    /^[^[:space:]]/ { bdf = $1 }
    /Express \(v[0-9]+\) Upstream Port/ { print bdf, "Switch" }
    /Express \(v[0-9]+\) Root Port/ { print bdf, "Root" }
')

while IFS=, read -r node socket; do
    [[ $node =~ ^[0-9]+$ && $socket =~ ^[0-9]+$ ]] || continue
    if [[ ${socket_for_node[$node]:-$socket} == "$socket" ]]; then
        socket_for_node[$node]=$socket
    else
        socket_for_node[$node]=unknown
    fi
done < <(lscpu --physical -p=NODE,SOCKET)

if command -v nvidia-smi >/dev/null; then
    while IFS=, read -r index bdf model; do
        [[ $index =~ ^[0-9]+$ ]] || continue
        # nvidia-smi reports an eight-digit PCI domain, sysfs uses four.
        bdf=${bdf# }
        bdf=${bdf,,}
        [[ $bdf == 0000????:* ]] && bdf=${bdf:4}
        gpu_indices[$bdf]=$index
        gpu_models[$bdf]=${model# }
    done < <(nvidia-smi --query-gpu=index,pci.bus_id,name --format=csv,noheader)
fi

while read -r bdf description; do
    device=/sys/bus/pci/devices/$bdf
    read -r class < "$device/class" || continue
    pci_names[$bdf]=${description#*: }
    names=()
    if [[ -n ${gpu_indices[$bdf]+x} ]]; then
        kind="GPU ${gpu_indices[$bdf]}"
    else
        case $class in
            0x010802) kind=NVMe ;;
            0x0302*)  kind=GPU ;;
            0x03*)
                render_nodes=("$device"/drm/renderD*)
                case $(<"$device/vendor") in
                    0x10de|0x1002|0x8086) kind=GPU ;;
                    *) kind=Display
                       (( ${#render_nodes[@]} )) && kind=GPU ;;
                esac
                ;;
            0x02*)    kind=NIC ;;
            0x0604*)  [[ ${port_types[$bdf]} == Switch ]] || continue
                      kind="PCIe Switch" ;;
            *)        continue ;;
        esac
    fi

    path=$(readlink -f "$device")
    parent=${path%/*}
    numa=$(<"$device/numa_node")
    numa_nodes[$bdf]=${numa:--1}
    # Match the existing metric: compare the domain:bus of the parent bridge.
    parent_bdf=${parent##*/}
    if [[ $parent_bdf == pci* ]]; then
        parent_buses[$bdf]=$parent_bdf
    else
        parent_buses[$bdf]=${parent_bdf%:*}
    fi
    device_color=''
    case $kind in
        NVMe)
            device_color=$GREEN
            for disk in "$device"/{nvme,snvme}/*/*n[0-9]*; do
                [[ -e /sys/class/block/${disk##*/} && ! -e $disk/partition ]] || continue
                names+=("/dev/${disk##*/}")
            done
            # The legacy JSON has one representative namespace per controller.
            nvme_bdfs+=("$bdf")
            nvme_paths[$bdf]=${names[0]:-N/A}
            device_names[$bdf]=${names[0]##*/}
            ;;
        NIC)
            device_color=$CYAN
            nic_bdfs+=("$bdf")
            for interface in "$device"/{infiniband,net}/*; do
                names+=("${interface##*/}")
            done
            printf -v nic_label '%s/' "${names[@]}"
            device_names[$bdf]=${nic_label%/}
            ;;
        GPU*)
            device_color=$MAGENTA
            gpu_bdfs+=("$bdf")
            if [[ -n ${gpu_indices[$bdf]+x} ]]; then
                device_names[$bdf]="GPU${gpu_indices[$bdf]}"
                kind=${device_names[$bdf]}
                pci_names[$bdf]=${gpu_models[$bdf]}
            fi
            ;;
    esac
    device_names[$bdf]=${device_names[$bdf]:-${bdf#0000:}}
    printf -v 'labels[$path]' '%b%-12s [PCI %s]  %s%s%s  [NUMA %s]%b' \
        "$device_color" "$kind" "$bdf" "${names[*]}" "${names[*]:+  }" "${pci_names[$bdf]}" "${numa:-?}" "${device_color:+$NC}"
done < <(lspci -D)

# Sort by physical socket and canonical sysfs path so ancestors are printed
# before their children, even when several switches are cascaded.
echo -e "${YELLOW}--- CPU / PCIe topology ---${NC}"
declare -A printed_ports
last_socket=
while read -r socket path; do
    if [[ $socket != "$last_socket" ]]; then
        printf '\nCPU socket %s\n' "$socket"
        last_socket=$socket
    fi
    indent='  '
    IFS=/ read -ra ancestors <<< "${path%/*}"
    for bdf in "${ancestors[@]}"; do
        [[ -n $bdf ]] || continue
        case ${port_types[$bdf]} in
            Root)   port_label="Root Port    [PCI $bdf]" ;;
            Switch) port_label="PCIe Switch  [PCI $bdf]  ${pci_names[$bdf]}" ;;
            *)      continue ;;
        esac
        if [[ ! ${printed_ports[$socket/$bdf]} ]]; then
            printf '%s%s\n' "$indent" "$port_label"
            printed_ports[$socket/$bdf]=1
        fi
        indent+='  '
    done
    printf '%s%s\n' "$indent" "${labels[$path]}"
    printed_ports[$socket/${path##*/}]=1
done < <(
    for path in "${!labels[@]}"; do
        # Prefer the root-side NUMA affinity, falling back to the endpoint.
        socket=unknown
        parent=$path
        while [[ $parent == /sys/devices/* ]]; do
            if [[ -r $parent/numa_node ]]; then
                node=$(<"$parent/numa_node")
                if [[ -n ${socket_for_node[${node:--1}]} ]]; then
                    socket=${socket_for_node[$node]}
                fi
            fi
            parent=${parent%/*}
        done
        printf '%s %s\n' "$socket" "$path"
    done | sort -k1,1V -k2,2
)

# Indexed GPUs first in numeric order, then unindexed GPUs in PCI order.
mapfile -t gpu_bdfs < <(
    for bdf in "${gpu_bdfs[@]}"; do
        printf '%s %s\n' "${gpu_indices[$bdf]:-unindexed}" "$bdf"
    done | sort -k1,1V -k2,2 | cut -d' ' -f2
)

# Set distance in the caller to avoid a subshell for each table cell.
get_distance() {
    local left=$1 right=$2
    if [[ ${parent_buses[$left]} == "${parent_buses[$right]}" ]]; then
        distance=0
    elif [[ ! ${numa_nodes[$left]} =~ ^[0-9]+$ || ! ${numa_nodes[$right]} =~ ^[0-9]+$ ]]; then
        distance=-1
    elif [[ ${numa_nodes[$left]} == "${numa_nodes[$right]}" ]]; then
        distance=1
    else
        distance=2
    fi
}

print_matrix() {
    local row_type=$1 col_type=$2
    local -n rows=$3 cols=$4
    local address row col name distance color addr_width=7 row_width=${#row_type}
    local -A col_widths
    printf '\n%b%s/%s%b  (%d x %d)\n' "$CYAN" "$row_type" "$col_type" "$NC" "${#rows[@]}" "${#cols[@]}"
    if (( ! ${#rows[@]} || ! ${#cols[@]} )); then
        echo '  No device pairs available.'
        return
    fi

    for row in "${rows[@]}"; do
        address=${row#0000:}
        (( ${#address} > addr_width )) && addr_width=${#address}
        name=${device_names[$row]}
        (( ${#name} > row_width )) && row_width=${#name}
    done
    printf '  %-*s  %-*s |' "$row_width" "$row_type" "$addr_width" 'PCI BDF'
    for col in "${cols[@]}"; do
        address=${col#0000:}
        name=${device_names[$col]}
        col_widths[$col]=$(( ${#name} > ${#address} ? ${#name} : ${#address} ))
        printf '  %*s' "${col_widths[$col]}" "$name"
    done
    printf '\n  %-*s  %*s |' "$row_width" '' "$addr_width" ''
    for col in "${cols[@]}"; do printf '  %*s' "${col_widths[$col]}" "${col#0000:}"; done
    printf '\n'
    for row in "${rows[@]}"; do
        printf '  %-*s  %-*s |' "$row_width" "${device_names[$row]}" "$addr_width" "${row#0000:}"
        for col in "${cols[@]}"; do
            get_distance "$row" "$col"
            case $distance in
                0) color=$GREEN ;;
                1) color=$YELLOW ;;
                2) color=$RED ;;
                *) color=$NC; distance='?' ;;
            esac
            printf '  %b%*s%b' "$color" "${col_widths[$col]}" "$distance" "$NC"
        done
        printf '\n'
    done
}

printf '\n%b--- PCIe distance matrices ---%b\n' "$YELLOW" "$NC"
echo '  0 = same upstream bridge bus   1 = same NUMA node   2 = different NUMA nodes   ? = unknown'
print_matrix GPU NVMe gpu_bdfs nvme_bdfs
print_matrix GPU NIC gpu_bdfs nic_bdfs
print_matrix NIC NVMe nic_bdfs nvme_bdfs

# Preserve the JSON format consumed by GPU/NVMe callers.
{
    printf '['
    separator=''
    for gpu in "${gpu_bdfs[@]}"; do
        [[ -n ${gpu_indices[$gpu]+x} ]] || continue
        for nvme in "${nvme_bdfs[@]}"; do
            get_distance "$gpu" "$nvme"
            printf '%s\n  {"gpu_index": %s, "gpu_bdf": "%s", "nvme_device": "%s", "nvme_bdf": "%s", "distance": %s}' \
                "$separator" "${gpu_indices[$gpu]}" "$gpu" "${nvme_paths[$nvme]}" "$nvme" "$distance"
            separator=','
        done
    done
    printf '\n]\n'
} > "$JSON_OUTPUT_FILE" || exit 1
printf '\nGPU/NVMe JSON  %s\n' "$JSON_OUTPUT_FILE"
