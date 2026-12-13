#!/usr/bin/env bash
# Checks for the distro list (Scripts/distros.list) and the code that reads it:
#   - the file loads, and malformed entries are rejected with the line they are on
#   - the copies that cannot read it themselves agree with it: the README "Supported
#     distros" table and the boot test's smoke set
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
# README "Supported distros" table: the columns headed "Id" and "...VMID..." are found by
# name, cells are trimmed and backticks dropped, so column order, alignment and spacing
# do not matter. Every distro must appear exactly once with its default VMID (base 800).
readme_rows() { # README file -> "id vmid" lines, sorted
    awk -F'|' '
        /^## Supported distros/ { on = 1; next }
        /^## /                  { on = 0 }
        !on || $0 !~ /^[[:space:]]*\|/ { next }
        {
            for (i = 1; i <= NF; i++) { c = $i; gsub(/^[[:space:]`]+|[[:space:]`]+$/, "", c); cell[i] = c }
            if (!hdr) {
                for (i = 1; i <= NF; i++) { l = tolower(cell[i]); if (l == "id") idc = i; if (l ~ /vmid/) vc = i }
                hdr = 1; next
            }
            if (!idc || !vc || cell[idc] ~ /^:?-+:?$/) next
            print cell[idc], cell[vc]
        }' "$1" | LC_ALL=C sort
}
expected="$(for id in "${PACT_DISTRO_IDS[@]}"; do echo "$id $((800 + PACT_DISTRO_OFFSET[$id]))"; done | LC_ALL=C sort)"
check "README 'Supported distros' table lists every distro once with its default VMID" \
    "$expected" "$(readme_rows "$ROOT/README.md")"
# The parser itself: a reordered, re-aligned table without backticks still matches.
{
    echo "## Supported distros"
    echo "|Base VMID|Id|Distro|"
    echo "|--:|:--|---|"
    for id in "${PACT_DISTRO_IDS[@]}"; do echo "|  $((800 + PACT_DISTRO_OFFSET[$id]))|$id   | x |"; done
    echo "## Next"
    echo "| 1 | bogus | 2 |"
} > "$WORK/readme.md"
check "the README parser ignores column order, spacing and backticks" "$expected" "$(readme_rows "$WORK/readme.md")"

"$ROOT/.github/scripts/select-distros.sh" smoke > "$WORK/out" 2>&1; rc=$?
check "the boot test's smoke set only names known distros" 0 "$rc"

echo "== selection resolution (Scripts/distros.list)"
released="${PACT_RELEASED_DISTRO_IDS[*]}"
resolve() { pact_resolve_distros "$1" 2> "$WORK/err"; }
check "empty selects every released distro in file order" "$released" "$(resolve "")"
check "'all' selects every released distro in file order" "$released" "$(resolve all)"
check "'ALL ' is normalised" "$released" "$(resolve 'ALL ')"
for family in "${PACT_DISTRO_FAMILIES[@]}"; do
    check "family '$family' selects its released members" "$(pact_family_members "$family")" "$(resolve "$family")"
done
check "ids, spaces and capitals, returned in distros.list order" "debian12 ubuntu2404 fedora44" "$(resolve 'Fedora44, ubuntu2404 ,debian12')"
check "space separated" "debian12 debian13 fedora45" "$(resolve 'debian fedora45')"
check "an id prefix" "ubuntu2404" "$(resolve ubuntu24)"
check "duplicates collapse" "debian12 debian13" "$(resolve 'debian12,debian12,debian')"
check "'all' inside a list" "$released" "$(resolve 'fedora45,all,debian12')"
check "the order does not depend on the locale" "debian12 ubuntu2404 fedora44" "$(LC_ALL=C pact_resolve_distros 'fedora44 ubuntu2404 debian12')"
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
check "an exact staged id wins over prefix matching" "debian12 debian14" "$(resolve 'debian14 debian12')"
check "pact_is_staged" "yes no" "$(pact_is_staged debian14 && echo yes || echo no) $(pact_is_staged debian12 && echo yes || echo no)"
pact_load_distros "$LIST" > /dev/null

echo "== a family match wins over prefix matching (temporary list)"
{
    cat "$LIST"
    echo "alma9 Alma-9 41 alma released alma-9.qcow2 https://example.invalid/a9.qcow2 https://example.invalid/CHECKSUM sha256"
    echo "almalinux10 AlmaLinux-10 42 rhel released almalinux-10.qcow2 https://example.invalid/al10.qcow2 https://example.invalid/CHECKSUM sha256"
} > "$WORK/family.list"
pact_load_distros "$WORK/family.list"; rc=$?
check "the list loads" 0 "$rc"
check "family 'alma' selects only its members, not the id it is a prefix of" "alma9" "$(resolve alma)"
check "a prefix that is not a family still matches ids" "alma9 almalinux10" "$(resolve alm)"
check "the other family" "almalinux10" "$(resolve rhel)"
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
overlap_case() { # name extra-line expected-message-part
    { cat "$LIST"; echo "$2"; } > "$WORK/bad.list"
    pact_load_distros "$WORK/bad.list" 2> "$WORK/err"; rc=$?
    check "rejects $1" 1 "$rc"
    contains "  and says why ($1)" "$(cat "$WORK/err")" "$3"
}
overlap_case "an id that is a prefix of another id" "debian1 ${row#zz1 }" "distro id 'debian1' is a prefix of 'debian12'"
overlap_case "an id that another id is a prefix of" "fedora441 ${row#zz1 }" "distro id 'fedora44' is a prefix of 'fedora441'"
overlap_case "an id that is a prefix of a family" "zz Zz-1 60 zzfamily released zz.qcow2 https://example.invalid/zz.qcow2 https://example.invalid/SUMS sha256" "distro id 'zz' is a prefix of 'zzfamily'"
overlap_case "a family that is a prefix of another family" "${row/ zz / deb }" "family 'deb' is a prefix of family 'debian'"
overlap_case "a family that another family is a prefix of" "${row/ zz / ubuntux }" "family 'ubuntu' is a prefix of family 'ubuntux'"
pact_load_distros "$WORK/missing.list" 2> "$WORK/err"; rc=$?
check "a missing list fails" 1 "$rc"
pact_load_distros "$LIST" > /dev/null

echo "== select-distros.sh against a fixture git repository"
fx="$WORK/fixture"
mkdir -p "$fx"
cp -R "$ROOT/Scripts" "$ROOT/Ansible" "$ROOT/.github" "$fx/"
g() { git -C "$fx" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false "$@"; }
sel() { ( cd "$fx" && .github/scripts/select-distros.sh "$1" 2> "$WORK/err" ); }
g init -q
g add -A
g commit -qm base
base="$(g rev-parse HEAD)"
g tag v26.01.01 "$base"
SMOKE_JSON='["debian13","ubuntu2404","fedora44"]'
ALL_JSON="$(printf '%s\n' "${PACT_RELEASED_DISTRO_IDS[@]}" | jq -R . | jq -sc .)"
staged_line="debian14 Debian-14 4 debian staged debian-14.qcow2 https://example.invalid/d14.qcow2 https://example.invalid/SHA512SUMS sha512"
case_branch() { g checkout -q -B "$1" "$base"; }

case_branch row-change
sed -i 's|Fedora-Cloud-Base-Generic-45-1.4|Fedora-Cloud-Base-Generic-45-1.5|' "$fx/Scripts/distros.list"
g commit -qam "fedora45 image moved"
check "a changed distros.list line adds that distro to the smoke set" '["debian13","ubuntu2404","fedora44","fedora45"]' "$(sel "$base")"
check "a short commit id is taken as a commit, not a selection" '["debian13","ubuntu2404","fedora44","fedora45"]' "$(sel "$(g rev-parse --short=7 "$base")")"
check "a release tag works as the base" '["debian13","ubuntu2404","fedora44","fedora45"]' "$(sel v26.01.01)"

case_branch comment-change
sed -i 's|^# Adding a distro:|# Adding a new distro:|' "$fx/Scripts/distros.list"
g commit -qam "comment only"
check "a comment-only change selects just the smoke set" "$SMOKE_JSON" "$(sel "$base")"

case_branch shared-change
echo "# changed" >> "$fx/Scripts/proxmox.sh"
g commit -qam "shared change"
check "a shared-file change escalates to every released distro" "$ALL_JSON" "$(sel "$base")"

case_branch ansible-change
echo "# changed" >> "$fx/Ansible/Variables/vars.yml"
g commit -qam "ansible change"
check "an Ansible change escalates to every released distro" "$ALL_JSON" "$(sel "$base")"

case_branch staged-line
echo "$staged_line" >> "$fx/Scripts/distros.list"
g commit -qam "pre-stage debian14"
check "an added pre-staged line is not boot-tested" "$SMOKE_JSON" "$(sel "$base")"
echo "# changed" >> "$fx/Scripts/proxmox.sh"
g commit -qam "and a shared change"
check "escalation to all leaves the pre-staged distro out" "$ALL_JSON" "$(sel "$base")"
sel debian14 > /dev/null; rc=$?
check "naming only a pre-staged distro selects nothing and fails" 1 "$rc"
contains "  and says why" "$(cat "$WORK/err")" "pre-staged distros are not boot-tested"
check "a pre-staged id in a list is dropped" '["debian12"]' "$(sel 'debian14,debian12')"
check "selections come out in distros.list order" '["debian12","ubuntu2404","fedora45"]' "$(sel 'fedora45 ubuntu2404 debian12')"
sel no-such-thing > /dev/null; rc=$?
check "neither a selection nor a commit fails" 1 "$rc"
contains "  with the resolver's message" "$(cat "$WORK/err")" "unknown distro(s): no-such-thing"

echo "== image-check.sh: pre-staged images that are not published yet only warn"
mkdir -p "$WORK/bin"
# curl that answers every request with HTTP 404.
cat > "$WORK/bin/curl" <<'EOF'
#!/bin/sh
for a in "$@"; do case "$a" in %*) printf 404 ;; esac; done
exit 0
EOF
chmod +x "$WORK/bin/curl"
echo "$staged_line" > "$WORK/staged-only.list"
PATH="$WORK/bin:$PATH" PACT_DISTROS_FILE="$WORK/staged-only.list" FAILURES_FILE="$WORK/failures" GITHUB_STEP_SUMMARY="" \
    "$ROOT/.github/scripts/image-check.sh" > "$WORK/out" 2>&1; rc=$?
check "a missing pre-staged image does not fail the check" 0 "$rc"
contains "  it is reported as a warning" "$(cat "$WORK/out")" "| debian14 (staged) | FAIL (404) | FAIL (404) | n/a | WARN |"
check "  and nothing is written for an issue" "" "$(cat "$WORK/failures")"
{ echo "$staged_line"; echo "${row/zz1 /debian12 }"; } > "$WORK/mixed.list"
PATH="$WORK/bin:$PATH" PACT_DISTROS_FILE="$WORK/mixed.list" FAILURES_FILE="$WORK/failures" GITHUB_STEP_SUMMARY="" \
    "$ROOT/.github/scripts/image-check.sh" > "$WORK/out" 2>&1; rc=$?
check "a missing released image still fails" 1 "$rc"
contains "  and is listed for the issue" "$(cat "$WORK/failures")" "\`debian12\`"
lacks_failures="$(grep -c debian14 "$WORK/failures")"
check "  without the pre-staged one" 0 "$lacks_failures"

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
