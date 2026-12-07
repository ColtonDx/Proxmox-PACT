#!/usr/bin/env bash
# Prints the JSON array of distro ids the boot test should cover.
#
# Usage: select-distros.sh <base-ref> | all | smoke | <distro-id>
#   <base-ref>  a git ref to diff against (pull requests): the distros whose metadata line
#               changed, plus the smoke set; every non-staged distro when shared files
#               (Ansible/, Packer/, the non-metadata parts of Scripts/proxmox.sh, or the
#               test harness itself) changed.
set -euo pipefail

# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/distro-lib.sh"
load_distro_metadata

SMOKE=(debian13 ubuntu2404 fedora44)
arg="${1:?usage: select-distros.sh <base-ref>|all|smoke|<distro-id>}"

all=() known=()
for entry in "${DISTRO_METADATA[@]}"; do
    id="${entry%%|*}"
    known+=("$id")
    if [ "${#STAGED_DISTRO_IDS[@]}" -eq 0 ] || ! is_staged "$id"; then all+=("$id"); fi
done

selected=()
case "$arg" in
    all)   selected=("${all[@]}") ;;
    smoke) selected=("${SMOKE[@]}") ;;
    *)
        if printf '%s\n' "${known[@]}" | grep -qx -- "$arg"; then
            selected=("$arg")
        else
            base="$arg"
            changed="$(git diff --name-only "$base"...HEAD)"
            shared=0
            grep -qE '^(Ansible/|Packer/|\.github/scripts/|\.github/workflows/boot-test\.yml)' <<<"$changed" && shared=1
            selected=("${SMOKE[@]}")
            if grep -qx 'Scripts/proxmox.sh' <<<"$changed"; then
                diff="$(git diff -U0 "$base"...HEAD -- Scripts/proxmox.sh | grep -E '^[+-]' | grep -vE '^(\+\+\+|---)' || true)"
                # Metadata rows: '+    "id|name|...'. Anything else is a shared change.
                row='^[+-][[:space:]]*"[a-z0-9]+\|'
                if grep -vE "$row" <<<"$diff" | grep -q .; then shared=1; fi
                while read -r id; do
                    selected+=("$id")
                done < <(grep -E "$row" <<<"$diff" | sed -E 's/^[+-][[:space:]]*"([a-z0-9]+)\|.*/\1/' | sort -u)
            fi
            [ "$shared" -eq 1 ] && selected=("${all[@]}")
        fi ;;
esac

# De-duplicate, keep only ids that exist, and emit JSON.
printf '%s\n' "${selected[@]}" | awk 'NF && !seen[$0]++' | while read -r id; do
    printf '%s\n' "${known[@]}" | grep -qx -- "$id" && echo "$id"
done | jq -R . | jq -sc .
