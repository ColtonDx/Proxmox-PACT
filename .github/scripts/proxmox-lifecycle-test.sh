#!/usr/bin/env bash
# Tests for the template lifecycle (Scripts/proxmox.sh) and the remote-command / transport
# handling in Scripts/build.sh, using fake qm/curl/virt-customize/ssh/sshpass/scp/packer
# commands placed first on PATH. Nothing here touches a real Proxmox host.
# Usage: .github/scripts/proxmox-lifecycle-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN" "$WORK/cwd"
# Every command below runs with the stubs first on PATH.
export PATH="$BIN:$PATH"
fails=0

check() { # name expected actual
    if [ "$2" = "$3" ]; then
        echo "ok   - $1"
    else
        echo "FAIL - $1: expected [$2] got [$3]"
        [ -s "$WORK/out" ] && tail -n 12 "$WORK/out" | sed 's/^/       | /'
        fails=$((fails + 1))
    fi
}
contains() { # name haystack needle
    if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: [$3] not found"; fails=$((fails + 1)); fi
}
lacks() { # name haystack needle
    if [[ "$2" != *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: [$3] unexpectedly present"; fails=$((fails + 1)); fi
}

#####################################################################################
# Stubs
#####################################################################################

# qm: keeps a tiny VM database under $STUB_STATE/vms and logs every call. STUB_FAIL is a
# ';'-separated list of substrings; a call whose "qm <args>" text contains one fails (before
# changing anything).
cat > "$BIN/qm" <<'EOF'
#!/bin/bash
S="${STUB_STATE:?}"
V="$S/vms"
echo "qm $*" >> "$S/calls.log"
cmd="qm $*"
IFS=';' read -ra pats <<< "${STUB_FAIL:-}"
for p in "${pats[@]}"; do
    if [ -n "$p" ] && [[ "$cmd" == *"$p"* ]]; then echo "stub: forced failure of '$p'" >&2; exit 1; fi
done
sub="${1:-}"; shift
case "$sub" in
    status) [ -d "$V/$1" ] && { echo "status: stopped"; exit 0; }; exit 2 ;;
    create)
        id="$1"; shift
        [ -d "$V/$id" ] && { echo "unable to create VM $id: already exists" >&2; exit 1; }
        mkdir -p "$V/$id"; name=""
        while [ $# -gt 0 ]; do [ "$1" = --name ] && name="$2"; shift; done
        echo "$name" > "$V/$id/name" ;;
    set)
        id="$1"; shift
        [ -d "$V/$id" ] || exit 2
        while [ $# -gt 0 ]; do
            case "$1" in --description) echo "$2" > "$V/$id/description" ;; esac
            shift
        done ;;
    config)
        [ -d "$V/$1" ] || exit 2
        echo "name: $(cat "$V/$1/name")"
        [ -f "$V/$1/description" ] && echo "description: $(cat "$V/$1/description")"
        [ -f "$V/$1/template" ] && echo "template: 1"
        exit 0 ;;
    clone)
        src="$1"; dst="$2"; shift 2
        [ -d "$V/$src" ] || exit 2
        [ -d "$V/$dst" ] && exit 1
        mkdir -p "$V/$dst"; cp "$V/$src/name" "$V/$dst/name"
        [ -f "$V/$src/description" ] && cp "$V/$src/description" "$V/$dst/description"
        echo "$src" > "$V/$dst/clonedfrom"
        while [ $# -gt 0 ]; do
            case "$1" in
                --name) echo "$2" > "$V/$dst/name" ;;
                --description) echo "$2" > "$V/$dst/description" ;;
            esac
            shift
        done ;;
    template) [ -d "$V/$1" ] || exit 2; touch "$V/$1/template" ;;
    destroy) [ -d "$V/$1" ] || exit 2; rm -rf "${V:?}/$1" ;;
    disk) ;;
    *) echo "stub qm: unsupported $sub" >&2; exit 1 ;;
esac
EOF

# curl: "downloads" a dummy image to the -o target.
cat > "$BIN/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "${STUB_STATE:?}/calls.log"
[[ "${STUB_FAIL:-}" == *curl* ]] && exit 22
out=""
while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done
[ -n "$out" ] && echo image > "$out"
exit 0
EOF

cat > "$BIN/virt-customize" <<'EOF'
#!/bin/bash
echo "virt-customize $*" >> "${STUB_STATE:?}/calls.log"
[[ "${STUB_FAIL:-}" == *virt-customize* ]] && exit 1
exit 0
EOF

cat > "$BIN/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "${STUB_STATE:?}/calls.log"
echo "E: Could not open lock file - are you root?" >&2
exit 100
EOF

# ssh: behaves like a remote login shell in $SANDBOX: the last argument is the command the
# remote shell parses (exactly what real sshd does with the joined arguments). All argv is
# logged, one argument per line.
cat > "$BIN/ssh" <<'EOF'
#!/bin/bash
{ echo "--- ssh"; printf '%s\n' "$@"; } >> "${STUB_STATE:?}/ssh.log"
# Skip the options (-o X, -i F), then the target; the remaining words are joined with
# spaces, exactly as ssh does.
while [ $# -gt 0 ]; do
    case "$1" in -o|-i) shift 2 ;; -*) shift ;; *) break ;; esac
done
shift   # the user@host target
cmd="$*"
cd "${SANDBOX:?}" || exit 1
exec bash -c "$cmd"
EOF

cat > "$BIN/scp" <<'EOF'
#!/bin/bash
{ echo "--- scp"; printf '%s\n' "$@"; } >> "${STUB_STATE:?}/ssh.log"
dest="${*: -1}"; dest="${dest#*:}"
src="${*: -2:1}"
cp "$src" "${SANDBOX:?}/$dest"
EOF

# sshpass -e: records the argv and whether SSHPASS was set, then runs the wrapped command.
cat > "$BIN/sshpass" <<'EOF'
#!/bin/bash
{ echo "--- sshpass"; printf '%s\n' "$@"; echo "SSHPASS=${SSHPASS-<unset>}"; } >> "${STUB_STATE:?}/ssh.log"
[ "$1" = -e ] || exit 3
shift
exec "$@"
EOF

# packer: init is a no-op; build "creates" the template at -var vmid=N unless told to fail.
# The PKR_VAR_* environment it received is logged.
cat > "$BIN/packer" <<'EOF'
#!/bin/bash
S="${STUB_STATE:?}"
echo "packer $*" >> "$S/calls.log"
env | grep '^PKR_VAR_' | sort >> "$S/packer-env.log"
[ "$1" = init ] && exit 0
[[ "${STUB_FAIL:-}" == *"packer build"* ]] && exit 1
vmid=""
for a in "$@"; do case "$a" in vmid=*) vmid="${a#vmid=}" ;; esac; done
mkdir -p "$S/vms/$vmid"
echo "PACT-Debian-12" > "$S/vms/$vmid/name"
echo "packer-new" > "$S/vms/$vmid/description"
touch "$S/vms/$vmid/template"
EOF
for t in unzip ansible; do printf '#!/bin/bash\nexit 0\n' > "$BIN/$t"; done
chmod +x "$BIN"/*

#####################################################################################
# Helpers
#####################################################################################
SCENARIO=0
new_state() {
    SCENARIO=$((SCENARIO + 1))
    export STUB_STATE="$WORK/state.$SCENARIO"
    export SANDBOX="$WORK/sandbox.$SCENARIO"
    mkdir -p "$STUB_STATE/vms" "$SANDBOX"
    : > "$STUB_STATE/calls.log"
    unset STUB_FAIL
}
mkvm() { # id name [description] [template]
    mkdir -p "$STUB_STATE/vms/$1"
    echo "$2" > "$STUB_STATE/vms/$1/name"
    [ -n "${3:-}" ] && echo "$3" > "$STUB_STATE/vms/$1/description"
    touch "$STUB_STATE/vms/$1/template"
}
vms() { find "$STUB_STATE/vms" -mindepth 1 -maxdepth 1 -printf '%f ' | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//'; }
vmname() { cat "$STUB_STATE/vms/$1/name" 2> /dev/null; }
vmdesc() { cat "$STUB_STATE/vms/$1/description" 2> /dev/null; }
calls() { cat "$STUB_STATE/calls.log"; }
line_of() { grep -n -- "$1" "$STUB_STATE/calls.log" | head -1 | cut -d: -f1; }

# Run proxmox.sh directly against the stubs. Output goes to $WORK/out.
proxmox() {
    ( cd "$WORK/cwd" && PACT_WORK_BASE="$WORK" PACT_LOCK_FILE="$WORK/lock" \
        bash "$ROOT/Scripts/proxmox.sh" "$@" > "$WORK/out" 2>&1 )
}

CI_ENV=(PACT_CI_USER_B64="$(printf demo | base64)" PACT_CI_PASSWORD_B64="$(printf 'pw' | base64)" PACT_CI_SSHKEYS_B64="$(printf 'ssh-ed25519 AAAA test' | base64)")
BASE_ARGS=(--vmid-base=800 --proxmox-storage=local-lvm --build=debian12 --skip-checksum-verify --customize-cloudinit)
TEMP=900000802

#####################################################################################
echo "== fresh build, no existing VMID (non-rebuild path)"
new_state
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" ); rc=$?
check "fresh build succeeds" 0 "$rc"
check "template created in place" "802" "$(vms)"
check "named Template-Debian-12" "Template-Debian-12" "$(vmname 802)"
lacks "no temporary VM created" "$(calls)" "qm create $TEMP"
contains "cloud-init user applied" "$(calls)" "--ciuser demo"
contains "cloud-init password applied" "$(calls)" "--cipassword pw"
contains "ssh keys applied" "$(calls)" "--sshkeys"
lacks "no destroy on success" "$(calls)" "qm destroy"

echo "== existing VMID without --rebuild-templates is refused and untouched"
new_state; mkvm 802 old-template OLD
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" ); rc=$?
check "refused" 1 "$rc"
contains "clear error" "$(cat "$WORK/out")" "VMID 802 is already in use"
check "old template untouched" "OLD" "$(vmdesc 802)"
lacks "no create attempted" "$(calls)" "qm create"
lacks "no destroy attempted" "$(calls)" "qm destroy"

echo "== rebuild success swaps the template"
new_state; mkvm 802 old-template OLD
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "rebuild succeeds" 0 "$rc"
check "only the final VMID remains" "802" "$(vms)"
check "name is the final name" "Template-Debian-12" "$(vmname 802)"
check "it is a new VM cloned from the temporary one" "$TEMP" "$(cat "$STUB_STATE/vms/802/clonedfrom" 2> /dev/null)"
check "final VMID is a template" "yes" "$([ -f "$STUB_STATE/vms/802/template" ] && echo yes || echo no)"
check "old content gone" "" "$(vmdesc 802)"
create_l="$(line_of "qm create $TEMP")"; tmpl_l="$(line_of "qm template $TEMP")"; dest_l="$(line_of "qm destroy 802")"; clone_l="$(line_of "qm clone $TEMP 802")"
check "old destroyed only after the temporary template exists" "yes" "$([ -n "$create_l" ] && [ "$tmpl_l" -lt "$dest_l" ] && [ "$dest_l" -lt "$clone_l" ] && echo yes || echo no)"
contains "temporary VM removed" "$(calls)" "qm destroy $TEMP"

echo "== rebuild: failure at each step leaves the old template untouched and no temp VM"
steps=("qm create" "--net0" "--serial0" "--memory" "--scsi0" "--boot" "--agent" "--ide3" "--ciuser" "--cipassword" "--sshkeys" "disk resize" "template $TEMP" "virt-customize" "curl")
for step in "${steps[@]}"; do
    new_state; mkvm 802 old-template OLD
    export STUB_FAIL="$step"
    ( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
    unset STUB_FAIL
    check "[$step] build fails" 1 "$rc"
    check "[$step] only the old VMID remains (no temp/orphan)" "802" "$(vms)"
    check "[$step] old template untouched" "OLD" "$(vmdesc 802)"
    lacks "[$step] old template never destroyed" "$(calls)" "qm destroy 802"
done

echo "== rebuild: swap-phase failures"
new_state; mkvm 802 old-template OLD
export STUB_FAIL="qm destroy 802"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
unset STUB_FAIL
check "failed removal of the old template aborts" 1 "$rc"
check "old template intact, replacement kept for recovery" "802 $TEMP" "$(vms)"
check "old template untouched" "OLD" "$(vmdesc 802)"

new_state; mkvm 802 old-template OLD
export STUB_FAIL="qm clone"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
unset STUB_FAIL
check "failed clone aborts" 1 "$rc"
check "no partial VM at the final VMID; finished replacement kept" "$TEMP" "$(vms)"
contains "message tells how to finish by hand" "$(cat "$WORK/out")" "qm clone $TEMP 802"

echo "== rebuild with no existing VM builds in place"
new_state
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "succeeds" 0 "$rc"
check "built in place" "802" "$(vms)"
lacks "no temporary VM created" "$(calls)" "qm create $TEMP"

echo "== non-rebuild: any failed step leaves no orphan VM at the final VMID"
for step in "qm create" "--net0" "--serial0" "--memory" "--scsi0" "--boot" "--agent" "--ide3" "--ciuser" "--cipassword" "--sshkeys" "disk resize" "template 802" "virt-customize" "curl"; do
    new_state
    export STUB_FAIL="$step"
    ( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" ); rc=$?
    unset STUB_FAIL
    check "[$step] build fails" 1 "$rc"
    check "[$step] no VM left behind" "" "$(vms)"
done

echo "== qm create failing because the VMID appeared meanwhile does not destroy that VM"
new_state; mkvm 802 other OTHER
export STUB_FAIL="status 802"   # make the existence check wrongly report 'free'
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" ); rc=$?
unset STUB_FAIL
check "fails" 1 "$rc"
check "VM we did not create is still there" "OTHER" "$(vmdesc 802)"
lacks "never destroyed" "$(calls)" "qm destroy"

echo "== leftover temporary VMs"
new_state; mkvm 802 old-template OLD; mkvm "$TEMP" pact-tmp-802 stale
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "stale PACT temporary VM is reclaimed" "0 802" "$rc $(vms)"
new_state; mkvm 802 old-template OLD; mkvm "$TEMP" someone-elses KEEP
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "foreign VM in the temporary range is refused" "1" "$rc"
check "nothing touched" "802 $TEMP" "$(vms)"
check "foreign VM kept" "KEEP" "$(vmdesc $TEMP)"

echo "== --run-packer: leftover intermediate does not block the next run"
new_state; mkvm 802 Template-Debian-12 "PACT intermediate base template (pact-intermediate), removed after Packer customization"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --run-packer ); rc=$?
check "marked intermediate is replaced without --rebuild-templates" "0 802" "$rc $(vms)"
contains "new base is marked as an intermediate" "$(vmdesc 802)" "pact-intermediate"
new_state; mkvm 802 Template-Debian-12 "my own template"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --run-packer ); rc=$?
check "unmarked VM is still refused" "1" "$rc"
check "unmarked VM untouched" "my own template" "$(vmdesc 802)"
new_state; mkvm 902 PACT-Debian-12 "customised"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --run-packer ); rc=$?
check "existing Packer VMID is still refused without --rebuild-templates" "1" "$rc"
check "nothing created" "902" "$(vms)"

echo "== internal promote / discard modes (Packer phase)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000902 PACT-Debian-12 packer-new
proxmox --promote-from=900000902 --promote-to=902; rc=$?
check "promote succeeds" "0 902" "$rc $(vms)"
check "name preserved from the temporary template" "PACT-Debian-12" "$(vmname 902)"
check "new content in place" "packer-new" "$(vmdesc 902)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000902 PACT-Debian-12 packer-new
export STUB_FAIL="qm clone"
proxmox --promote-from=900000902 --promote-to=902; rc=$?
unset STUB_FAIL
check "failed promote keeps the finished template" "1 900000902" "$rc $(vms)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000903 PACT-Debian-12 x
proxmox --promote-from=900000903 --promote-to=902; rc=$?
check "promote refuses a mismatched temporary VMID" "1 900000903 902" "$rc $(vms)"
new_state; mkvm 900000902 PACT-Debian-12 leftover
proxmox --discard-temp=902; rc=$?
check "discard removes a PACT temporary VM" "0 " "$rc $(vms)"
new_state; mkvm 900000902 foreign x
proxmox --discard-temp=902; rc=$?
check "discard refuses a foreign VM" "1 900000902" "$rc $(vms)"
new_state
proxmox --discard-temp=902; rc=$?
check "discard is a no-op when nothing is there" "0" "$rc"

echo "== virt-customize: installed only when missing"
new_state
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" ); rc=$?
lacks "present: apt-get not run" "$(calls)" "apt-get"
if ! PATH="/usr/bin:/bin" command -v virt-customize > /dev/null 2>&1; then
    new_state
    mkdir -p "$WORK/bin-novirt"
    cp "$BIN"/* "$WORK/bin-novirt/" && rm -f "$WORK/bin-novirt/virt-customize"
    ( cd "$WORK/cwd" && PATH="$WORK/bin-novirt:/usr/bin:/bin" PACT_WORK_BASE="$WORK" PACT_LOCK_FILE="$WORK/lock" \
        bash "$ROOT/Scripts/proxmox.sh" "${BASE_ARGS[@]}" > "$WORK/out" 2>&1 ); rc=$?
    check "missing and install fails: stops" 1 "$rc"
    contains "reports the failure" "$(cat "$WORK/out")" "failed to install libguestfs-tools"
    contains "shows apt's own error" "$(cat "$WORK/out")" "Could not open lock file"
    lacks "no VM created" "$(calls)" "qm create"
fi

echo "== proxmox.sh rejects bad values before touching qm"
for bad in "--proxmox-storage=a;b" "--proxmox-storage=a b" "--proxmox-storage=-x" "--vmid-base=08" "--vmid-base=99" "--vmid-base=99999001" "--vmid-base=1;2" "--cloudinit-user=ro ot"; do
    new_state
    proxmox --vmid-base=800 --build=debian12 --skip-checksum-verify "$bad"; rc=$?
    check "rejects [$bad]" "1 0" "$rc $(grep -c '^qm ' "$STUB_STATE/calls.log")"
done

#####################################################################################
# build.sh: validation, remote command construction, transport options
#####################################################################################
build() { # runs build.sh from a scratch cwd; output in $WORK/out
    ( cd "$WORK/cwd" && PACT_LOCK_FILE="$WORK/lock" \
        bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path=/dev/null "$@" > "$WORK/out" 2>&1 < /dev/null )
}

echo "== build.sh input validation"
new_state
build --dry-run --proxmox-host=pve.example --build-distros=debian12; rc=$?
check "valid values accepted" 0 "$rc"
for bad in "--proxmox-storage=a b" "--proxmox-storage=a;touch x" "--proxmox-storage=\$(id)" "--proxmox-storage=a'b" \
           "--build-distros=debian12;id" "--build-distros=debian12 ubuntu2404" "--build-distros=*" \
           "--proxmox-ssh-user=root;id" "--proxmox-ssh-user=-oProxyCommand=x" "--proxmox-ssh-user=a b" \
           "--proxmox-host=pve;id" "--proxmox-host=-oProxyCommand=x" \
           "--customize-cloudinit --cloudinit-user=a;b" "--ssh-known-hosts-path=/tmp/a b"; do
    case "$bad" in
        "--customize-cloudinit --cloudinit-user="*) build --dry-run --proxmox-host=pve.example --build-distros=debian12 --customize-cloudinit "${bad#--customize-cloudinit }"; rc=$? ;;
        *) build --dry-run --proxmox-host=pve.example --build-distros=debian12 "$bad"; rc=$? ;;
    esac
    check "rejects [$bad]" 1 "$rc"
    contains "  says why [$bad]" "$(cat "$WORK/out")" "Error: invalid"
done
for v in 08 99 99999001 "1;2" 8x ""; do
    ( cd "$WORK/cwd" && PACT_VMID_BASE="$v" bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path=/dev/null --dry-run --proxmox-host=pve.example --build-distros=debian12 > "$WORK/out" 2>&1 < /dev/null ); rc=$?
    if [ -z "$v" ]; then check "empty VMID base falls back to the default" 0 "$rc"; else check "rejects VMID base [$v]" 1 "$rc"; fi
done
build --dry-run --proxmox-host=pve.example --build-distros=debian12 --run-packer --proxmox-target-node="a b"; rc=$?
check "rejects bad target node with Packer" 1 "$rc"
build --dry-run --proxmox-host=pve.example --build-distros=debian12 --packer-verify-tls=maybe; rc=$?
check "bad --packer-verify-tls value is not silently accepted" 1 "$rc"

echo "== secret flags warn but still work"
build --dry-run --proxmox-host=pve.example --build-distros=debian12 --proxmox-ssh-password=x --packer-token-secret=y; rc=$?
check "still accepted" 0 "$rc"
contains "ssh password warning" "$(cat "$WORK/out")" "--proxmox-ssh-password puts a secret on the command line"
contains "token secret warning" "$(cat "$WORK/out")" "--packer-token-secret puts a secret on the command line"

echo "== pve_run quotes every word for the remote shell"
new_state
fn="$(sed -n '/^pve_ssh() {/,/^}/p;/^pve_run() {/,/^}/p' "$ROOT/Scripts/build.sh")"
# shellcheck disable=SC2016  # the payload is meant to contain unexpanded shell syntax
payload='a b;touch pwned $(touch pwned) `touch pwned` '"'"'q'"'"' "d" *'
(
    cd "$SANDBOX" || exit 1
    export SSH_PRIVATE_KEY_PATH=/nonexistent PROXMOX_SSH_USER=u PROXMOX_HOST=h
    # shellcheck disable=SC2034  # read by the pve_ssh function evaluated below
    SSH_OPTS=(-o X=y)
    eval "$fn"
    pve_run printf '[%s]' "$payload" second > "$WORK/pq.out"
)
check "arguments arrive exactly as given" "[$payload][second]" "$(cat "$WORK/pq.out")"
check "nothing was executed remotely" "no" "$([ -e "$SANDBOX/pwned" ] && echo yes || echo no)"

echo "== remote build end to end through the fake ssh/scp (key auth)"
new_state
key="$WORK/id_test"; : > "$key"; kh="$WORK/known_hosts_test"
build --proxmox-host=pve.example --ssh-private-key-path="$key" --ssh-known-hosts-path="$kh" \
    --build-distros=debian12,ubuntu2404 --skip-checksum-verify --customize-cloudinit --cloudinit-user=demo --cloudinit-password=hunter2; rc=$?
check "remote build succeeds" 0 "$rc"
check "templates created via the remote script" "802 812" "$(vms)"
contains "arguments reached proxmox.sh intact" "$(calls)" "qm create 802"
sshlog="$(cat "$STUB_STATE/ssh.log")"
contains "accept-new host key policy" "$sshlog" "StrictHostKeyChecking=accept-new"
lacks "StrictHostKeyChecking=no is gone" "$sshlog" "StrictHostKeyChecking=no"
contains "custom known_hosts used" "$sshlog" "UserKnownHostsFile=$kh"
lacks "cloud-init password not on any ssh/scp argv" "$sshlog" "hunter2"

echo "== remote password auth uses sshpass -e"
new_state
PACT_PROXMOX_SSH_PASSWORD='s3cret pass' build --proxmox-host=pve.example --build-distros=debian12 --skip-checksum-verify; rc=$?
check "password build succeeds" 0 "$rc"
sshlog="$(cat "$STUB_STATE/ssh.log")"
contains "sshpass called with -e" "$sshlog" $'--- sshpass\n-e\nssh'
contains "password only in the SSHPASS variable" "$sshlog" "SSHPASS=s3cret pass"
check "password never appears as an argument" "0" "$(grep -Fxc 's3cret pass' "$STUB_STATE/ssh.log")"
lacks "no -p password flag" "$sshlog" $'sshpass\n-p'
check "known_hosts defaults to the user's (no UserKnownHostsFile override)" "no" "$([[ "$sshlog" == *UserKnownHostsFile* ]] && echo yes || echo no)"

echo "== Packer phase (local mode)"
pk() { # extra build.sh args; env: PACT_PACKER_TOKEN_SECRET provided here, never on the command line
    PACT_PACKER_TOKEN_SECRET='tok secret' build --local --build-distros=debian12 --skip-checksum-verify \
        --run-packer --packer-token-id='ci@pam!t' --proxmox-host=pve.example "$@"
}
new_state; mkvm 802 Template-Debian-12 old-base; mkvm 902 PACT-Debian-12 OLD
pk --rebuild-templates; rc=$?
check "Packer rebuild succeeds" 0 "$rc"
check "base intermediate removed, Packer template replaced, no temporary VMs" "902" "$(vms)"
check "new Packer template in place" "packer-new" "$(vmdesc 902)"
contains "Packer built at the temporary VMID" "$(calls)" "vmid=900000902"
contains "Packer clones the base by VMID" "$(calls)" "clone_vm_id=802"
lacks "token not on the Packer command line" "$(calls)" "tok secret"
lacks "token id not on the Packer command line" "$(calls)" "ci@pam"
contains "token secret passed via PKR_VAR" "$(cat "$STUB_STATE/packer-env.log")" "PKR_VAR_proxmox_api_token_secret=tok secret"
contains "token id passed via PKR_VAR" "$(cat "$STUB_STATE/packer-env.log")" "PKR_VAR_proxmox_api_token_id=ci@pam!t"
lacks "TLS verification default: variable left at the template default" "$(cat "$STUB_STATE/packer-env.log")" "insecure_skip_tls_verify"
old_l="$(line_of 'packer build')"; dest_l="$(line_of 'qm destroy 902')"
check "old Packer template destroyed only after Packer succeeded" "yes" "$([ "$old_l" -lt "$dest_l" ] && echo yes || echo no)"

new_state; mkvm 902 PACT-Debian-12 OLD
export STUB_FAIL="packer build"
pk --rebuild-templates; rc=$?
unset STUB_FAIL
check "failed Packer build fails the run" 1 "$rc"
check "old Packer template survives; the new base is left as an intermediate; no temp VM" "802 902" "$(vms)"
check "old Packer template untouched" "OLD" "$(vmdesc 902)"
contains "left-over base is marked so the next run replaces it" "$(vmdesc 802)" "pact-intermediate"

new_state
export STUB_FAIL="packer build"
pk; rc=$?
unset STUB_FAIL
check "first run: Packer fails" "1 802" "$rc $(vms)"
pk; rc=$?
check "next run without --rebuild-templates is not blocked by the left-over base" "0 902" "$rc $(vms)"

new_state
pk --packer-verify-tls; rc=$?
check "verify-tls run succeeds" 0 "$rc"
contains "TLS verification requested through PKR_VAR" "$(cat "$STUB_STATE/packer-env.log")" "PKR_VAR_proxmox_insecure_skip_tls_verify=false"

echo "== answerfile keys for the new options"
printf 'SSH_KNOWN_HOSTS_PATH=%s\nPACKER_VERIFY_TLS=true\n' "$kh" > "$WORK/af"
new_state
( cd "$WORK/cwd" && bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path="$WORK/af" --dry-run --proxmox-host=pve.example --build-distros=debian12 > "$WORK/out" 2>&1 < /dev/null ); rc=$?
check "answerfile with the new keys loads without warnings" "0 no" "$rc $([[ "$(cat "$WORK/out")" == *"unknown setting"* ]] && echo yes || echo no)"
printf 'PACKER_VERIFY_TLS=sure\n' > "$WORK/af"
( cd "$WORK/cwd" && bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path="$WORK/af" --dry-run --proxmox-host=pve.example --build-distros=debian12 > "$WORK/out" 2>&1 < /dev/null ); rc=$?
check "invalid PACKER_VERIFY_TLS in an answerfile is rejected" 1 "$rc"

if [ "$fails" -gt 0 ]; then
    echo "$fails check(s) failed"
    exit 1
fi
echo "all lifecycle checks passed"
