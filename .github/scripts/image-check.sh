#!/usr/bin/env bash
# Checks that every distro in Scripts/distros.list still has a reachable image and a
# checksum file that lists that image. Nothing larger than the checksum file is downloaded.
#
# Output: a markdown table on stdout (and appended to $GITHUB_STEP_SUMMARY when set).
# When $FAILURES_FILE is set, a markdown list of failures is written there.
# Exit status is 1 if any released distro failed. A pre-staged distro whose image is not
# published yet is expected: it is reported as WARN (and as a ::warning:: annotation) but
# neither fails the check nor goes into $FAILURES_FILE, so it never opens an issue alone.
set -uo pipefail

# shellcheck source=.github/scripts/distro-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/distro-lib.sh"
load_distro_metadata || exit 2

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

CURL=(curl -sSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 120)

table="| Distro | Image URL | Checksum file | Entry for image | Result |
|---|---|---|---|---|"
failures=""
failed=0

for id in "${PACT_DISTRO_IDS[@]}"; do
    url="${PACT_DISTRO_URL[$id]}"
    sum_url="${PACT_DISTRO_SUM_URL[$id]}"
    note=""
    pact_is_staged "$id" && note=" (staged)"
    remote_name="${url##*/}"
    image_st="FAIL"; sum_st="FAIL"; entry_st="FAIL"; reason=""

    # HEAD first; some mirrors reject it, so fall back to a one-byte ranged GET.
    code="$("${CURL[@]}" -o /dev/null -I -w '%{http_code}' "$url" 2>/dev/null)"
    case "$code" in 2??) ;; *)
        code="$("${CURL[@]}" -o /dev/null -r 0-0 -w '%{http_code}' "$url" 2>/dev/null)" ;;
    esac
    case "$code" in
        2??) image_st="OK ($code)" ;;
        *)   image_st="FAIL ($code)"; reason="image URL returned HTTP $code" ;;
    esac

    sumfile="$work/$id.sum"
    code="$("${CURL[@]}" -o "$sumfile" -w '%{http_code}' "$sum_url" 2>/dev/null)"
    case "$code" in
        2??) sum_st="OK ($code)"
             if [ -n "$(lookup_checksum "$sumfile" "$remote_name")" ]; then
                 entry_st="OK"
             else
                 reason="${reason:+$reason; }checksum file has no entry for $remote_name"
             fi ;;
        *)   sum_st="FAIL ($code)"; entry_st="n/a"
             reason="${reason:+$reason; }checksum file returned HTTP $code" ;;
    esac

    if [ -z "$reason" ]; then
        result="PASS"
    elif pact_is_staged "$id"; then
        result="WARN"
        echo "::warning title=Image check ($id, pre-staged)::$reason - expected until the release is published"
    else
        result="FAIL"; failed=1
        failures+="- \`$id\`$note: $reason"$'\n'
        failures+="  - image: $url"$'\n'"  - checksums: $sum_url"$'\n'
    fi
    table+=$'\n'"| $id$note | $image_st | $sum_st | $entry_st | $result |"
done

echo "$table"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    { echo "## Image link check"; echo; echo "$table"; } >>"$GITHUB_STEP_SUMMARY"
fi
[ -n "${FAILURES_FILE:-}" ] && printf '%s' "$failures" >"$FAILURES_FILE"
exit "$failed"
