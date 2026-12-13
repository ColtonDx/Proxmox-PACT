#!/bin/bash
# shellcheck disable=SC2034  # constants are consumed by the scripts that source this file

################################################################################
# Shared constants and helpers for build.sh and proxmox.sh.
#
# This is the single place for values both scripts must agree on. build.sh sources it
# from its own directory, and ships it next to proxmox.sh to the Proxmox host, so the
# two can never drift apart. Sourcing it has no side effects.
################################################################################

# Directory this file lives in; distros.list is expected next to it.
PACT_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- VMID layout ---------------------------------------------------------------------
# Templates live at VMID_BASE + distro offset (+100 for the Packer template). While a
# template is being replaced, the new one is built at a temporary VMID of
# PACT_TEMP_VMID_OFFSET + the final VMID. VMID_BASE is capped so every final VMID stays
# below 100000000: the temporary range (900000100 ... 999999999) can then never overlap
# a final VMID, and every temporary VMID is a valid Proxmox VMID (maximum 999999999).
PACT_TEMP_VMID_OFFSET=900000000
PACT_VMID_MIN=100
PACT_VMID_BASE_MAX=99999000

# --- Ownership tags ------------------------------------------------------------------
# Every VM PACT creates carries the tag "pact" and "pact-run-<run id>". Base templates
# built for the Packer phase also carry "pact-intermediate". Only VMs with the "pact" tag
# are ever removed automatically, and never one belonging to the running run.
PACT_TAG="pact"
PACT_TAG_RUN_PREFIX="pact-run-"
PACT_TAG_INTERMEDIATE="pact-intermediate"

# --- Image customisation ---------------------------------------------------------------
# Packages proxmox.sh installs into every cloud image with virt-customize before it becomes
# a template. The CI boot test (.github/scripts/boot-test.sh) applies the same step.
PACT_IMAGE_PACKAGES="qemu-guest-agent,bash-completion"

# --- Input patterns (used by build.sh and re-checked by proxmox.sh) -------------------
PACT_RE_STORAGE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
PACT_RE_USER='^[A-Za-z_][A-Za-z0-9_.-]{0,31}$'
PACT_RE_HOST='^[A-Za-z0-9][A-Za-z0-9._:-]{0,252}$'
PACT_RE_NODE='^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$'
PACT_RE_DISTROS='^[a-z0-9]+(,[a-z0-9]+)*$'
PACT_RE_RUN_ID='^[0-9]{1,30}$'
# A Cloud-Init password that already is a crypt hash; Proxmox keeps such a value as it is
# (its own pattern: ^\$(?:[156]|2[ay])(\$.+){2}).
# shellcheck disable=SC2016  # a pattern, not an expansion
PACT_RE_CRYPT_HASH='^\$([156]|2[ay])(\$.+){2}'

# True when $1 is an acceptable VMID_BASE.
pact_valid_vmid_base() {
    [[ "$1" =~ ^[1-9][0-9]{2,7}$ ]] && [ "$1" -ge "$PACT_VMID_MIN" ] && [ "$1" -le "$PACT_VMID_BASE_MAX" ]
}

# Temporary VMID used while the template for final VMID $1 is (re)built.
pact_temp_vmid() {
    echo $(($1 + PACT_TEMP_VMID_OFFSET))
}

# Normalise a distro list: lower case, whitespace and commas collapse to single commas,
# no leading or trailing comma ("Debian12, ubuntu2404" -> "debian12,ubuntu2404").
pact_normalise_distros() {
    local d="${1,,}"
    d="$(printf '%s' "$d" | tr -s '[:space:],' ',')"
    d="${d#,}"
    printf '%s' "${d%,}"
}

# --- Distro list -----------------------------------------------------------------------
# Every distro is defined once, in distros.list (see the comments at its top). It is read
# as data here, never sourced. After pact_load_distros:
#   PACT_DISTRO_IDS           every id, in file order
#   PACT_RELEASED_DISTRO_IDS  the ids "all" selects (status released)
#   PACT_STAGED_DISTRO_IDS    pre-staged ids (only built when named exactly)
#   PACT_DISTRO_FAMILIES      family names, in order of first appearance
#   PACT_DISTRO_NAME[id], PACT_DISTRO_OFFSET[id], PACT_DISTRO_FAMILY[id],
#   PACT_DISTRO_STATUS[id], PACT_DISTRO_FILE[id], PACT_DISTRO_URL[id],
#   PACT_DISTRO_SUM_URL[id], PACT_DISTRO_ALGO[id]

# Load and validate the distro list: $1, else $PACT_DISTROS_FILE, else distros.list next to
# this file. Returns 1 with a message naming the line on any malformed entry.
pact_load_distros() {
    local file="${1:-${PACT_DISTROS_FILE:-$PACT_COMMON_DIR/distros.list}}"
    local line n=0 id name offset family status filename url sum_url algo extra known err
    local re_url='^https://[A-Za-z0-9._~:/?#@!&+,=%-]+$'
    declare -ga PACT_DISTRO_IDS=() PACT_RELEASED_DISTRO_IDS=() PACT_STAGED_DISTRO_IDS=() PACT_DISTRO_FAMILIES=()
    declare -gA PACT_DISTRO_NAME=() PACT_DISTRO_OFFSET=() PACT_DISTRO_FAMILY=() PACT_DISTRO_STATUS=() \
        PACT_DISTRO_FILE=() PACT_DISTRO_URL=() PACT_DISTRO_SUM_URL=() PACT_DISTRO_ALGO=()
    local -A seen_offset=()
    if [ ! -r "$file" ]; then
        echo "Error: distro list $file not found (it must be next to pact-common.sh)." >&2
        return 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        read -r id name offset family status filename url sum_url algo extra <<< "$line"
        err=""
        if [ -z "$algo" ] || [ -n "$extra" ]; then
            err="expected 9 fields (id name offset family status filename image_url sum_url algo)"
        elif ! [[ "$id" =~ ^[a-z][a-z0-9]*$ ]] || [ "$id" = all ]; then
            err="invalid id '$id' (lower-case letters and digits, not 'all')"
        elif [ -n "${PACT_DISTRO_NAME[$id]+x}" ]; then
            err="duplicate id '$id'"
        elif ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,40}$ ]]; then
            err="invalid name '$name' (letters, digits, '.', '-')"
        elif ! [[ "$offset" =~ ^[0-9]{1,2}$ ]]; then
            err="offset '$offset' must be a number from 0 to 99"
        elif [ -n "${seen_offset[$((10#$offset))]+x}" ]; then
            err="offset $offset is already used by ${seen_offset[$((10#$offset))]}"
        elif ! [[ "$family" =~ ^[a-z][a-z0-9]*$ ]] || [ "$family" = all ]; then
            err="invalid family '$family'"
        elif [ "$status" != released ] && [ "$status" != staged ]; then
            err="status '$status' must be released or staged"
        elif ! [[ "$filename" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
            err="invalid filename '$filename'"
        elif ! [[ "$url" =~ $re_url ]]; then
            err="image_url '$url' is not a plain https URL"
        elif ! [[ "$sum_url" =~ $re_url ]]; then
            err="sum_url '$sum_url' is not a plain https URL"
        elif [ "$algo" != sha256 ] && [ "$algo" != sha512 ]; then
            err="algo '$algo' must be sha256 or sha512"
        fi
        if [ -n "$err" ]; then
            echo "Error: $file line $n: $err" >&2
            return 1
        fi
        offset=$((10#$offset))
        seen_offset[$offset]="$id"
        PACT_DISTRO_IDS+=("$id")
        PACT_DISTRO_NAME[$id]="$name"
        PACT_DISTRO_OFFSET[$id]="$offset"
        PACT_DISTRO_FAMILY[$id]="$family"
        PACT_DISTRO_STATUS[$id]="$status"
        PACT_DISTRO_FILE[$id]="$filename"
        PACT_DISTRO_URL[$id]="$url"
        PACT_DISTRO_SUM_URL[$id]="$sum_url"
        PACT_DISTRO_ALGO[$id]="$algo"
        if [ "$status" = staged ]; then PACT_STAGED_DISTRO_IDS+=("$id"); else PACT_RELEASED_DISTRO_IDS+=("$id"); fi
        [[ " ${PACT_DISTRO_FAMILIES[*]} " == *" $family "* ]] || PACT_DISTRO_FAMILIES+=("$family")
    done < "$file"
    if [ "${#PACT_DISTRO_IDS[@]}" -eq 0 ]; then
        echo "Error: $file defines no distros." >&2
        return 1
    fi
    # A family name that is also an id would make a selection ambiguous.
    for known in "${PACT_DISTRO_FAMILIES[@]}"; do
        if [ -n "${PACT_DISTRO_NAME[$known]+x}" ]; then
            echo "Error: $file: '$known' is both a family and a distro id." >&2
            return 1
        fi
    done
}

# True when distro id $1 is pre-staged.
pact_is_staged() {
    [ "${PACT_DISTRO_STATUS[$1]:-}" = staged ]
}

# Released members of family $1, space-separated, in file order.
pact_family_members() {
    local id members=()
    for id in "${PACT_RELEASED_DISTRO_IDS[@]}"; do
        [ "${PACT_DISTRO_FAMILY[$id]}" = "$1" ] && members+=("$id")
    done
    echo "${members[*]}"
}

# Resolve a distro selection into the ids it names (needs pact_load_distros first).
# Accepts ids, family names, "all", and any id prefix ("ubuntu24"), separated by commas
# and/or whitespace in any case ("Debian12, ubuntu2404"). "all", families and prefixes
# select released distros only; a pre-staged distro is selected by its exact id alone.
# Empty or "all" prints every released id in file order; anything else prints the
# de-duplicated ids sorted by name. Unknown items, or items that match only pre-staged
# distros, print an error and return 1.
pact_resolve_distros() {
    local norm token id matched staged_only
    local -a tokens=() picked=() bad=() staged=()
    norm="$(pact_normalise_distros "$1")"
    if [ -z "$norm" ] || [ "$norm" = all ]; then
        echo "${PACT_RELEASED_DISTRO_IDS[*]}"
        return 0
    fi
    IFS=',' read -r -a tokens <<< "$norm"
    for token in "${tokens[@]}"; do
        if [ "$token" = all ]; then
            picked+=("${PACT_RELEASED_DISTRO_IDS[@]}")
            continue
        fi
        matched=false staged_only=false
        for id in "${PACT_DISTRO_IDS[@]}"; do
            if [ "$id" = "$token" ]; then
                picked+=("$id"); matched=true
            elif [ "${PACT_DISTRO_FAMILY[$id]}" = "$token" ] || [[ "$id" == "$token"* ]]; then
                if pact_is_staged "$id"; then
                    staged_only=true
                else
                    picked+=("$id"); matched=true
                fi
            fi
        done
        if [ "$matched" = false ]; then
            if [ "$staged_only" = true ]; then staged+=("$token"); else bad+=("$token"); fi
        fi
    done
    if [ "${#bad[@]}" -gt 0 ]; then
        echo "Error: unknown distro(s): ${bad[*]}" >&2
        echo "Valid: all, a family (${PACT_DISTRO_FAMILIES[*]}), or one of: ${PACT_DISTRO_IDS[*]}" >&2
        return 1
    fi
    if [ "${#staged[@]}" -gt 0 ]; then
        echo "Error: ${staged[*]} matches only pre-staged distros - name one explicitly to build it." >&2
        echo "Pre-staged: ${PACT_STAGED_DISTRO_IDS[*]}" >&2
        return 1
    fi
    printf '%s\n' "${picked[@]}" | sort -u | tr '\n' ' ' | xargs
}

# POSIX-safe single-quoting of one word, so any remote shell parses it back to exactly $1.
pact_shquote() {
    local s="$1" q="'"
    printf "'%s'" "${s//$q/$q\\$q$q}"
}

# Path of the host-wide run lock. PACT_LOCK_FILE overrides it (used by the tests).
pact_lock_file() {
    local d
    if [ -n "${PACT_LOCK_FILE:-}" ]; then
        printf '%s' "$PACT_LOCK_FILE"
        return 0
    fi
    for d in /run/lock /var/lock "${TMPDIR:-/tmp}"; do
        if [ -d "$d" ] && [ -w "$d" ]; then
            printf '%s' "$d/pact-proxmox.lock"
            return 0
        fi
    done
    return 1
}
