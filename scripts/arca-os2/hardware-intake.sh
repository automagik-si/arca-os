#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
umask 077

cert_dir='' sanitized=false
while [ "$#" -gt 0 ]; do
    case "$1" in
        --sanitized) sanitized=true; shift ;;
        --cert-dir) [ "$#" -ge 2 ] || exit 2; cert_dir=$2; shift 2 ;;
        -h|--help)
            printf '%s\n' 'Usage: hardware-intake.sh [--sanitized] [--cert-dir DIR]'
            exit 0 ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done

section() { printf '\n--- %s ---\n' "$1"; }
one() {
    [ -r "$1" ] || return 0
    IFS= read -r value <"$1" || :
    printf '%s=%s\n' "${1##*/}" "$value"
}
available() { command -v "$1" >/dev/null 2>&1; }
driver() {
    if [ -L "$1/driver" ]; then
        name=$(readlink "$1/driver")
        printf 'driver=%s\n' "${name##*/}"
    fi
}

section 'CPU, memory and NUMA'
awk -F: '/^vendor_id[[:space:]]|^model name[[:space:]]|^cpu cores[[:space:]]/ {print $0; if (++n==3) exit}' /proc/cpuinfo
awk '/^processor[[:space:]]/ {n++} END {print "logical_cpus=" n}' /proc/cpuinfo
awk '/^MemTotal:/ {print}' /proc/meminfo
for node in /sys/devices/system/node/node[0-9]*; do
    [ -d "$node" ] || continue
    printf '%s\n' "${node##*/}"
    one "$node/cpulist"
    awk '/MemTotal/ {print}' "$node/meminfo"
done

section 'BIOS, board, CPU and RAM'
for entry in bios_vendor bios_version bios_date board_vendor board_name board_version product_name; do
    one "/sys/class/dmi/id/$entry"
done
if available dmidecode; then
    if $sanitized; then
        dmidecode -t bios -t baseboard -t processor -t memory 2>/dev/null |
            awk '!/Serial Number:|Asset Tag:|Part Number:|UUID:|Manufacturer Access:/' || :
    else
        dmidecode -t bios -t baseboard -t processor -t memory 2>/dev/null || printf 'dmidecode needs root\n'
    fi
fi

section 'Block devices (bytes)'
if available lsblk; then
    lsblk -b -o NAME,MODEL,SIZE,ROTA,TRAN,TYPE || :
else
    for block in /sys/class/block/*; do
        [ -r "$block/size" ] || continue
        printf '%s\n' "${block##*/}"
        one "$block/size"
        one "$block/device/model"
        one "$block/queue/rotational"
    done
fi

section 'PCI IDs and bindings (NIC, NVMe, HBA, GPU and BMC)'
if available lspci; then lspci -nnk || :; fi
for pci in /sys/bus/pci/devices/*; do
    [ -r "$pci/class" ] || continue
    IFS= read -r class <"$pci/class"
    case "$class" in
        0x01*|0x02*|0x03*|0x0c07*|0x0c05*)
            printf '%s %s\n' "${pci##*/}" "$class"
            for attr in vendor device subsystem_vendor subsystem_device; do one "$pci/$attr"; done
            driver "$pci" ;;
    esac
done

section 'NICs and current link speeds'
for net in /sys/class/net/*; do
    [ -d "$net/device" ] || continue
    printf '%s\n' "${net##*/}"
    driver "$net/device"
    one "$net/device/vendor"
    one "$net/device/device"
    one "$net/operstate"
    one "$net/speed" 2>/dev/null || :
done

section 'TPM 2.0 devices and PCR banks'
for tpm in /dev/tpm*; do [ ! -e "$tpm" ] || printf '%s\n' "$tpm"; done
if [ -c /dev/tpmrm0 ]; then
    printf '%s\n' 'tpm2_resource_manager=present'
else
    printf '%s\n' 'tpm2_resource_manager=missing (production provisioning requires TPM 2.0)'
fi
for tpm in /sys/class/tpm/tpm[0-9]*; do
    [ -d "$tpm" ] || continue
    printf '%s\n' "$tpm"
    one "$tpm/tpm_version_major"
    one "$tpm/device/description"
    driver "$tpm/device"
    for bank in "$tpm"/pcr-*; do [ ! -d "$bank" ] || printf 'pcr_bank=%s\n' "${bank##*/}"; done
done
if available tpm2_getcap && [ -c /dev/tpmrm0 ]; then
    tpm2_getcap -T device:/dev/tpmrm0 pcrs 2>/dev/null || :
fi
if available tpm2_getcap; then
    tpm2_getcap properties-fixed 2>/dev/null || :
fi
if [ ! -d /sys/class/tpm/tpm0/pcr-sha256 ]; then
    printf '%s\n' 'pcr-sha256=missing (production provisioning requires the SHA-256 PCR bank)'
fi

section 'UEFI Secure Boot, SetupMode and factory dbDefault certificates'
uefi=/sys/firmware/efi/efivars
global=8be4df61-93ca-11d2-aa0d-00e098032b8c
for var in SetupMode SecureBoot; do
    if [ -r "$uefi/$var-$global" ]; then
        printf '%s=' "$var"
        cat "$uefi/$var-$global" | od -An -tu1 -j4 -N1 | tr -d ' '
    else
        printf '%s=unavailable\n' "$var"
    fi
done
db=$uefi/dbDefault-$global
if [ -r "$db" ]; then
    if [ -n "$cert_dir" ]; then mkdir -p -- "$cert_dir"; fi
    # ESL offsets are relative to the variable payload after the four attribute bytes.
    cat "$db" | od -An -v -tu1 -j4 | awk '
        function le(i) { return b[i] + 256*b[i+1] + 65536*b[i+2] + 16777216*b[i+3] }
        { for (i=1; i<=NF; i++) b[++n]=$i }
        END {
            if (!n) exit 1
            for (p=1; p<=n; p+=size) {
                size=le(p+16); header=le(p+20); entry=le(p+24)
                if (p+27>n || size<28+header || p+size-1>n || entry<=16 || (size-28-header)%entry) exit 1
                guid=""
                for (j=0; j<16; j++) guid=guid sprintf("%02x",b[p+j])
                if (guid!="a159c0a5e494a74a87b5ab155c2bf072") continue
                for (j=p+28+header; j<p+size; j+=entry) print j+19, entry-16
            }
        }
    ' | (
        count=0
        while read -r offset bytes; do
            count=$((count + 1))
            printf 'dbDefault X.509 entry %d (%d bytes)\n' "$count" "$bytes"
            if available openssl && ! cat "$db" | dd bs=1 skip="$offset" count="$bytes" status=none |
                openssl x509 -inform DER -noout -subject -issuer -fingerprint -sha256 2>/dev/null; then
                printf 'Warning: could not parse dbDefault X.509 entry %d\n' "$count" >&2
            fi
            if [ -n "$cert_dir" ]; then
                if ! (set -C; cat "$db" | dd bs=1 skip="$offset" count="$bytes" status=none > "$cert_dir/dbDefault-$count.der"); then
                    printf 'Warning: could not export dbDefault X.509 entry %d\n' "$count" >&2
                fi
            fi
        done
        printf 'dbDefault X.509 entries reported: %d\n' "$count"
    )
else
    printf '%s\n' 'dbDefault unavailable (boot live Linux in UEFI mode, with efivarfs mounted)'
fi

section 'IPMI and BMC'
modprobe -a ipmi_si ipmi_devintf 2>/dev/null || true
for dev in /dev/ipmi* /sys/class/ipmi/ipmi*; do [ ! -e "$dev" ] || printf '%s\n' "$dev"; done
if available ipmitool; then
    ipmitool mc info 2>/dev/null || printf '%s\n' 'IPMI controller unavailable to this user'
fi
printf '\nConfirm with the operator: target disk, storage roles, fabric network, BMC virtual media and intended workloads.\n'
