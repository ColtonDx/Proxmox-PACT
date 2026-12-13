#!/bin/bash
# shellcheck disable=SC2034  # constants are consumed by the scripts that source this file

################################################################################
# Shared constants and helpers for build.sh and proxmox.sh.
#
# This is the single place for values both scripts must agree on. build.sh sources it
# from its own directory, and ships it next to proxmox.sh to the Proxmox host, so the
# two can never drift apart. Sourcing it has no side effects.
################################################################################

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
