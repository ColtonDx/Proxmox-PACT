#!/usr/bin/env bash
# Tests for the answerfile loader (Scripts/answerfile.sh): answerfiles are data, never code.
# Runs without a Proxmox host. Usage: .github/scripts/answerfile-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=Scripts/answerfile.sh
. "$ROOT/Scripts/answerfile.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0

check() { # name expected actual
    if [ "$2" = "$3" ]; then
        echo "ok   - $1"
    else
        echo "FAIL - $1: expected [$2] got [$3]"
        fails=$((fails + 1))
    fi
}

# Run the loader in a subshell on a file whose content is $2, then print the variables
# named in the remaining arguments as NAME=value lines. Prints "rc=N" first and the
# loader's stderr last.
run() {
    local content="$1"; shift
    printf '%s' "$content" > "$WORK/af"
    (
        # shellcheck disable=SC2034  # defaults the loader is expected to override
        PROXMOX_HOST=default-host
        # shellcheck disable=SC2034
        VMID_BASE=800
        load_answerfile "$WORK/af" 2> "$WORK/err"
        echo "rc=$?"
        for v in "$@"; do echo "$v=${!v-<unset>}"; done
    )
}

# Plain, quoted and commented values; export prefix; CRLF; no trailing newline.
sq="'"
out="$(run $'# comment\n\nPROXMOX_HOST="pve.example"   # trailing\nexport VMID_BASE=900 # c\nPROXMOX_STORAGE='"$sq"'local zfs'"$sq"$'\nBUILD_DISTROS=debian12,ubuntu2404\r\nRUN_PACKER=false' PROXMOX_HOST VMID_BASE PROXMOX_STORAGE BUILD_DISTROS RUN_PACKER)"
check "parses mixed valid file" $'rc=0\nPROXMOX_HOST=pve.example\nVMID_BASE=900\nPROXMOX_STORAGE=local zfs\nBUILD_DISTROS=debian12,ubuntu2404\nRUN_PACKER=false' "$out"

# Only one level of matching quotes is stripped; '#' inside quotes is kept; empty values work.
out="$(run $'PACKER_TOKEN_ID="a@pam!tok#1"\nPACKER_TOKEN_SECRET="\'x\'"\nCLOUDINIT_USER=""\nCLOUDINIT_PASSWORD=pa#ss' PACKER_TOKEN_ID PACKER_TOKEN_SECRET CLOUDINIT_USER CLOUDINIT_PASSWORD)"
check "quote handling" $'rc=0\nPACKER_TOKEN_ID=a@pam!tok#1\nPACKER_TOKEN_SECRET=\'x\'\nCLOUDINIT_USER=\nCLOUDINIT_PASSWORD=pa#ss' "$out"

# No expansion: values are literal, nothing runs.
rm -f "$WORK/pwned"
out="$(run "PROXMOX_HOST=\"\$(touch $WORK/pwned)\"
PROXMOX_STORAGE='\`touch $WORK/pwned\`'
PROXMOX_SSH_USER=\"\$HOME\"" PROXMOX_HOST PROXMOX_STORAGE PROXMOX_SSH_USER)"
check "command substitution kept literal" "rc=0
PROXMOX_HOST=\$(touch $WORK/pwned)
PROXMOX_STORAGE=\`touch $WORK/pwned\`
PROXMOX_SSH_USER=\$HOME" "$out"
check "nothing executed (value lines)" "absent" "$([ -e "$WORK/pwned" ] && echo present || echo absent)"

# Malicious unknown keys / commands: warned or rejected, never executed, existing state kept.
run "X=\$(touch $WORK/pwned)
PATH=/nonexistent
\`touch $WORK/pwned\`
touch $WORK/pwned
foo; touch $WORK/pwned
VMID_BASE=1 touch $WORK/pwned
PROXMOX_HOST=a; touch $WORK/pwned
\$(touch $WORK/pwned)=1" PATH > "$WORK/out" 
check "nothing executed (malicious lines)" "absent" "$([ -e "$WORK/pwned" ] && echo present || echo absent)"
check "malicious lines make the load fail" "rc=1" "$(head -n1 "$WORK/out")"
check "PATH was not overwritten" "no" "$(grep -q '^PATH=/nonexistent' "$WORK/out" && echo yes || echo no)"

# Transport/TLS keys are allowlisted.
out="$(run $'SSH_KNOWN_HOSTS_PATH=/etc/pact/known_hosts\nPACKER_VERIFY_TLS=true' SSH_KNOWN_HOSTS_PATH PACKER_VERIFY_TLS)"
check "SSH_KNOWN_HOSTS_PATH and PACKER_VERIFY_TLS are accepted" $'rc=0\nSSH_KNOWN_HOSTS_PATH=/etc/pact/known_hosts\nPACKER_VERIFY_TLS=true' "$out"
check "  and produce no warning" "0" "$(wc -c < "$WORK/err" | tr -d ' ')"

# Unknown key: warning, ignored, rc 0, known keys still applied.
out="$(run $'X=1\nVMID_BASE=950' VMID_BASE X)"
check "unknown key ignored" $'rc=0\nVMID_BASE=950\nX=<unset>' "$out"
check "unknown key warns with line number" "yes" "$(grep -q 'af:1: ignoring unknown setting X' "$WORK/err" && echo yes || echo no)"

# Malformed lines report the line number and fail.
for bad in 'not a setting' 'VMID_BASE' 'VMID_BASE=two words' 'PROXMOX_HOST="unterminated' "PROXMOX_HOST='a'b" '=value' '1BAD=2'; do
    out="$(run $'# ok\n'"$bad" VMID_BASE)"
    check "malformed rejected: $bad" "rc=1" "$(head -n1 <<< "$out")"
    check "  error names line 2: $bad" "yes" "$(grep -q ':2: ' "$WORK/err" && echo yes || echo no)"
done

# A bad file must not leave partial surprises: later valid lines are still read, but rc=1.
out="$(run $'oops\nVMID_BASE=777' VMID_BASE)"
check "bad line fails the load" "rc=1" "$(head -n1 <<< "$out")"

# Unreadable file.
check "missing file fails" "1" "$(load_answerfile "$WORK/none" 2> /dev/null; echo $?)"

# Every shipped example loads cleanly with no warnings, and sets only allowlisted keys.
for f in "$ROOT"/examples/answerfiles/*.env "$ROOT/.env.local.sample"; do
    ( load_answerfile "$f" 2> "$WORK/err" )
    rc=$?
    check "example loads: ${f#"$ROOT"/}" "0 0" "$rc $(wc -c < "$WORK/err" | tr -d ' ' | sed 's/^[1-9].*/1/;s/^0$/0/')"
done

if [ "$fails" -gt 0 ]; then
    echo "$fails check(s) failed"
    exit 1
fi
echo "all answerfile checks passed"
