#!/usr/bin/env bash
# Customises one distro's cloud image with pact_customize_image (the function proxmox.sh
# runs on every image), boots it under QEMU/KVM, runs the Packer Ansible playbook against it
# the way Packer does, and checks the result survives a reboot. No Proxmox involved.
#
# Usage: boot-test.sh <distro-id>
# Env:   WORK_DIR   scratch directory (default: a new temp dir); serial.log lands here
#        SSH_PORT   host port forwarded to the guest's SSH (default 2222)
# Needs: qemu-system-x86, qemu-utils, cloud-image-utils, libguestfs-tools (set up by the
#        workflow so it works for an unprivileged user), ansible-core, and /dev/kvm.
set -euo pipefail

# shellcheck source=.github/scripts/distro-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/distro-lib.sh"

distro="${1:?usage: boot-test.sh <distro-id>}"
load_distro_metadata
[ -n "${PACT_DISTRO_NAME[$distro]+x}" ] || { echo "Unknown distro: $distro" >&2; exit 2; }
url="${PACT_DISTRO_URL[$distro]}"
sum_url="${PACT_DISTRO_SUM_URL[$distro]}"
algo="${PACT_DISTRO_ALGO[$distro]}"
remote_name="${url##*/}"

WORK_DIR="${WORK_DIR:-$(mktemp -d)}"
SSH_PORT="${SSH_PORT:-2222}"
mkdir -p "$WORK_DIR"
SERIAL_LOG="$WORK_DIR/serial.log"
PIDFILE="$WORK_DIR/qemu.pid"
KEY="$WORK_DIR/id_ed25519"
SSH_OPTS=(-i "$KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes -o IdentitiesOnly=yes)

step() { echo "::group::$*"; }
endstep() { echo "::endgroup::"; }
fail() { echo "::error title=Boot test ($distro)::$*"; exit 1; }

cleanup() {
    if [ -f "$PIDFILE" ]; then kill "$(cat "$PIDFILE")" 2>/dev/null || true; fi
}
trap cleanup EXIT

# shellcheck disable=SC2029
guest() { ssh "${SSH_OPTS[@]}" ci@127.0.0.1 "$@"; }

# wait_for <seconds> <description> <command...>: retry until the command succeeds.
wait_for() {
    local timeout="$1" what="$2" end
    shift 2
    end=$((SECONDS + timeout))
    until "$@" >/dev/null 2>&1; do
        [ "$SECONDS" -lt "$end" ] || fail "timed out after ${timeout}s waiting for $what"
        sleep 5
    done
}

boot_vm() {
    qemu-system-x86_64 -enable-kvm -cpu host -machine q35 -m 3072 -smp 2 \
        -display none -serial "file:$SERIAL_LOG" \
        -drive "file=$WORK_DIR/overlay.qcow2,if=virtio,format=qcow2" \
        -drive "file=$WORK_DIR/seed.iso,if=virtio,format=raw,media=cdrom,readonly=on" \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" -device virtio-net-pci,netdev=n0 \
        -daemonize -pidfile "$PIDFILE"
}

# A checksum mismatch is retried (same attempts and delay as proxmox.sh): Debian's latest/
# replaces the image and SHA512SUMS in place, so a download can catch it mid-update.
step "Download and verify $remote_name"
image="$WORK_DIR/$remote_name"
attempts="$(pact_checksum_attempts)"
delay="$(pact_checksum_retry_delay)"
for ((attempt = 1; ; attempt++)); do
    curl -fsSL --retry 3 --retry-delay 2 -o "$image" "$url" || fail "could not download $url"
    curl -fsSL --retry 3 --retry-delay 2 -o "$WORK_DIR/checksums" "$sum_url" || fail "could not download $sum_url"
    expected="$(lookup_checksum "$WORK_DIR/checksums" "$remote_name")"
    [ -n "$expected" ] || fail "$sum_url lists no checksum for $remote_name"
    actual="$("${algo}sum" "$image" | awk '{print $1}')"
    [ "$expected" = "$actual" ] && break
    [ "$attempt" -lt "$attempts" ] || fail "$algo mismatch after $attempts attempts (expected $expected, got $actual)"
    echo "::warning title=Boot test ($distro)::$algo mismatch on attempt $attempt of $attempts; downloading again in ${delay}s"
    sleep "$delay"
done
echo "Checksum OK ($algo)"
endstep

# pact_customize_image (Scripts/pact-common.sh) is the function proxmox.sh runs on every
# image before it becomes a template. The runner-specific libguestfs setup (backend, kernel
# permissions, DNS) is done by the workflow.

# PACT_BOOT_TEST_DIAG=1 (off by default; set it in the workflow when debugging) shows the
# network the libguestfs appliance gives package installs: the backend libguestfs chose
# (passt or QEMU user networking), the appliance's DHCP client log, and resolv.conf,
# addresses, routes and a name lookup from inside a virt-customize command. It runs on a
# throw-away overlay, so the image itself is untouched.
appliance_network_diag() {
    local overlay="$WORK_DIR/diag.qcow2" log="$WORK_DIR/diag-verbose.log"
    echo "virt-customize: $(virt-customize --version 2>&1)"
    echo "LIBGUESTFS_BACKEND=${LIBGUESTFS_BACKEND:-<unset>}"
    qemu-img create -q -f qcow2 -F qcow2 -b "$image" "$overlay" || return 1
    virt-customize -v -x -a "$overlay" --run-command '{
        echo "== /etc/resolv.conf"; ls -l /etc/resolv.conf; cat /etc/resolv.conf
        echo "== addresses"; ip -4 addr 2> /dev/null || cat /proc/net/dev
        echo "== routes"; ip route 2> /dev/null || cat /proc/net/route
        echo "== getent hosts archive.ubuntu.com"; getent hosts archive.ubuntu.com || echo "(no answer)"
    } > /root/pact-diag.txt 2>&1' > "$log" 2>&1 || { tail -n 40 "$log"; return 1; }
    echo "== network backend and appliance DHCP (virt-customize -v)"
    grep -aE 'run: passt|passt: not found|-netdev|dhcpcd|dhclient|eth0: ' "$log" | sed -e 's/\x1b\[[0-9;]*m//g' -e 's/\\x1b\[[0-9;]*m//g' | head -n 60
    echo "== inside the appliance, as a command sees it"
    virt-cat -a "$overlay" /root/pact-diag.txt
    rm -f "$overlay" "$log"
}

step "pact_customize_image: virt-customize --install $PACT_IMAGE_PACKAGES"
command -v virt-customize > /dev/null || fail "virt-customize is not installed (libguestfs-tools)"
if [ "${PACT_BOOT_TEST_DIAG:-}" = 1 ]; then
    echo "--- appliance network diagnostic ---"
    appliance_network_diag || echo "::warning title=Boot test ($distro)::the appliance network diagnostic did not run"
    echo "--- end of diagnostic ---"
fi
pact_customize_image "$image" || fail "virt-customize could not install $PACT_IMAGE_PACKAGES into the image"
endstep

step "Prepare overlay and cloud-init seed"
qemu-img create -q -f qcow2 -F qcow2 -b "$image" "$WORK_DIR/overlay.qcow2" 12G
ssh-keygen -q -t ed25519 -N '' -f "$KEY"
cat >"$WORK_DIR/user-data" <<UD
#cloud-config
users:
  - name: ci
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: true
    ssh_authorized_keys:
      - $(cat "$KEY.pub")
ssh_pwauth: false
UD
printf 'instance-id: pact-ci-%s\nlocal-hostname: pact-ci\n' "$distro" >"$WORK_DIR/meta-data"
cloud-localds "$WORK_DIR/seed.iso" "$WORK_DIR/user-data" "$WORK_DIR/meta-data"
endstep

step "Boot VM"
[ -w /dev/kvm ] || fail "/dev/kvm is not available to this runner"
boot_vm
wait_for 300 "SSH on the guest" guest true
echo "SSH is up"
endstep

# cloud-init exits 2 for "done, with recoverable errors" (e.g. it could not set the
# hostname under QEMU user networking); only a hard error or a timeout is a failure.
cloud_init_wait() {
    local rc=0
    timeout "$1" ssh "${SSH_OPTS[@]}" ci@127.0.0.1 'sudo cloud-init status --wait --long' || rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]
}

step "Wait for cloud-init"
cloud_init_wait 600 || fail "cloud-init did not finish successfully"
endstep

# Checked before the playbook runs, which could otherwise install them itself.
step "Check the virt-customize packages are in the booted image"
# shellcheck disable=SC2016
guest 'export PATH=$PATH:/usr/sbin:/sbin; command -v qemu-ga >/dev/null && [ -e /usr/share/bash-completion/bash_completion ]' \
    || fail "qemu-guest-agent or bash-completion is missing although virt-customize installed them"
endstep

step "Run Ansible/Playbooks/image_customizations.yml"
cat >"$WORK_DIR/inventory.ini" <<INV
[all]
guest ansible_host=127.0.0.1 ansible_port=$SSH_PORT ansible_user=ci ansible_ssh_private_key_file=$KEY ansible_ssh_common_args='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes'
INV
(
    cd "$PACT_ROOT"
    # Same extra vars the Packer ansible provisioner passes.
    timeout 1500 ansible-playbook -i "$WORK_DIR/inventory.ini" \
        -e @Ansible/Variables/vars.yml -e "distro=$distro" \
        Ansible/Playbooks/image_customizations.yml
) || fail "the customisation playbook failed"
endstep

# unzip/zip/curl/nano come from the playbook; qemu-guest-agent (what Packer's
# qemu_agent = true needs) and bash-completion from the virt-customize step above.
check_guest() {
    # shellcheck disable=SC2016
    guest 'export PATH=$PATH:/usr/sbin:/sbin; for c in unzip zip curl nano qemu-ga; do command -v "$c" >/dev/null || { echo "missing: $c"; exit 1; }; done; [ -e /usr/share/bash-completion/bash_completion ] || { echo "missing: bash-completion"; exit 1; }'
}

step "Assert customisations"
check_guest || fail "expected packages are missing after the playbook"
endstep

step "Reboot"
boot_before="$(guest cat /proc/sys/kernel/random/boot_id)"
guest 'sudo systemctl reboot' || true
sleep 20
# boot_id changes on a real reboot; SSH may briefly still answer from the old boot.
rebooted() { [ "$(guest cat /proc/sys/kernel/random/boot_id)" != "$boot_before" ]; }
wait_for 300 "the guest to come back after reboot" rebooted
cloud_init_wait 300 || fail "cloud-init unhealthy after reboot"
check_guest || fail "expected packages are missing after reboot"
guest 'systemctl is-system-running || true; systemctl --failed --no-legend || true'
endstep

echo "Boot test passed for $distro"
