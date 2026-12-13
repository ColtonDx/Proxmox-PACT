#!/usr/bin/env bash
# Prints the JSON array of distro ids the boot test should cover, in distros.list order.
#
# Usage: select-distros.sh smoke | <commit> | <selection>
#   smoke        the smoke set below (one distro per family)
#   <commit>     a commit, tag or other git ref to diff against (pull requests: the base
#                commit; releases: the previous release tag): the smoke set plus the
#                distros whose line in Scripts/distros.list changed, or every released
#                distro when shared files (Ansible/, Packer/, Scripts/proxmox.sh,
#                Scripts/pact-common.sh, or the test harness itself) changed. A hex
#                commit id is always taken as a commit, never as a selection.
#   <selection>  anything build.sh --build-distros accepts: "all", a family, ids
#                ("debian12, fedora45"), resolved by pact_resolve_distros
# Pre-staged distros are never selected: their images may not be published yet.
set -euo pipefail

# shellcheck source=.github/scripts/distro-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/distro-lib.sh"
load_distro_metadata

SMOKE=(debian13 ubuntu2404 fedora44)
for id in "${SMOKE[@]}"; do
    if [ -z "${PACT_DISTRO_NAME[$id]+x}" ] || pact_is_staged "$id"; then
        echo "Error: smoke distro '$id' is not a released distro in Scripts/distros.list" >&2
        exit 1
    fi
done
arg="${1:?usage: select-distros.sh smoke|<commit>|<selection>}"

is_commit() { git rev-parse -q --verify "$1^{commit}" > /dev/null 2>&1; }

# Ids picked for the boot test; anything that is not a released distro is dropped below.
selected=()
from_diff() {
    local base="$1" changed id
    changed="$(git diff --name-only "$base"...HEAD)"
    selected=("${SMOKE[@]}")
    if grep -qE '^(Ansible/|Packer/|Scripts/proxmox\.sh$|Scripts/pact-common\.sh$|\.github/scripts/|\.github/workflows/boot-test\.yml$)' <<< "$changed"; then
        selected=("${PACT_RELEASED_DISTRO_IDS[@]}")
    elif grep -qx 'Scripts/distros.list' <<< "$changed"; then
        # Data rows start with the id; comment and blank lines select nothing.
        while read -r id; do
            selected+=("$id")
        done < <(git diff -U0 "$base"...HEAD -- Scripts/distros.list \
            | grep -E '^[+-][[:space:]]*[a-z]' \
            | sed -E 's/^[+-][[:space:]]*([a-z0-9]+).*/\1/' | sort -u)
    fi
}

if [ "$arg" = smoke ]; then
    selected=("${SMOKE[@]}")
elif [[ "$arg" =~ ^[0-9a-f]{7,40}$ ]] && is_commit "$arg"; then
    from_diff "$arg"
elif resolved="$(pact_resolve_distros "$arg" 2> /dev/null)"; then
    read -r -a selected <<< "$resolved"
elif is_commit "$arg"; then
    from_diff "$arg"
else
    # Neither a selection nor a commit: show why the selection was rejected.
    pact_resolve_distros "$arg" > /dev/null
    exit 1
fi

# Released distros only, each once, in distros.list order.
declare -A want=()
for id in ${selected[@]+"${selected[@]}"}; do want[$id]=1; done
out=()
for id in "${PACT_RELEASED_DISTRO_IDS[@]}"; do
    [ -n "${want[$id]+x}" ] && out+=("$id")
done
if [ "${#out[@]}" -eq 0 ]; then
    echo "Error: '$arg' selects no released distro (pre-staged distros are not boot-tested)." >&2
    exit 1
fi
printf '%s\n' "${out[@]}" | jq -R . | jq -sc .
