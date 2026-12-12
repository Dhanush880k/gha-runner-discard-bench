#!/usr/bin/env bash
set -euo pipefail

usage="usage: bench.sh <default|nodiscard> <results.tsv>"
job_mode="${1:?$usage}"
results="${2:?$usage}"

label="${BENCH_LABEL:-unknown}"
rep="${BENCH_REP:-0}"
rounds="${BENCH_SYNTHETIC_ROUNDS:-4}"
small_files="${BENCH_SMALL_FILES:-100000}"
small_bytes="${BENCH_SMALL_BYTES:-16384}"
large_files="${BENCH_LARGE_FILES:-8}"
large_bytes="${BENCH_LARGE_BYTES:-268435456}"
workdir="${BENCH_WORKDIR:-/var/tmp/discard-bench}"
drain_timeout_s="${BENCH_DRAIN_TIMEOUT_S:-300}"
preinstalled_dirs=(
    /usr/local/lib/android
    /usr/share/dotnet
    /opt/hostedtoolcache/CodeQL
    /usr/local/.ghcup
    /usr/share/swift
)

case "$job_mode" in
    default | nodiscard) ;;
    *)
        echo "$usage" >&2
        exit 2
        ;;
esac

root_majmin="$(findmnt --noheadings --first-only --output MAJ:MIN --target /)"
root_sys="$(readlink -f "/sys/dev/block/${root_majmin// /}")"
if [[ -e "$root_sys/partition" ]]; then
    disk_sys="$(dirname "$root_sys")"
else
    disk_sys="$root_sys"
fi
disk_name="$(basename "$disk_sys")"

one_line() {
    tr --squeeze-repeats '[:space:]' ' ' | sed --expression 's/^ //' --expression 's/ $//'
}

or_unknown() {
    local value
    value="$(one_line)"
    printf '%s\n' "${value:-unknown}"
}

read_file() {
    cat "$1" 2>/dev/null || true
}

azure_metadata() {
    curl --silent --fail --max-time 2 --noproxy '*' --header 'Metadata: true' \
        "http://169.254.169.254/metadata/instance/compute/$1" 2>/dev/null || true
}

aws_metadata() {
    local token
    token="$(curl --silent --fail --max-time 2 --noproxy '*' --request PUT \
        --header 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
        http://169.254.169.254/latest/api/token 2>/dev/null || true)"
    curl --silent --fail --max-time 2 --noproxy '*' --header "X-aws-ec2-metadata-token: $token" \
        "http://169.254.169.254/latest/meta-data/$1" 2>/dev/null || true
}

vendor="$(read_file /sys/class/dmi/id/sys_vendor | or_unknown)"
case "$vendor" in
    Microsoft*)
        vm_size="$(azure_metadata 'vmSize?api-version=2021-02-01&format=text' | or_unknown)"
        os_disk="$(azure_metadata 'storageProfile/osDisk?api-version=2021-02-01&format=json' |
            { jq --compact-output '{caching, diskSizeGB, ephemeral: .diffDiskSettings.option, storage: .managedDisk.storageAccountType}' 2>/dev/null || true; } | or_unknown)"
        ;;
    Amazon*)
        vm_size="$(aws_metadata instance-type | or_unknown)"
        os_disk=unknown
        ;;
    *)
        vm_size=unknown
        os_disk=unknown
        ;;
esac
cpu_model="$(lscpu | sed --quiet 's/^Model name:[[:space:]]*//p' | head -n 1 | or_unknown)"
cpus="$(nproc)"
mem_gib="$(awk '/^MemTotal:/ { printf "%.0f", $2 / 1048576 }' /proc/meminfo)"
describe_disk() {
    local sys="$1" model
    if [[ -e "$sys/partition" ]]; then sys="$(dirname "$sys")"; fi
    model="$(read_file "$sys/device/model" | one_line)"
    printf '%s' "$(basename "$sys")${model:+ ($model)}"
}

backing_disks() {
    local slave described=""
    for slave in "$disk_sys"/slaves/*; do
        [[ -e "$slave" ]] || continue
        described+="${described:+ + }$(describe_disk "$(readlink -f "$slave")")"
    done
    printf '%s' "$described"
}

if [[ -n "$(backing_disks)" ]]; then
    disk_model="device-mapper on $(backing_disks)"
else
    disk_model="$(read_file "$disk_sys/device/model" | or_unknown)"
fi
discard_max_bytes="$(read_file "$disk_sys/queue/discard_max_bytes" | or_unknown)"
disk_rotational="$(read_file "$disk_sys/queue/rotational" | or_unknown)"

now_us() {
    printf '%s' "${EPOCHREALTIME/[.,]/}"
}

seconds() {
    printf '%d.%03d' "$(($1 / 1000000))" "$((($1 % 1000000) / 1000))"
}

disk_stat() {
    local -a fields
    read -r -a fields <"$disk_sys/stat"
    printf '%s\n' "${fields[$1]}"
}

discard_ios() { disk_stat 11; }
discard_sectors() { disk_stat 13; }
discard_ticks_ms() { disk_stat 14; }

root_discard_state() {
    if findmnt --noheadings --first-only --output OPTIONS --target / | tr ',' '\n' | grep --quiet --line-regexp discard; then
        echo on
    else
        echo off
    fi
}

set_root_discard() {
    local want="$1" option
    if [[ "$want" == on ]]; then option=discard; else option=nodiscard; fi
    sudo mount --options "remount,$option" /
    if [[ "$(root_discard_state)" != "$want" ]]; then
        echo "remount,$option did not change the discard state of /" >&2
        exit 1
    fi
}

root_used_kib() {
    df --output=used --block-size=1K / | tail -n 1 | tr -d ' '
}

wait_for_discard_idle() {
    local start last_change now previous current
    start="$(now_us)"
    last_change="$start"
    previous="$(discard_ios)"
    while true; do
        sleep 1
        now="$(now_us)"
        current="$(discard_ios)"
        if [[ "$current" != "$previous" ]]; then
            previous="$current"
            last_change="$now"
        elif ((now - last_change >= 3000000)); then
            break
        fi
        if ((now - start >= drain_timeout_s * 1000000)); then
            echo "discard counters still moving after ${drain_timeout_s}s" >&2
            last_change="$now"
            break
        fi
    done
    echo "$((last_change - start))"
}

measure_delete() {
    local workload="$1" round="$2" target="$3"
    local state used_before ios_before sectors_before ticks_before
    local t0 t1 t2 drain_us used_after
    state="$(root_discard_state)"
    used_before="$(root_used_kib)"
    ios_before="$(discard_ios)"
    sectors_before="$(discard_sectors)"
    ticks_before="$(discard_ticks_ms)"

    t0="$(now_us)"
    sudo rm --recursive --force "$target"
    t1="$(now_us)"
    sync --file-system /
    t2="$(now_us)"
    drain_us="$(wait_for_discard_idle)"
    used_after="$(root_used_kib)"

    if sudo test -e "$target"; then
        echo "$target still exists after rm" >&2
        exit 1
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$label" "${ImageOS:-unknown}" "${ImageVersion:-unknown}" "$(uname -m)" \
        "$vendor" "$vm_size" "$cpu_model" "$cpus" "$mem_gib" \
        "$disk_name" "$disk_model" "$disk_rotational" "$discard_max_bytes" "$(uname -r)" \
        "$job_mode" "$rep" "$workload" "$round" "$state" \
        "$(seconds "$((t1 - t0))")" "$(seconds "$((t2 - t1))")" "$(seconds "$drain_us")" \
        "$(($(discard_ios) - ios_before))" \
        "$((($(discard_sectors) - sectors_before) / 2048))" \
        "$(($(discard_ticks_ms) - ticks_before))" \
        "$(((used_before - used_after) / 1024))" | tee -a "$results"
}

create_synthetic_tree() {
    local target="$1"
    python3 - "$target" "$small_files" "$small_bytes" "$large_files" "$large_bytes" <<'PY'
import os
import sys

target = sys.argv[1]
small_files, small_bytes, large_files, large_bytes = map(int, sys.argv[2:6])
small = os.urandom(small_bytes)
chunk = os.urandom(1 << 20)

for index in range(small_files):
    if index % 1000 == 0:
        directory = os.path.join(target, "small", f"{index // 1000:05d}")
        os.makedirs(directory, exist_ok=True)
    with open(os.path.join(directory, f"{index:08d}"), "wb") as handle:
        handle.write(small)

os.makedirs(os.path.join(target, "large"), exist_ok=True)
for index in range(large_files):
    with open(os.path.join(target, "large", f"{index:04d}"), "wb") as handle:
        remaining = large_bytes
        while remaining > 0:
            handle.write(chunk[: min(len(chunk), remaining)])
            remaining -= len(chunk)
PY
    sync --file-system /
    echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
}

print_environment() {
    local root_device
    root_device="$(findmnt --noheadings --first-only --output SOURCE --target /)"
    echo "::group::machine and disk"
    echo "label=$label image=${ImageOS:-unknown} version=${ImageVersion:-unknown} kernel=$(uname -r) arch=$(uname -m)"
    echo "host=$vendor product=$(read_file /sys/class/dmi/id/product_name | or_unknown) vm_size=$vm_size"
    echo "cpu=$cpu_model cpus=$cpus mem_gib=$mem_gib"
    echo "os_disk=$os_disk"
    echo "root_disk=$disk_name model=$disk_model rotational=$disk_rotational discard_max_bytes=$discard_max_bytes"
    sudo dmsetup table 2>/dev/null || true
    lsblk --output NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT,TRAN,ROTA,MODEL,VENDOR,SCHED,DISC-GRAN,DISC-MAX || true
    for attribute in rotational scheduler nr_requests discard_granularity discard_max_bytes discard_max_hw_bytes write_cache; do
        echo "$disk_name queue/$attribute=$(cat "$disk_sys/queue/$attribute" 2>/dev/null || echo n/a)"
    done
    echo "::endgroup::"
    echo "::group::root filesystem"
    findmnt --target / --output SOURCE,FSTYPE,OPTIONS
    cat /proc/cmdline
    grep --invert-match '^#' /etc/fstab || true
    df --human-readable --print-type /
    sudo tune2fs -l "$root_device" 2>/dev/null |
        grep --ignore-case --extended-regexp 'features|mount options|block size|inode size|journal' || true
    uptime
    echo "::endgroup::"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        {
            echo "- runner: \`$label\` image \`${ImageOS:-unknown}\` \`${ImageVersion:-unknown}\` kernel \`$(uname -r)\`"
            echo "- machine: $vendor \`$vm_size\`, $cpu_model, $cpus vCPU, $mem_gib GiB"
            echo "- root disk: \`$disk_name\` model \`$disk_model\` rotational \`$disk_rotational\` discard_max_bytes \`$discard_max_bytes\` os_disk \`$os_disk\`"
            echo "- root mount: \`$(findmnt --noheadings --first-only --output OPTIONS --target /)\`"
        } >>"$GITHUB_STEP_SUMMARY"
    fi
}

if [[ ! -s "$results" ]]; then
    printf 'label\timage\timage_version\tarch\tvendor\tvm_size\tcpu\tcpus\tmem_gib\tdisk\tdisk_model\tdisk_rotational\tdiscard_max_bytes\tkernel\tjob_mode\trep\tworkload\tround\tdiscard\trm_s\tsync_s\tdrain_s\tdiscard_ios\tdiscard_mib\tdiscard_ticks_ms\tfreed_mib\n' >"$results"
fi

print_environment

if [[ "$job_mode" == nodiscard ]]; then
    set_root_discard off
fi

for directory in "${preinstalled_dirs[@]}"; do
    if sudo test -d "$directory"; then
        measure_delete "preinstalled:$directory" 0 "$directory"
    fi
done

if [[ "$(findmnt --noheadings --first-only --output TARGET --target "$(dirname "$workdir")")" != / ]]; then
    echo "$workdir is not on the root filesystem" >&2
    exit 1
fi

for ((round = 1; round <= rounds; round++)); do
    if (((round + rep) % 2 == 0)); then
        set_root_discard on
    else
        set_root_discard off
    fi
    sudo rm --recursive --force "$workdir"
    mkdir --parents "$workdir"
    create_synthetic_tree "$workdir"
    measure_delete synthetic "$round" "$workdir"
done
