#!/usr/bin/env bash
# Checks for the distro list (Scripts/distros.list) and the code that reads it:
#   - the file loads, and malformed entries are rejected with the line they are on
#   - the copies that cannot read it themselves agree with it: the README "Supported
#     distros" table, the Packer distro_config map and the boot test's smoke set
#   - pact_resolve_distros resolves every kind of selection the same way for everyone
#   - the help texts list the families and ids from the file
# Usage: .github/scripts/distro-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0

check() { # name expected actual
    if [ "$2" = "$3" ]; then
        echo "ok   - $1"
    else
        printf 'FAIL - %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"
        fails=$((fails + 1))
    fi
}
contains() { # name haystack needle
    if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: [$3] not found"; fails=$((fails + 1)); fi
}

# shellcheck source=Scripts/pact-common.sh
. "$ROOT/Scripts/pact-common.sh"

LIST="$ROOT/Scripts/distros.list"
echo "== Scripts/distros.list loads"
pact_load_distros "$LIST"; rc=$?
check "loads without errors" 0 "$rc"
[ "$rc" -eq 0 ] || { echo "cannot continue without a valid distro list"; exit 1; }
check "has distros" yes "$([ "${#PACT_DISTRO_IDS[@]}" -gt 0 ] && echo yes || echo no)"

echo "== copies agree with Scripts/distros.list"
# README: one row per distro, "| <label> | `<id>` | <VMID with the default base 800> |".
expected=""
for id in "${PACT_DISTRO_IDS[@]}"; do expected+="$id $((800 + PACT_DISTRO_OFFSET[$id]))"$'\n'; done
readme="$(awk '/^## Supported distros/ {on = 1; next} /^## / {on = 0}
    on && /^\| [^|]+ \| `[a-z0-9]+` \| [0-9]+ \|$/ { id = $0; sub(/^\| [^|]+ \| `/, "", id); sub(/`.*/, "", id)
        n = split($0, f, "|"); v = f[n - 1]; gsub(/ /, "", v); print id, v }' "$ROOT/README.md")"
check "README 'Supported distros' table lists every distro with its default VMID, in file order" \
    "${expected%$'\n'}" "$readme"

# Packer: distro_config = { <id> = { vm_name = "PACT-<name>" } ... }
expected=""
for id in "${PACT_DISTRO_IDS[@]}"; do expected+="$id PACT-${PACT_DISTRO_NAME[$id]}"$'\n'; done
packer="$(awk '/distro_config = \{/ {on = 1; next} on && /^  \}/ {on = 0}
    on && /^    [a-z0-9]+ = \{/ {id = $1}
    on && /vm_name *=/ && id != "" { v = $0; sub(/^[^"]*"/, "", v); sub(/".*/, "", v); print id, v; id = "" }' \
    "$ROOT/Packer/Templates/universal.pkr.hcl")"
check "Packer distro_config map has one entry per distro with vm_name PACT-<name>, in file order" \
    "${expected%$'\n'}" "$packer"

"$ROOT/.github/scripts/select-distros.sh" smoke > "$WORK/out" 2>&1; rc=$?
check "the boot test's smoke set only names known distros" 0 "$rc"

echo "== selection resolution (Scripts/distros.list)"
released="${PACT_RELEASED_DISTRO_IDS[*]}"
resolve() { pact_resolve_distros "$1" 2> "$WORK/err"; }
check "empty selects every released distro in file order" "$released" "$(resolve "")"
check "'all' selects every released distro in file order" "$released" "$(resolve all)"
check "'ALL ' is normalised" "$released" "$(resolve 'ALL ')"
for family in "${PACT_DISTRO_FAMILIES[@]}"; do
    want="$(pact_family_members "$family" | tr ' ' '\n' | sort | xargs)"
    check "family '$family' selects its released members" "$want" "$(resolve "$family")"
done
check "ids, spaces and capitals" "debian12 fedora44 ubuntu2404" "$(resolve 'Debian12, ubuntu2404 ,fedora44')"
check "space separated" "debian12 debian13 fedora45" "$(resolve 'debian fedora45')"
check "an id prefix" "ubuntu2404" "$(resolve ubuntu24)"
check "duplicates collapse" "debian12 debian13" "$(resolve 'debian12,debian12,debian')"
check "'all' inside a list" "$(printf '%s\n' "${PACT_RELEASED_DISTRO_IDS[@]}" | sort | xargs)" "$(resolve 'all,debian12')"
resolve debian11 > /dev/null; rc=$?
check "an unknown id fails" 1 "$rc"
contains "  and names it" "$(cat "$WORK/err")" "unknown distro(s): debian11"
contains "  and lists the valid choices" "$(cat "$WORK/err")" "one of: ${PACT_DISTRO_IDS[*]}"
resolve 'debian12,bogus,also-bad' > /dev/null; rc=$?
check "one unknown item fails the whole selection" 1 "$rc"
contains "  every unknown item is named" "$(cat "$WORK/err")" "unknown distro(s): bogus also-bad"
cd "$WORK" || exit 1
touch debian12
resolve '*' > /dev/null; rc=$?
check "a glob is not expanded" 1 "$rc"
cd "$ROOT" || exit 1

echo "== pre-staged distros (temporary list)"
{
    cat "$LIST"
    echo "debian14 Debian-14 4 debian staged debian-14.qcow2 https://example.invalid/d14.qcow2 https://example.invalid/SHA512SUMS sha512"
    echo "alma10 Alma-10 40 alma staged alma-10.qcow2 https://example.invalid/a10.qcow2 https://example.invalid/CHECKSUM sha256"
} > "$WORK/staged.list"
pact_load_distros "$WORK/staged.list"; rc=$?
check "a list with staged distros loads" 0 "$rc"
check "staged ids are recorded" "debian14 alma10" "${PACT_STAGED_DISTRO_IDS[*]}"
check "'all' leaves them out" "$released" "$(resolve all)"
check "their family leaves them out" "debian12 debian13" "$(resolve debian)"
check "a prefix leaves them out" "debian12 debian13" "$(resolve debian1)"
check "the exact id selects one" "debian14" "$(resolve debian14)"
check "mixed with released ids" "debian12 debian14" "$(resolve 'debian12,debian14')"
resolve alma > /dev/null; rc=$?
check "a family with only staged members fails" 1 "$rc"
contains "  and says to name one" "$(cat "$WORK/err")" "matches only pre-staged distros"
check "pact_is_staged" "yes no" "$(pact_is_staged debian14 && echo yes || echo no) $(pact_is_staged debian12 && echo yes || echo no)"
pact_load_distros "$LIST" > /dev/null

echo "== malformed lists are rejected"
row="zz1 Zz-1 60 zz released zz.qcow2 https://example.invalid/zz.qcow2 https://example.invalid/SUMS sha256"
bad_case() { # name line expected-message-part
    { cat "$LIST"; echo "$2"; } > "$WORK/bad.list"
    pact_load_distros "$WORK/bad.list" 2> "$WORK/err"; rc=$?
    check "rejects $1" 1 "$rc"
    contains "  names the line and problem ($1)" "$(cat "$WORK/err")" "line $(wc -l < "$WORK/bad.list" | tr -d ' '): $3"
}
bad_case "too few fields" "${row% sha256}" "expected 9 fields"
bad_case "too many fields" "$row extra" "expected 9 fields"
bad_case "a duplicate id" "debian12 ${row#zz1 }" "duplicate id 'debian12'"
bad_case "the reserved id 'all'" "all ${row#zz1 }" "invalid id 'all'"
bad_case "an id with capitals" "Zz1 ${row#zz1 }" "invalid id 'Zz1'"
bad_case "an offset above 99" "${row/ 60 / 100 }" "offset '100'"
bad_case "a duplicate offset" "${row/ 60 / ${PACT_DISTRO_OFFSET[debian12]} }" "offset ${PACT_DISTRO_OFFSET[debian12]} is already used by debian12"
bad_case "an unknown status" "${row/ released / beta }" "status 'beta'"
bad_case "a plain http URL" "${row/https:\/\/example.invalid\/zz.qcow2/http://example.invalid/zz.qcow2}" "image_url"
bad_case "shell characters in a URL" "${row/https:\/\/example.invalid\/zz.qcow2/https://example.invalid/\$(id).qcow2}" "image_url"
bad_case "an unknown checksum algorithm" "${row% sha256} md5" "algo 'md5'"
{ cat "$LIST"; echo "debian ${row#zz1 }"; } > "$WORK/bad.list"
pact_load_distros "$WORK/bad.list" 2> "$WORK/err"; rc=$?
check "rejects an id that is also a family" 1 "$rc"
contains "  and says why" "$(cat "$WORK/err")" "'debian' is both a family and a distro id"
pact_load_distros "$WORK/missing.list" 2> "$WORK/err"; rc=$?
check "a missing list fails" 1 "$rc"
pact_load_distros "$LIST" > /dev/null

echo "== help texts come from the list"
help="$(bash "$ROOT/Scripts/proxmox.sh" --help 2>&1)"
for family in "${PACT_DISTRO_FAMILIES[@]}"; do
    family_ids="$(pact_family_members "$family")"
    contains "proxmox.sh --help lists family '$family'" "$help" "$(printf '%-8s' "$family") - ${family_ids// /, }"
done
contains "proxmox.sh --help lists every id" "$help" "Individual names: ${PACT_DISTRO_IDS[*]}"
help="$(bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path=/dev/null --help 2>&1 < /dev/null)"
contains "build.sh --help lists the families" "$help" "a family (${PACT_DISTRO_FAMILIES[*]})"
contains "build.sh --help lists every id" "$help" "${PACT_DISTRO_IDS[*]}"

if [ "$fails" -gt 0 ]; then
    echo "$fails check(s) failed"
    exit 1
fi
echo "all distro checks passed"
