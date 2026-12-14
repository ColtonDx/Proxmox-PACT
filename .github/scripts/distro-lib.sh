#!/usr/bin/env bash
# Shared helpers for the CI image checks. Source this file; do not execute it.
#
# The distro list comes from Scripts/distros.list (the single source of truth), read with
# the same pact_load_distros/pact_resolve_distros functions build.sh and proxmox.sh use.

# Repo root, assuming this file lives in <root>/.github/scripts/.
PACT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# shellcheck source=Scripts/pact-common.sh
. "$PACT_ROOT/Scripts/pact-common.sh"

# Loads Scripts/distros.list into the PACT_DISTRO_* variables. $1, or else
# $PACT_DISTROS_FILE (used by the tests), names another list.
load_distro_metadata() {
    pact_load_distros "${1:-${PACT_DISTROS_FILE:-$PACT_ROOT/Scripts/distros.list}}"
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
