#!/usr/bin/env bash
# Shared helpers for the CI image checks. Source this file; do not execute it.
#
# The distro list is read from Scripts/proxmox.sh itself (single source of truth): the
# DISTRO_METADATA and STAGED_DISTRO_IDS array literals are extracted and evaluated, so
# nothing else in proxmox.sh (which parses arguments and does real work) is executed.

# Repo root, assuming this file lives in <root>/.github/scripts/.
PACT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Populates DISTRO_METADATA and STAGED_DISTRO_IDS from Scripts/proxmox.sh.
load_distro_metadata() {
    local script="${1:-$PACT_ROOT/Scripts/proxmox.sh}" block
    block="$(sed -n '/^declare -a DISTRO_METADATA=(/,/^)/p' "$script")"
    [ -n "$block" ] || { echo "Could not find DISTRO_METADATA in $script" >&2; return 1; }
    eval "${block/declare -a/declare -ga}"
    block="$(sed -n '/^declare -a STAGED_DISTRO_IDS=(/,/)/p' "$script")"
    [ -n "$block" ] || { echo "Could not find STAGED_DISTRO_IDS in $script" >&2; return 1; }
    eval "${block/declare -a/declare -ga}"
    [ "${#DISTRO_METADATA[@]}" -gt 0 ] || { echo "DISTRO_METADATA is empty" >&2; return 1; }
}

# True when the given distro id is pre-staged.
is_staged() {
    local candidate="$1" staged
    for staged in "${STAGED_DISTRO_IDS[@]}"; do
        [ "$staged" = "$candidate" ] && return 0
    done
    return 1
}

# Prints the entry of DISTRO_METADATA whose id matches $1.
metadata_for() {
    local entry
    for entry in "${DISTRO_METADATA[@]}"; do
        [ "${entry%%|*}" = "$1" ] && { echo "$entry"; return 0; }
    done
    return 1
}

# Prints the lower-cased checksum listed for file name $2 in checksum file $1.
# Mirrors the parsing in verify_image_checksum() (Scripts/proxmox.sh); keep them in step.
lookup_checksum() {
    awk -v f="$2" '
        # BSD tagged: SHA256 (name) = hash
        /^[A-Za-z0-9]+ \(/ { n = $2; gsub(/[()]/, "", n); if (n == f) { print $NF; exit } next }
        # GNU coreutils: hash  name   (binary mode prefixes the name with *)
        NF >= 2            { n = $2; sub(/^\*/, "", n); if (n == f) { print $1; exit } }
    ' "$1" | tr '[:upper:]' '[:lower:]'
}
