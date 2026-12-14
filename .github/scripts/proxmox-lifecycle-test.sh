#!/usr/bin/env bash
# Tests for the template lifecycle (Scripts/proxmox.sh) and the remote-command / transport
# handling in Scripts/build.sh, using fake qm/curl/virt-customize/ssh/sshpass/scp/packer/
# openssl commands placed first on PATH. Nothing here touches a real Proxmox host.
# Usage: .github/scripts/proxmox-lifecycle-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
BGPIDS=()
cleanup_all() {
    local p
    for p in "${BGPIDS[@]}"; do kill "$p" 2> /dev/null; done
    rm -rf "$WORK"
}
trap cleanup_all EXIT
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

# qm: keeps a tiny VM database under $STUB_STATE/vms and logs every call.
#   STUB_FAIL          ';'-separated substrings; a call whose "qm <args>" text contains one
#                      fails before changing anything.
#   STUB_DELAY_MATCH   substring; a matching call sleeps STUB_DELAY seconds first.
# destroy refuses a VM whose disks are the base of a linked clone (a config under
# $STUB_STATE/pve naming base-<id>-disk-N); clone without "--full 1" makes a linked clone.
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
if [ "${1:-}" != clone ] && [ -n "${STUB_DELAY_MATCH:-}" ] && [[ "$cmd" == *"$STUB_DELAY_MATCH"* ]]; then sleep "${STUB_DELAY:-2}"; fi
sub="${1:-}"; shift
case "$sub" in
    status) [ -d "$V/$1" ] && { echo "status: stopped"; exit 0; }; exit 2 ;;
    create)
        id="$1"; shift
        [ -d "$V/$id" ] && { echo "unable to create VM $id: already exists" >&2; exit 1; }
        mkdir -p "$V/$id"; name=""
        while [ $# -gt 0 ]; do
            case "$1" in --name) name="$2" ;; --tags) echo "$2" > "$V/$id/tags" ;; esac
            shift
        done
        echo "$name" > "$V/$id/name" ;;
    set)
        id="$1"; shift
        [ -d "$V/$id" ] || exit 2
        while [ $# -gt 0 ]; do
            case "$1" in
                --description) echo "$2" > "$V/$id/description" ;;
                --tags) echo "$2" > "$V/$id/tags" ;;
            esac
            shift
        done ;;
    config)
        [ -d "$V/$1" ] || exit 2
        echo "name: $(cat "$V/$1/name")"
        [ -f "$V/$1/description" ] && echo "description: $(cat "$V/$1/description")"
        [ -f "$V/$1/tags" ] && echo "tags: $(cat "$V/$1/tags")"
        [ -f "$V/$1/lock" ] && echo "lock: clone"
        [ -f "$V/$1/template" ] && echo "template: 1"
        exit 0 ;;
    clone)
        src="$1"; dst="$2"; shift 2
        [ -d "$V/$src" ] || exit 2
        [ -d "$V/$dst" ] && exit 1
        mkdir -p "$V/$dst"; cp "$V/$src/name" "$V/$dst/name"
        [ -f "$V/$src/description" ] && cp "$V/$src/description" "$V/$dst/description"
        [ -f "$V/$src/tags" ] && cp "$V/$src/tags" "$V/$dst/tags"
        echo "$src" > "$V/$dst/clonedfrom"
        # A matching delay happens mid-clone: the half-made VM exists and is locked meanwhile.
        if [ -n "${STUB_DELAY_MATCH:-}" ] && [[ "$cmd" == *"$STUB_DELAY_MATCH"* ]]; then
            touch "$V/$dst/lock"; sleep "${STUB_DELAY:-2}"; rm -f "$V/$dst/lock"
        fi
        full=no
        while [ $# -gt 0 ]; do
            case "$1" in
                --name) echo "$2" > "$V/$dst/name" ;;
                --description) echo "$2" > "$V/$dst/description" ;;
                --full) [ "$2" = 1 ] && full=yes ;;
            esac
            shift
        done
        [ "$full" = yes ] && touch "$V/$dst/full" || touch "$V/$dst/linked" ;;
    template) [ -d "$V/$1" ] || exit 2; touch "$V/$1/template" ;;
    destroy)
        [ -d "$V/$1" ] || exit 2
        [ -f "$V/$1/lock" ] && [[ "$*" != *--skiplock* ]] && { echo "VM $1 is locked (clone)" >&2; exit 1; }
        for c in "$S"/pve/nodes/*/qemu-server/*.conf; do
            [ -f "$c" ] && [ "$(basename "$c" .conf)" != "$1" ] && grep -q "base-$1-disk-" "$c" \
                && { echo "volume has linked clones: $(basename "$c" .conf)" >&2; exit 1; }
        done
        rm -rf "${V:?}/$1" ;;
    disk) ;;
    *) echo "stub qm: unsupported $sub" >&2; exit 1 ;;
esac
EOF

# curl: "downloads" a dummy image to the -o target.
#   STUB_SUMS_FILE    served for checksum-file URLs (*SUMS, *CHECKSUM)
#   STUB_BAD_IMAGES   the first N image downloads are corrupt ("corrupt" instead of "image")
cat > "$BIN/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "${STUB_STATE:?}/calls.log"
[[ "${STUB_FAIL:-}" == *curl* ]] && exit 22
out="" url=""
while [ $# -gt 0 ]; do
    case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac
    shift
done
[ -n "$out" ] || exit 0
if [ -n "${STUB_SUMS_FILE:-}" ] && [[ "$url" == *SUMS || "$url" == *CHECKSUM ]]; then
    cp "$STUB_SUMS_FILE" "$out"
    exit 0
fi
n=$(( $(cat "$STUB_STATE/images" 2> /dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_STATE/images"
if [ "$n" -le "${STUB_BAD_IMAGES:-0}" ]; then echo corrupt > "$out"; else echo image > "$out"; fi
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

# openssl passwd -6 -stdin: logs argv (to prove the password is not on it) and prints a
# recognisable fake hash of the password read from stdin.
cat > "$BIN/openssl" <<'EOF'
#!/bin/bash
echo "openssl $*" >> "${STUB_STATE:?}/calls.log"
read -r pw
echo "\$6\$stub\$HASH-$(printf '%s' "$pw" | tr -dc 'a-z0-9' | head -c 8)"
EOF

# ssh: behaves like a remote login shell in $SANDBOX: after the options and the target the
# remaining words are joined with spaces and parsed by bash (what sshd does with them).
# All argv is logged, one argument per line.
cat > "$BIN/ssh" <<'EOF'
#!/bin/bash
{ echo "--- ssh"; printf '%s\n' "$@"; } >> "${STUB_STATE:?}/ssh.log"
if [ "${STUB_SSH_FAIL:-}" = hostkey ]; then
    echo "Host key verification failed." >&2
    exit 255
fi
while [ $# -gt 0 ]; do
    case "$1" in -o|-i) shift 2 ;; -*) shift ;; *) break ;; esac
done
shift   # the user@host target
cmd="$*"
cd "${SANDBOX:?}" || exit 1
# STUB_SSH_DEAD_OUT: the output channel of the proxmox.sh run is already torn down (a vanished
# client): every write to it fails with a broken pipe.
if [ -n "${STUB_SSH_DEAD_OUT:-}" ] && [[ "$cmd" == *"'pact-run'"* ]]; then
    exec 1> >(exit 0) 2> >(exit 0)
    sleep 0.3
fi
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

# packer: init is a no-op; build "creates" a template at -var vmid=N (named STUB_PACKER_NAME,
# tagged only when the template declared vm_tags and so received it) unless told to fail.
cat > "$BIN/packer" <<'EOF'
#!/bin/bash
S="${STUB_STATE:?}"
echo "packer $*" >> "$S/calls.log"
env | grep '^PKR_VAR_' | sort >> "$S/packer-env.log"
[ "$1" = init ] && exit 0
[ -n "${STUB_DELAY_PACKER:-}" ] && sleep "$STUB_DELAY_PACKER"
vmid=""; tags=""
for a in "$@"; do
    case "$a" in vmid=*) vmid="${a#vmid=}" ;; vm_tags=*) tags="${a#vm_tags=}" ;; esac
done
if [[ "${STUB_FAIL:-}" == *"packer build"* ]]; then
    # STUB_PACKER_LEAVE: a failed build that leaves its (unfinished, tagged) VM behind.
    if [ -n "${STUB_PACKER_LEAVE:-}" ]; then
        mkdir -p "$S/vms/$vmid"; echo "PACT-Debian-12" > "$S/vms/$vmid/name"
        [ -n "$tags" ] && echo "$tags" > "$S/vms/$vmid/tags"
    fi
    exit 1
fi
mkdir -p "$S/vms/$vmid"
echo "${STUB_PACKER_NAME:-PACT-Debian-12}" > "$S/vms/$vmid/name"
echo "packer-new" > "$S/vms/$vmid/description"
[ -n "$tags" ] && echo "$tags" > "$S/vms/$vmid/tags"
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
    export PACT_PVE_DIR="$STUB_STATE/pve"
    mkdir -p "$STUB_STATE/vms" "$SANDBOX" "$PACT_PVE_DIR/nodes/n1/qemu-server"
    : > "$STUB_STATE/calls.log"
    unset STUB_FAIL STUB_DELAY_MATCH STUB_DELAY STUB_DELAY_PACKER STUB_PACKER_NAME STUB_PACKER_LEAVE STUB_SSH_FAIL STUB_SSH_DEAD_OUT STUB_SUMS_FILE STUB_BAD_IMAGES
}
# mkvm ID NAME [DESCRIPTION] [TAGS] [template|vm]   (default: an untagged template)
mkvm() {
    mkdir -p "$STUB_STATE/vms/$1"
    echo "$2" > "$STUB_STATE/vms/$1/name"
    [ -n "${3:-}" ] && echo "$3" > "$STUB_STATE/vms/$1/description"
    [ -n "${4:-}" ] && echo "$4" > "$STUB_STATE/vms/$1/tags"
    [ "${5:-template}" = template ] && touch "$STUB_STATE/vms/$1/template"
    return 0
}
OLDRUN="pact;pact-run-999"        # tags of a PACT VM left by an earlier (dead) run
vms() { find "$STUB_STATE/vms" -mindepth 1 -maxdepth 1 -printf '%f ' | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//'; }
vmname() { cat "$STUB_STATE/vms/$1/name" 2> /dev/null; }
vmdesc() { cat "$STUB_STATE/vms/$1/description" 2> /dev/null; }
vmtags() { cat "$STUB_STATE/vms/$1/tags" 2> /dev/null; }
calls() { cat "$STUB_STATE/calls.log"; }
line_of() { grep -n -- "$1" "$STUB_STATE/calls.log" | head -1 | cut -d: -f1; }
linked_clone_conf() { # clone-vmid base-vmid
    echo "scsi0: local-lvm:base-$2-disk-0/vm-$1-disk-0,size=8G" > "$PACT_PVE_DIR/nodes/n1/qemu-server/$1.conf"
}
wait_for_call() { # substring [seconds]  -> waits until the stub log has it
    local i
    for ((i = 0; i < ${2:-100}; i++)); do
        grep -q -- "$1" "$STUB_STATE/calls.log" 2> /dev/null && return 0
        sleep 0.1
    done
    return 1
}

# Run proxmox.sh directly against the stubs (it takes the host lock itself). Output in
# $WORK/out. PACT_RUN_ID gives the run a known id.
proxmox() {
    ( cd "$WORK/cwd" && PACT_RUN_ID="${RUNID:-111}" PACT_WORK_BASE="$WORK" PACT_LOCK_FILE="$WORK/lock" \
        bash "$ROOT/Scripts/proxmox.sh" "$@" > "$WORK/out" 2>&1 )
}

CI_ENV=(PACT_CI_USER_B64="$(printf demo | base64)" PACT_CI_PASSWORD_B64="$(printf 'pw' | base64)" PACT_CI_SSHKEYS_B64="$(printf 'ssh-ed25519 AAAA test' | base64)")
BASE_ARGS=(--vmid-base=800 --proxmox-storage=local-lvm --build=debian12 --skip-checksum-verify --customize-cloudinit)
TEMP=900000802
RUNTAGS="pact;pact-run-111"

#####################################################################################
echo "== fresh build, no existing VMID (non-rebuild path)"
new_state
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" ); rc=$?
check "fresh build succeeds" 0 "$rc"
check "template created in place" "802" "$(vms)"
check "named Template-Debian-12" "Template-Debian-12" "$(vmname 802)"
check "a finished template keeps only the pact tag (no run tag)" "pact" "$(vmtags 802)"
contains "tags given at creation" "$(calls)" "qm create 802 --name Template-Debian-12 --ostype l26 --tags $RUNTAGS"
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
lacks "nothing downloaded" "$(calls)" "curl"

echo "== rebuild success swaps the template"
new_state; mkvm 802 old-template OLD
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "rebuild succeeds" 0 "$rc"
check "only the final VMID remains" "802" "$(vms)"
check "name is the final name" "Template-Debian-12" "$(vmname 802)"
check "it is a new VM cloned from the temporary one" "$TEMP" "$(cat "$STUB_STATE/vms/802/clonedfrom" 2> /dev/null)"
check "full clone, never linked" "yes no" "$([ -f "$STUB_STATE/vms/802/full" ] && echo yes || echo no) $([ -f "$STUB_STATE/vms/802/linked" ] && echo yes || echo no)"
contains "clone is asked for explicitly with --full 1" "$(calls)" "qm clone $TEMP 802 --name Template-Debian-12 --full 1"
check "final VMID is a template" "yes" "$([ -f "$STUB_STATE/vms/802/template" ] && echo yes || echo no)"
check "final tags: pact only" "pact" "$(vmtags 802)"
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

for fail in "qm clone" "qm set 802 --tags" "template 802"; do
    new_state; mkvm 802 old-template OLD
    export STUB_FAIL="$fail"
    ( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
    unset STUB_FAIL
    check "[$fail] aborts" 1 "$rc"
    check "[$fail] no partial VM at the final VMID; finished replacement kept" "$TEMP" "$(vms)"
    contains "[$fail] message tells how to finish" "$(cat "$WORK/out")" "qm clone $TEMP 802"
done

echo "== recovery: a finished replacement kept at the temporary VMID is resumed, not deleted"
new_state; mkvm 802 old-template OLD
export STUB_FAIL="qm clone"
( export "${CI_ENV[@]}"; RUNID=999 proxmox "${BASE_ARGS[@]}" --rebuild-templates ) # leaves only the temporary template
unset STUB_FAIL
check "setup: only the replacement exists" "$TEMP" "$(vms)"
curls_before="$(grep -c curl "$STUB_STATE/calls.log")"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "next run succeeds, the recovered template counts as built" "0 802" "$rc $(vms)"
contains "it announced the resumed promotion" "$(cat "$WORK/out")" "completing the promotion"
check "nothing was downloaded or rebuilt" "$curls_before" "$(grep -c curl "$STUB_STATE/calls.log")"
# Without --rebuild-templates the recovered template is kept and the run reports the conflict.
new_state; mkvm "$TEMP" Template-Debian-12 "" "$OLDRUN;pact-intermediate"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" ); rc=$?
check "recovered without --rebuild-templates: the run succeeds, template restored, nothing rebuilt" "0 802" "$rc $(vms)"
check "recovered template keeps its name, intermediate tag and original run tag" "Template-Debian-12 pact;pact-run-999;pact-intermediate" "$(vmname 802) $(vmtags 802)"
lacks "no rebuild" "$(calls)" "qm create"
# A stale temporary copy while the final template exists is just removed.
new_state; mkvm 802 old-template OLD "$OLDRUN"; mkvm "$TEMP" Template-Debian-12 "" "$OLDRUN"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "stale temporary copy removed, rebuild done" "0 802" "$rc $(vms)"
# An unfinished temporary VM from a dead run is removed.
new_state; mkvm "$TEMP" half-built "" "$OLDRUN" vm
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" ); rc=$?
check "unfinished PACT temporary VM removed; template built" "0 802" "$rc $(vms)"

echo "== recovery when the final VMID holds a partial VM (the clone was interrupted)"
new_state; mkvm "$TEMP" Template-Debian-12 "" "$OLDRUN" template; mkvm 802 Template-Debian-12 "" "$OLDRUN" vm
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "a partial unlocked PACT VM is replaced from the finished copy" "0 802" "$rc $(vms)"
contains "  and says so" "$(cat "$WORK/out")" "partial leftover of an interrupted promotion"
check "  the result is a finished template" "yes" "$([ -f "$STUB_STATE/vms/802/template" ] && echo yes || echo no)"
new_state; mkvm "$TEMP" Template-Debian-12 "" "$OLDRUN" template; mkvm 802 Template-Debian-12 "" "$OLDRUN" vm; touch "$STUB_STATE/vms/802/lock"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "a locked partial VM is refused; the only good copy is never deleted" "1 802 $TEMP" "$rc $(vms)"
contains "  with the manual recovery commands" "$(cat "$WORK/out")" "qm unlock 802"
new_state; mkvm "$TEMP" Template-Debian-12 "" "$OLDRUN" template; mkvm 802 someone-elses "" "" vm
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "a partial VM that is not PACT's is refused too" "1 802 $TEMP" "$rc $(vms)"
# A real interruption: TERM during `qm clone --full` (the half-made VM is locked meanwhile).
new_state; mkvm 802 old-template OLD
export STUB_DELAY_MATCH="qm clone" STUB_DELAY=2
( export "${CI_ENV[@]}"; cd "$WORK/cwd" && PACT_RUN_ID=111 PACT_WORK_BASE="$WORK" PACT_LOCK_FILE="$WORK/lock" \
    exec bash "$ROOT/Scripts/proxmox.sh" "${BASE_ARGS[@]}" --rebuild-templates > "$WORK/out" 2>&1 ) &
bgpid=$!; BGPIDS+=("$bgpid")
wait_for_call "qm clone"
kill -TERM "$bgpid"; wait "$bgpid"; rc=$?
unset STUB_DELAY_MATCH STUB_DELAY
check "terminated during the clone: the partial final VM is removed, the finished copy kept" "143 $TEMP" "$rc $(vms)"
( export "${CI_ENV[@]}"; RUNID=222 proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "the next run resumes from the kept copy" "0 802" "$rc $(vms)"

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

echo "== ownership is by tag, never by name"
new_state; mkvm 802 old-template OLD; mkvm "$TEMP" PACT-Debian-12 KEEP
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "a VM in the temporary range without the pact tag is refused even if it is named like ours" "1" "$rc"
check "nothing touched" "802 $TEMP" "$(vms)"
check "foreign VM kept" "KEEP" "$(vmdesc $TEMP)"
lacks "nothing downloaded" "$(calls)" "curl"
new_state; mkvm 802 old-template OLD; mkvm "$TEMP" anything-at-all "" "$OLDRUN" vm
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "a tagged leftover is reclaimed whatever it is named" "0 802" "$rc $(vms)"
new_state; mkvm 802 old-template OLD; mkvm "$TEMP" mine "" "$RUNTAGS" vm
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "a VM tagged with the running run's own id is never reclaimed" "1 802 $TEMP" "$rc $(vms)"

echo "== linked clones are detected before anything is downloaded"
new_state; mkvm 802 old-template OLD; linked_clone_conf 105 802; linked_clone_conf 106 802
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "rebuild refused" 1 "$rc"
contains "names the clones" "$(cat "$WORK/out")" "linked clones (VMID 105 106)"
lacks "nothing downloaded" "$(calls)" "curl"
check "nothing changed" "802" "$(vms)"
new_state; mkvm 802 old-template OLD; mkvm 902 PACT-Debian-12 OLD "$OLDRUN"; linked_clone_conf 107 902
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates --run-packer ); rc=$?
check "the Packer template's linked clones refuse the run too" "1" "$rc"
contains "names the clone" "$(cat "$WORK/out")" "VMID 902 cannot be replaced: it has linked clones (VMID 107)"
lacks "nothing downloaded" "$(calls)" "curl"
new_state; mkvm 802 old-template OLD; linked_clone_conf 802 802
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --rebuild-templates ); rc=$?
check "the template's own config is not a linked clone" 0 "$rc"
# The promotion re-checks right before destroying the old template.
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000902 PACT-Debian-12 packer-new; linked_clone_conf 108 902
proxmox --promote-from=900000902 --promote-to=902; rc=$?
check "promote refuses while linked clones exist" "1 900000902 902" "$rc $(vms)"
check "old template intact" "OLD" "$(vmdesc 902)"

echo "== a build that is killed mid-way cleans up its VM"
new_state
export STUB_DELAY_MATCH="--scsi0" STUB_DELAY=2
( export "${CI_ENV[@]}"; cd "$WORK/cwd" && PACT_RUN_ID=111 PACT_WORK_BASE="$WORK" PACT_LOCK_FILE="$WORK/lock" \
    exec bash "$ROOT/Scripts/proxmox.sh" "${BASE_ARGS[@]}" > "$WORK/out" 2>&1 ) &
bgpid=$!; BGPIDS+=("$bgpid")
wait_for_call "--scsi0"
check "the VM existed while the build was running" "802" "$(vms)"
kill -TERM "$bgpid"
wait "$bgpid"; rc=$?
unset STUB_DELAY_MATCH STUB_DELAY
check "terminated (143)" 143 "$rc"
check "its unfinished VM was destroyed" "" "$(vms)"
contains "and says so" "$(cat "$WORK/out")" "Removed unfinished VMID 802"

echo "== two runs at once: the second waits, nothing is deleted across runs"
new_state
export STUB_DELAY_MATCH="qm template" STUB_DELAY=2
( export "${CI_ENV[@]}"; cd "$WORK/cwd" && PACT_RUN_ID=111 PACT_WORK_BASE="$WORK" PACT_LOCK_FILE="$WORK/lock" \
    exec bash "$ROOT/Scripts/proxmox.sh" "${BASE_ARGS[@]}" > "$WORK/out1" 2>&1 ) &
bg1=$!; BGPIDS+=("$bg1")
wait_for_call "qm create 802"
( export "${CI_ENV[@]}"; cd "$WORK/cwd" && PACT_RUN_ID=222 PACT_WORK_BASE="$WORK" PACT_LOCK_FILE="$WORK/lock" \
    exec bash "$ROOT/Scripts/proxmox.sh" --vmid-base=900 --proxmox-storage=local-lvm --build=debian12 --skip-checksum-verify > "$WORK/out2" 2>&1 ) &
bg2=$!; BGPIDS+=("$bg2")
wait "$bg1"; rc1=$?; wait "$bg2"; rc2=$?
unset STUB_DELAY_MATCH STUB_DELAY
check "both succeed" "0 0" "$rc1 $rc2"
contains "the second reported waiting" "$(cat "$WORK/out2")" "waiting for it to finish"
check "the second run only started after the first had finished" "yes" "$([ "$(line_of "qm template 802")" -lt "$(line_of "qm create 902")" ] && echo yes || echo no)"
check "both templates exist" "802 902" "$(vms)"
contains "each was created under its own run id" "$(calls)" "qm create 802 --name Template-Debian-12 --ostype l26 --tags pact;pact-run-111"
contains "  (second run)" "$(calls)" "qm create 902 --name Template-Debian-12 --ostype l26 --tags pact;pact-run-222"
lacks "no destroy happened" "$(calls)" "qm destroy"
rm -f "$WORK/out"

echo "== --run-packer: leftover intermediate does not block the next run"
new_state; mkvm 802 Template-Debian-12 "" "$OLDRUN;pact-intermediate"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --run-packer ); rc=$?
check "tagged intermediate of another run is replaced without --rebuild-templates" "0 802" "$rc $(vms)"
check "new base is tagged as an intermediate of this run" "$RUNTAGS;pact-intermediate" "$(vmtags 802)"
new_state; mkvm 802 Template-Debian-12 "my own template"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --run-packer ); rc=$?
check "an untagged VM is still refused" "1" "$rc"
check "untouched" "my own template" "$(vmdesc 802)"
new_state; mkvm 802 Template-Debian-12 "" "$OLDRUN"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --run-packer ); rc=$?
check "a PACT template that is not an intermediate is still refused" "1" "$rc"
new_state; mkvm 902 PACT-Debian-12 "customised" "$OLDRUN"
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --run-packer ); rc=$?
check "existing Packer VMID is still refused without --rebuild-templates" "1 902" "$rc $(vms)"
new_state; mkvm 900000902 whatever "" "$OLDRUN" template
( export "${CI_ENV[@]}"; proxmox "${BASE_ARGS[@]}" --run-packer --rebuild-templates ); rc=$?
check "finished Packer template at its temporary VMID is promoted to 902 up front" "0 802 902" "$rc $(vms)"
check "  and keeps its name; tagged pact only, no intermediate or run tag" "whatever pact" "$(vmname 902) $(vmtags 902)"

echo "== internal promote / discard modes (Packer phase)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000902 PACT-Debian-12 packer-new
proxmox --promote-from=900000902 --promote-to=902; rc=$?
check "promote succeeds" "0 902" "$rc $(vms)"
check "name preserved from the temporary template" "PACT-Debian-12" "$(vmname 902)"
check "new content in place, tagged pact only" "packer-new pact" "$(vmdesc 902) $(vmtags 902)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000902 custom-name packer-new "pact;pact-run-111;pact-intermediate"
proxmox --promote-from=900000902 --promote-to=902; rc=$?
check "a Packer template carrying copied tags loses run/intermediate tags, any name" "0 custom-name pact" "$rc $(vmname 902) $(vmtags 902)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000902 custom-name packer-new "mytag;owner-x"
proxmox --promote-from=900000902 --promote-to=902; rc=$?
check "a custom template's own tags survive tagging and promotion" "0 mytag;owner-x;pact" "$rc $(vmtags 902)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000902 PACT-Debian-12 packer-new
export STUB_FAIL="qm clone"
proxmox --promote-from=900000902 --promote-to=902; rc=$?
unset STUB_FAIL
check "failed promote keeps the finished template" "1 900000902" "$rc $(vms)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000903 PACT-Debian-12 x
proxmox --promote-from=900000903 --promote-to=902; rc=$?
check "promote refuses a mismatched temporary VMID" "1 900000903 902" "$rc $(vms)"
new_state; mkvm 900000902 any-name leftover "$OLDRUN" vm
proxmox --discard-temp=902; rc=$?
check "discard removes an unfinished PACT-tagged temporary VM" "0 " "$rc $(vms)"
new_state; mkvm 900000902 any-name leftover "$RUNTAGS" vm
proxmox --discard-temp=902; rc=$?
check "discard also removes this run's own leftover (the lock excludes other runs)" "0 " "$rc $(vms)"
new_state; mkvm 902 PACT-Debian-12 OLD; mkvm 900000902 any-name leftover "$OLDRUN" template
proxmox --discard-temp=902; rc=$?
check "discard removes a stale finished copy when the final template exists" "0 902" "$rc $(vms)"
new_state; mkvm 900000902 any-name leftover "$OLDRUN" template
proxmox --discard-temp=902; rc=$?
check "discard never deletes the only finished copy" "1 900000902" "$rc $(vms)"
new_state; mkvm 900000902 PACT-Debian-12 x
proxmox --discard-temp=902; rc=$?
check "discard refuses an untagged VM" "1 900000902" "$rc $(vms)"
new_state
proxmox --discard-temp=902; rc=$?
check "discard is a no-op when nothing is there" "0" "$rc"

echo "== --destroy-intermediate only removes this run's intermediate"
new_state; mkvm 802 Template-Debian-12 "" "$RUNTAGS;pact-intermediate"
proxmox --destroy-intermediate=802; rc=$?
check "this run's intermediate is removed" "0 " "$rc $(vms)"
new_state; mkvm 802 Template-Debian-12 "" "$OLDRUN;pact-intermediate"
proxmox --destroy-intermediate=802; rc=$?
check "another run's intermediate is not" "1 802" "$rc $(vms)"
new_state; mkvm 802 Template-Debian-12 "" "$RUNTAGS"
proxmox --destroy-intermediate=802; rc=$?
check "a PACT template that is not an intermediate is not" "1 802" "$rc $(vms)"
new_state; mkvm 802 Template-Debian-12 "" "pact-intermediate"
proxmox --destroy-intermediate=802; rc=$?
check "a VM without the pact tag is not" "1 802" "$rc $(vms)"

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
           "--build-distros=debian12;id" "--build-distros=*" "--build-distros=debian12|id" \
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
build --dry-run --proxmox-host=pve.example "--build-distros=Debian12, ubuntu2404 ,fedora44"; rc=$?
check "a distro list with spaces and capitals is normalised, not rejected" "0 yes" "$rc $([[ "$(cat "$WORK/out")" == *"Selected distros         debian12 ubuntu2404 fedora44"* ]] && echo yes || echo no)"

echo "== distro selection end to end: build.sh resolves once, proxmox.sh builds exactly that"
new_state
build --dry-run --proxmox-host=pve.example --build-distros=ubuntu; rc=$?
check "a family resolves in the plan" "0 yes" "$rc $([[ "$(cat "$WORK/out")" == *"Selected distros         ubuntu2204 ubuntu2404 ubuntu2604 ubuntu2610"* ]] && echo yes || echo no)"
plan="$(sed -n 's/^  \([A-Za-z0-9.-]*\): \([0-9]*\)$/\1=\2/p' "$WORK/out" | xargs)"
check "the plan lists each template with its VMID" "Ubuntu-2204=811 Ubuntu-2404=812 Ubuntu-2604=814 Ubuntu-2610=815" "$plan"
build --dry-run --proxmox-host=pve.example --build-distros=debian12 --run-packer; rc=$?
contains "the Packer plan adds 100" "$(cat "$WORK/out")" "Debian-12: base 802 -> Packer 902"
for bad in debian11 "debian12,bogus" "all,nope"; do
    new_state
    build --local --proxmox-host=pve.example --build-distros="$bad" --skip-checksum-verify; rc=$?
    check "build.sh refuses unknown distros [$bad] before touching the host" "1 0" "$rc $(grep -c '^qm ' "$STUB_STATE/calls.log")"
    contains "  and says which [$bad]" "$(cat "$WORK/out")" "unknown distro(s):"
done
new_state
build --local --build-distros=debian --skip-checksum-verify; rc=$?
check "a family builds through the stubs" "0 802 803" "$rc $(vms)"
contains "proxmox.sh received the resolved ids, not the raw selection" "$(cat "$WORK/out")" "build='debian12,debian13'"
new_state
build --local "--build-distros=Fedora45, debian12" --skip-checksum-verify; rc=$?
check "a mixed-case list builds exactly the named distros" "0 802 825" "$rc $(vms)"
contains "  passed on resolved" "$(cat "$WORK/out")" "build='debian12,fedora45'"
new_state
proxmox --vmid-base=800 --build=fedora --skip-checksum-verify; rc=$?
check "proxmox.sh on its own resolves a family the same way" "0 824 825" "$rc $(vms)"
new_state
proxmox --vmid-base=800 --build=debian12,bogus --skip-checksum-verify; rc=$?
check "proxmox.sh on its own refuses an unknown distro instead of skipping it" "1 0" "$rc $(grep -c '^qm \|^curl ' "$STUB_STATE/calls.log")"
contains "  and says which" "$(cat "$WORK/out")" "unknown distro(s): bogus"
new_state
mkdir -p "$WORK/nolist"
cp "$ROOT/Scripts/proxmox.sh" "$ROOT/Scripts/pact-common.sh" "$WORK/nolist/"
( cd "$WORK/cwd" && PACT_LOCK_FILE="$WORK/lock" bash "$WORK/nolist/proxmox.sh" --build=debian12 > "$WORK/out" 2>&1 ); rc=$?
check "proxmox.sh without distros.list next to it stops" "1 0" "$rc $(grep -c '^qm ' "$STUB_STATE/calls.log")"
contains "  and says what is missing" "$(cat "$WORK/out")" "distros.list not found"

echo "== checksum mismatch: download and verify are retried, then the build fails"
# SHA512SUMS listing the hash of a good download ("image\n") under the upstream file name.
printf '%s  debian-12-genericcloud-amd64.qcow2\n' "$(echo image | sha512sum | cut -d' ' -f1)" > "$WORK/SHA512SUMS"
new_state
export STUB_SUMS_FILE="$WORK/SHA512SUMS" STUB_BAD_IMAGES=2
PACT_CHECKSUM_RETRY_DELAY=0 proxmox --vmid-base=800 --build=debian12; rc=$?
check "two mismatches then a good download: the build succeeds" "0 802" "$rc $(vms)"
check "  after three downloads" 3 "$(cat "$STUB_STATE/images")"
contains "  and says why it retried" "$(cat "$WORK/out")" "Checksum mismatch for Template-Debian-12 (attempt 1 of 3)"
new_state
export STUB_SUMS_FILE="$WORK/SHA512SUMS" STUB_BAD_IMAGES=5
PACT_CHECKSUM_RETRY_DELAY=0 proxmox --vmid-base=800 --build=debian12; rc=$?
check "a mismatch on every try fails the build with nothing created" "1 " "$rc $(vms)"
check "  after the configured number of tries" 3 "$(cat "$STUB_STATE/images")"
lacks "  virt-customize never saw an unverified image" "$(calls)" "virt-customize"
new_state
export STUB_SUMS_FILE="$WORK/SHA512SUMS" STUB_BAD_IMAGES=1
PACT_CHECKSUM_ATTEMPTS=1 PACT_CHECKSUM_RETRY_DELAY=0 proxmox --vmid-base=800 --build=debian12; rc=$?
check "PACT_CHECKSUM_ATTEMPTS=1 means no retry" "1 1" "$rc $(cat "$STUB_STATE/images")"
new_state
: > "$WORK/EMPTYSUMS"
export STUB_SUMS_FILE="$WORK/EMPTYSUMS"
PACT_CHECKSUM_RETRY_DELAY=0 proxmox --vmid-base=800 --build=debian12; rc=$?
check "a checksum file without an entry for the image fails at once (no retry)" "1 1" "$rc $(cat "$STUB_STATE/images")"
unset STUB_SUMS_FILE STUB_BAD_IMAGES

echo "== a pre-staged distro end to end (temporary copy of Scripts/)"
mkdir -p "$WORK/staged"
cp -R "$ROOT/Scripts" "$WORK/staged/Scripts"
echo "debian14 Debian-14 4 debian staged debian-14.qcow2 https://example.invalid/d14.qcow2 https://example.invalid/SHA512SUMS sha512" >> "$WORK/staged/Scripts/distros.list"
sbuild() { ( cd "$WORK/cwd" && PACT_LOCK_FILE="$WORK/lock" bash "$WORK/staged/Scripts/build.sh" --no-tui --answerfile-path=/dev/null "$@" > "$WORK/out" 2>&1 < /dev/null ); }
new_state
sbuild --dry-run --proxmox-host=pve.example --build-distros=all; rc=$?
check "'all' leaves the staged distro out of the plan" "0 no" "$rc $([[ "$(cat "$WORK/out")" == *Debian-14* ]] && echo yes || echo no)"
sbuild --dry-run --proxmox-host=pve.example --build-distros=debian; rc=$?
check "its family leaves it out" "0 no" "$rc $([[ "$(cat "$WORK/out")" == *Debian-14* ]] && echo yes || echo no)"
sbuild --local --build-distros=debian14 --skip-checksum-verify; rc=$?
check "naming it builds it" "0 804" "$rc $(vms)"
contains "  with the pre-staged warning from proxmox.sh" "$(cat "$WORK/out")" "debian14 is pre-staged"

echo "== secret flags warn but still work"
build --dry-run --proxmox-host=pve.example --build-distros=debian12 --proxmox-ssh-password=x --packer-token-secret=y; rc=$?
check "still accepted" 0 "$rc"
contains "ssh password warning" "$(cat "$WORK/out")" "--proxmox-ssh-password puts a secret on the command line"
contains "token secret warning" "$(cat "$WORK/out")" "--packer-token-secret puts a secret on the command line"

echo "== pve_run (the real function) quotes every word for the remote shell"
new_state
(
    cd "$SANDBOX" || exit 1
    # shellcheck source=Scripts/pact-common.sh
    . "$ROOT/Scripts/pact-common.sh"
    # shellcheck source=Scripts/pact-remote.sh
    . "$ROOT/Scripts/pact-remote.sh"
    PROXMOX_SSH_USER=u PROXMOX_HOST=h SSH_PRIVATE_KEY_PATH=/nonexistent SSH_KNOWN_HOSTS_PATH=""
    pact_ssh_init
    # shellcheck disable=SC2016  # the payload is meant to contain unexpanded shell syntax
    payload='a b;touch pwned $(touch pwned) `touch pwned` '"'"'q'"'"' "d" * newline
second'
    pve_run printf '[%s]' "$payload" second > "$WORK/pq.out"
    printf '%s' "$payload" > "$WORK/pq.payload"
)
check "arguments arrive exactly as given" "[$(cat "$WORK/pq.payload")][second]" "$(cat "$WORK/pq.out")"
check "nothing was executed remotely" "no" "$([ -e "$SANDBOX/pwned" ] && echo yes || echo no)"

echo "== remote build end to end through the fake ssh/scp (key auth)"
new_state
key="$WORK/id_test"; : > "$key"; kh="$WORK/known_hosts_test"
build --proxmox-host=pve.example --ssh-private-key-path="$key" --ssh-known-hosts-path="$kh" \
    --build-distros=debian12,ubuntu2404 --skip-checksum-verify --customize-cloudinit --cloudinit-user=demo --cloudinit-password=hunter2 --cloudinit-ssh-keys="ssh-ed25519 AAAA key"; rc=$?
check "remote build succeeds" 0 "$rc"
check "templates created via the remote script" "802 812" "$(vms)"
contains "arguments reached proxmox.sh intact" "$(calls)" "qm create 802"
sshlog="$(cat "$STUB_STATE/ssh.log")"
contains "accept-new host key policy" "$sshlog" "StrictHostKeyChecking=accept-new"
lacks "StrictHostKeyChecking=no is gone" "$sshlog" "StrictHostKeyChecking=no"
contains "keepalive interval set" "$sshlog" "ServerAliveInterval=15"
contains "keepalive count set" "$sshlog" "ServerAliveCountMax=4"
contains "custom known_hosts used" "$sshlog" "UserKnownHostsFile=$kh"
lacks "cloud-init password not on any ssh/scp argv" "$sshlog" "hunter2"
lacks "cloud-init ssh key not on any ssh/scp argv" "$sshlog" "AAAA"
contains "proxmox.sh and its shared constants were copied from this checkout, not fetched" "$sshlog" "pact-common.sh"
contains "the distro list was copied along with them" "$sshlog" "distros.list"
lacks "no remote download of scripts" "$(calls)" "curl -fsSL"
check "the run directory and lock session are gone afterwards" "0" "$(find "$SANDBOX" -maxdepth 1 -name 'pact_build_*' | wc -l | tr -d ' ')"
contains "the password was hashed on the client" "$(calls)" "--cipassword \$6\$stub\$HASH-hunter2"
contains "openssl read it from stdin (no -stdin-less argv with the password)" "$(calls)" "openssl passwd -6 -stdin"
lacks "the plaintext never reached qm" "$(calls)" "--cipassword hunter2"
real_hash="no"
if command -v /usr/bin/openssl > /dev/null 2>&1; then
    h="$(printf '%s' 'x' | /usr/bin/openssl passwd -6 -stdin 2> /dev/null)"
    # shellcheck disable=SC2016  # literal $6$ prefix
    [[ "$h" == '$6$'* ]] && real_hash="yes"
    check "real openssl produces a \$6\$ hash from stdin" "yes" "$real_hash"
fi

echo "== host key problem gives a hint"
new_state
STUB_SSH_FAIL=hostkey build --proxmox-host=pve.example --ssh-private-key-path="$key" --build-distros=debian12; rc=$?
check "fails" 1 "$rc"
contains "suggests ssh-keygen -R" "$(cat "$WORK/out")" "ssh-keygen -R pve.example"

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

echo "== a remote build whose client is killed cleans up on the host"
new_state; export STUB_DELAY_MATCH="--scsi0" STUB_DELAY=8
( cd "$WORK/cwd" && PACT_LOCK_FILE="$WORK/lock" exec bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path=/dev/null \
    --proxmox-host=pve.example --ssh-private-key-path="$key" --build-distros=debian12 --skip-checksum-verify > "$WORK/out" 2>&1 < /dev/null ) &
bgpid=$!; BGPIDS+=("$bgpid")
wait_for_call "--scsi0"
check "the VM existed while the remote build was running" "802" "$(vms)"
SECONDS=0
kill -TERM "$bgpid"
wait "$bgpid"; rc=$?
took=$SECONDS
unset STUB_DELAY_MATCH STUB_DELAY
check "client terminated" 143 "$rc"
check "the host stopped the whole process group at once (the stubbed qm step takes 8s; clean-up took under 6s)" "yes" "$([ "$took" -lt 6 ] && echo yes || echo "no (${took}s)")"
for _ in $(seq 1 40); do [ -z "$(vms)" ] && break; sleep 0.1; done
check "the host side removed the unfinished VM promptly (the whole process group was stopped, not just waited for)" "" "$(vms)"
check "run directory removed on the host" "0" "$(find "$SANDBOX" -maxdepth 1 -name 'pact_build_*' | wc -l | tr -d ' ')"
rm -f "$WORK/out"

echo "== a vanished client: the output channel is gone, cleanup still happens"
new_state
STUB_SSH_DEAD_OUT=1 build --proxmox-host=pve.example --ssh-private-key-path="$key" --build-distros=debian12 --skip-checksum-verify; rc=$?
check "a build with a dead output channel still completes on the host" "802" "$(vms)"
new_state; export STUB_DELAY_MATCH="--scsi0" STUB_DELAY=8 STUB_SSH_DEAD_OUT=1
( cd "$WORK/cwd" && PACT_LOCK_FILE="$WORK/lock" exec bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path=/dev/null \
    --proxmox-host=pve.example --ssh-private-key-path="$key" --build-distros=debian12 --skip-checksum-verify > "$WORK/out" 2>&1 < /dev/null ) &
bgpid=$!; BGPIDS+=("$bgpid")
wait_for_call "--scsi0"
kill -TERM "$bgpid"; wait "$bgpid"
unset STUB_DELAY_MATCH STUB_DELAY STUB_SSH_DEAD_OUT
for _ in $(seq 1 40); do [ -z "$(vms)" ] && break; sleep 0.1; done
check "the unfinished VM is removed even though nothing could be written to the client" "" "$(vms)"
check "no run directory is left" "0" "$(find "$SANDBOX" -maxdepth 1 -name 'pact_build_*' | wc -l | tr -d ' ')"
rm -f "$WORK/out"

echo "== Packer phase (local mode)"
pk() { # extra build.sh args; the token secret comes from the environment, never the command line
    PACT_PACKER_TOKEN_SECRET='tok secret' build --local --build-distros=debian12 --skip-checksum-verify \
        --run-packer --packer-token-id='ci@pam!t' --proxmox-host=pve.example "$@"
}
new_state; mkvm 802 Template-Debian-12 old-base; mkvm 902 PACT-Debian-12 OLD
pk --rebuild-templates; rc=$?
check "Packer rebuild succeeds" 0 "$rc"
check "base intermediate removed, Packer template replaced, no temporary VMs" "902" "$(vms)"
check "new Packer template in place" "packer-new" "$(vmdesc 902)"
contains "the VM name comes from distros.list through PKR_VAR_vm_name" "$(cat "$STUB_STATE/packer-env.log")" "PKR_VAR_vm_name=PACT-Debian-12"
lacks "  not through -var" "$(calls)" "vm_name="
contains "Packer built at the temporary VMID" "$(calls)" "vmid=900000902"
contains "Packer clones the base by VMID" "$(calls)" "clone_vm_id=802"
contains "Packer got the ownership tags" "$(calls)" "vm_tags=pact;pact-run-"
lacks "token not on the Packer command line" "$(calls)" "tok secret"
lacks "token id not on the Packer command line" "$(calls)" "ci@pam"
contains "token secret passed via PKR_VAR" "$(cat "$STUB_STATE/packer-env.log")" "PKR_VAR_proxmox_api_token_secret=tok secret"
contains "token id passed via PKR_VAR" "$(cat "$STUB_STATE/packer-env.log")" "PKR_VAR_proxmox_api_token_id=ci@pam!t"
lacks "TLS verification default: variable left at the template default" "$(cat "$STUB_STATE/packer-env.log")" "insecure_skip_tls_verify"
old_l="$(line_of 'packer build')"; dest_l="$(line_of 'qm destroy 902')"
check "old Packer template destroyed only after Packer succeeded" "yes" "$([ "$old_l" -lt "$dest_l" ] && echo yes || echo no)"
runid_build="$(grep -o 'pact-run-[0-9]*' "$STUB_STATE/calls.log" | head -1)"
check "one run id across the build and Packer phases" "yes" "$([[ "$(calls)" == *"vm_tags=pact;$runid_build"* ]] && echo yes || echo no)"
check "the finished Packer template carries no run tag" "pact" "$(vmtags 902)"

new_state; mkvm 902 PACT-Debian-12 OLD
export STUB_FAIL="packer build"
pk --rebuild-templates; rc=$?
unset STUB_FAIL
check "failed Packer build fails the run" 1 "$rc"
check "old Packer template survives; the new base is left as an intermediate; no temp VM" "802 902" "$(vms)"
check "old Packer template untouched" "OLD" "$(vmdesc 902)"
contains "left-over base is tagged so the next run replaces it" "$(vmtags 802)" "pact-intermediate"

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

new_state; mkvm 802 Template-Debian-12 old-base; mkvm 902 PACT-Debian-12 OLD
export STUB_FAIL="packer build" STUB_PACKER_LEAVE=1
pk --rebuild-templates; rc=$?
unset STUB_FAIL STUB_PACKER_LEAVE
check "a failed Packer build that leaves its VM behind: the leftover (this run's own tag) is removed in-run" "1 802 902" "$rc $(vms)"
check "old Packer template untouched" "OLD" "$(vmdesc 902)"

echo "== Cloud-Init password: already hashed values pass through (Proxmox's own pattern)"
new_state
# shellcheck disable=SC2016  # literal hashes
PACT_CLOUDINIT_PASSWORD='$6$abc$defghi' build --local --build-distros=debian12 --skip-checksum-verify --customize-cloudinit --cloudinit-user=demo; rc=$?
check "an already hashed password is not hashed again" "0 no" "$rc $([[ "$(calls)" == *openssl* ]] && echo yes || echo no)"
# shellcheck disable=SC2016  # literal hash
contains "  and reaches qm unchanged" "$(calls)" '--cipassword $6$abc$defghi'
new_state
# shellcheck disable=SC2016
PACT_CLOUDINIT_PASSWORD='$6$onlyone' build --local --build-distros=debian12 --skip-checksum-verify --customize-cloudinit --cloudinit-user=demo; rc=$?
check "a value that is not a complete crypt hash is hashed" "0 yes" "$rc $([[ "$(calls)" == *openssl* ]] && echo yes || echo no)"

echo "== custom Packer template: any vm_name, no tag variable, no token variables"
cat > "$WORK/custom.pkr.hcl" <<'EOF'
variable "vmid" {
  type = string
}
variable "distro" {
  type = string
}
EOF
new_state; mkvm 902 PACT-Debian-12 OLD
export STUB_PACKER_NAME="my-golden-image"
pk --rebuild-templates --custom-packerfile="$WORK/custom.pkr.hcl"; rc=$?
unset STUB_PACKER_NAME
check "build succeeds" "0 902" "$rc $(vms)"
check "the template keeps the custom name" "my-golden-image" "$(vmname 902)"
check "it was tagged after the build, before promotion" "yes" "$([[ "$(calls)" == *"qm set 900000902 --tags pact;pact-run-"* ]] && echo yes || echo no)"
contains "warns that the token goes through -var" "$(cat "$WORK/out")" "does not declare proxmox_api_token_id"
lacks "no vm_tags variable passed to a template that lacks it" "$(calls)" "vm_tags="
new_state; mkvm 900000902 my-golden-image "" "$OLDRUN" vm
pk --custom-packerfile="$WORK/custom.pkr.hcl"; rc=$?
check "a tagged leftover with a custom name does not block the next run" "0 902" "$rc $(vms)"

echo "== the lock is held through the Packer phase"
new_state
export STUB_DELAY_PACKER=3
( cd "$WORK/cwd" && PACT_PACKER_TOKEN_SECRET=s PACT_LOCK_FILE="$WORK/lock" exec bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path=/dev/null \
    --local --build-distros=debian12 --skip-checksum-verify --run-packer --packer-token-id=t --proxmox-host=pve.example > "$WORK/out" 2>&1 < /dev/null ) &
bgpid=$!; BGPIDS+=("$bgpid")
wait_for_call "packer build"
( cd "$WORK/cwd" && PACT_RUN_ID=333 PACT_WORK_BASE="$WORK" PACT_LOCK_FILE="$WORK/lock" PACT_LOCK_TIMEOUT=1 \
    bash "$ROOT/Scripts/proxmox.sh" "${BASE_ARGS[@]}" --vmid-base=700 --rebuild-templates > "$WORK/out2" 2>&1 ); rc=$?
check "another run cannot start while Packer is building" 1 "$rc"
contains "it timed out waiting for the lock" "$(cat "$WORK/out2")" "timed out waiting"
wait "$bgpid"; rc=$?
unset STUB_DELAY_PACKER
check "the Packer run itself completes" "0 902" "$rc $(vms)"
rm -f "$WORK/out"

echo "== remote Packer path through the fake ssh"
new_state; mkvm 802 Template-Debian-12 old-base; mkvm 902 PACT-Debian-12 OLD
PACT_PACKER_TOKEN_SECRET='tok secret' build --proxmox-host=pve.example --ssh-private-key-path="$key" --build-distros=debian12 \
    --skip-checksum-verify --run-packer --packer-token-id='ci@pam!t' --rebuild-templates; rc=$?
check "remote Packer build succeeds" "0 902" "$rc $(vms)"
check "new Packer template in place" "packer-new" "$(vmdesc 902)"
contains "the VM name comes from distros.list through PKR_VAR_vm_name" "$(cat "$STUB_STATE/packer-env.log")" "PKR_VAR_vm_name=PACT-Debian-12"
lacks "  not through -var" "$(calls)" "vm_name="
runid_remote="$(grep -o 'pact-run-[0-9]*' "$STUB_STATE/calls.log" | head -1)"
check "the same run id is used for the build and Packer phases" "yes" "$([[ "$(calls)" == *"vm_tags=pact;$runid_remote"* ]] && echo yes || echo no)"
check "finished Packer template carries no run tag" "pact" "$(vmtags 902)"
check "the remote run directory is gone" "0" "$(find "$SANDBOX" -maxdepth 1 -name 'pact_build_*' | wc -l | tr -d ' ')"
lacks "the token never reached the host" "$(cat "$STUB_STATE/ssh.log")" "tok secret"

echo "== answerfile keys for the new options"
printf 'SSH_KNOWN_HOSTS_PATH=%s\nPACKER_VERIFY_TLS=true\n' "$kh" > "$WORK/af"
new_state
( cd "$WORK/cwd" && bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path="$WORK/af" --dry-run --proxmox-host=pve.example --build-distros=debian12 > "$WORK/out" 2>&1 < /dev/null ); rc=$?
check "answerfile with the new keys loads without warnings" "0 no" "$rc $([[ "$(cat "$WORK/out")" == *"unknown setting"* ]] && echo yes || echo no)"
printf 'PACKER_VERIFY_TLS=sure\n' > "$WORK/af"
( cd "$WORK/cwd" && bash "$ROOT/Scripts/build.sh" --no-tui --answerfile-path="$WORK/af" --dry-run --proxmox-host=pve.example --build-distros=debian12 > "$WORK/out" 2>&1 < /dev/null ); rc=$?
check "invalid PACKER_VERIFY_TLS in an answerfile is rejected" 1 "$rc"

echo "== test.sh reads .env.local as data, not code"
mkdir -p "$WORK/repo"
cp -r "$ROOT/Scripts" "$WORK/repo/Scripts"
# shellcheck disable=SC2016  # hostile values written literally on purpose
printf 'PROXMOX_HOST="$(touch %s/pwned2)"\nPROXMOX_STORAGE='"'"'`touch %s/pwned2`'"'"'\n' "$WORK" "$WORK" > "$WORK/repo/.env.local"
bash "$WORK/repo/Scripts/test.sh" --help > "$WORK/out" 2>&1; rc=$?
check "test.sh --help works with a hostile .env.local" 0 "$rc"
check "nothing in .env.local was executed" "absent" "$([ -e "$WORK/pwned2" ] && echo present || echo absent)"
printf 'touch %s/pwned2\n' "$WORK" > "$WORK/repo/.env.local"
bash "$WORK/repo/Scripts/test.sh" --help > "$WORK/out" 2>&1; rc=$?
check "a non KEY=value line is rejected, not run" "1 absent" "$rc $([ -e "$WORK/pwned2" ] && echo present || echo absent)"

if [ "$fails" -gt 0 ]; then
    echo "$fails check(s) failed"
    exit 1
fi
echo "all lifecycle checks passed"
