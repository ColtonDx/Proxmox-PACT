#!/usr/bin/env bash
# Prints the JSON array of distro ids the boot test should cover.
#
# Usage: select-distros.sh smoke | <selection> | <base-ref>
#   smoke        the smoke set below (one distro per family)
#   <selection>  anything build.sh --build-distros accepts: "all", a family, ids
#                ("debian12, fedora45"), resolved by pact_resolve_distros
#   <base-ref>   a git commit to diff against (pull requests): the distros whose line in
#                Scripts/distros.list changed, plus the smoke set; every released distro
#                when shared files (Ansible/, Packer/, Scripts/proxmox.sh,
#                Scripts/pact-common.sh, or the test harness itself) changed.
set -euo pipefail

# shellcheck source=.github/scripts/distro-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/distro-lib.sh"
load_distro_metadata

SMOKE=(debian13 ubuntu2404 fedora44)
for id in "${SMOKE[@]}"; do
    if [ -z "${PACT_DISTRO_NAME[$id]+x}" ]; then
        echo "Error: smoke distro '$id' is not in Scripts/distros.list" >&2
        exit 1
    fi
done
arg="${1:?usage: select-distros.sh smoke|<selection>|<base-ref>}"

selected=()
if [ "$arg" = smoke ]; then
    selected=("${SMOKE[@]}")
elif resolved="$(pact_resolve_distros "$arg" 2> /dev/null)"; then
    read -r -a selected <<< "$resolved"
elif git rev-parse -q --verify "$arg^{commit}" > /dev/null 2>&1; then
    base="$arg"
    changed="$(git diff --name-only "$base"...HEAD)"
    selected=("${SMOKE[@]}")
    if grep -qE '^(Ansible/|Packer/|Scripts/proxmox\.sh$|Scripts/pact-common\.sh$|\.github/scripts/|\.github/workflows/boot-test\.yml$)' <<< "$changed"; then
        selected=("${PACT_RELEASED_DISTRO_IDS[@]}")
    elif grep -qx 'Scripts/distros.list' <<< "$changed"; then
        # Data rows start with the id; comment and blank lines select nothing.
        while read -r id; do
            selected+=("$id")
        done < <(git diff -U0 "$base"...HEAD -- Scripts/distros.list \
            | grep -E '^[+-][[:space:]]*[a-z]' | grep -vE '^(\+\+\+|---)' \
            | sed -E 's/^[+-][[:space:]]*([a-z0-9]+).*/\1/' | sort -u)
    fi
else
    # Neither a selection nor a commit: show why the selection was rejected.
    pact_resolve_distros "$arg" > /dev/null
    exit 1
fi

# De-duplicate, keep only ids that exist (a removed distro has nothing to boot), emit JSON.
printf '%s\n' "${selected[@]}" | awk 'NF && !seen[$0]++' | while read -r id; do
    if [ -n "${PACT_DISTRO_NAME[$id]+x}" ]; then echo "$id"; fi
done | jq -R . | jq -sc .
