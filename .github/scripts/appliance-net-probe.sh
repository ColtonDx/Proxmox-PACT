#!/usr/bin/env bash
# TEMPORARY CI experiment: find out why the libguestfs appliance gets no DHCP lease on the
# GitHub-hosted runner. Runs virt-customize on one distro's image (default debian13) under
# several host configurations in turn and prints, for each, the network backend, the
# appliance's dhcpcd log, the kernel's AppArmor messages and whether a name lookup works
# from inside a virt-customize command. Changes host settings with sudo, so it is only
# meant for a throw-away CI runner. Always exits 0; the summary table is the result.
#
# Usage: appliance-net-probe.sh [distro-id]
set -uo pipefail

# shellcheck source=.github/scripts/distro-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/distro-lib.sh"
load_distro_metadata || exit 0

distro="${1:-debian13}"
WORK="${WORK_DIR:-$(mktemp -d)}"
mkdir -p "$WORK"
url="${PACT_DISTRO_URL[$distro]}"
image="$WORK/${url##*/}"
summary="| Variant | Backend | DHCP lease | Name lookup | virt-customize rc |
|---|---|---|---|---|"

if ! curl -fsSL --retry 3 --retry-delay 2 -o "$image" "$url"; then
    echo "::error::could not download $url"
    exit 0
fi

echo "== host"
uname -r
echo "kernel.apparmor_restrict_unprivileged_userns=$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2> /dev/null || echo n/a)"
echo "kernel.unprivileged_userns_clone=$(cat /proc/sys/kernel/unprivileged_userns_clone 2> /dev/null || echo n/a)"
sudo aa-status 2> /dev/null | grep -iE 'profiles are in|passt' || echo "(aa-status unavailable)"
grep -E '^nameserver' /etc/resolv.conf
command -v passt || echo "(no passt)"
ls -l /dev/kvm

# Name server for the static variants: QEMU user networking answers DNS on 169.254.2.3;
# passt forwards to the host's resolvers, so use the host's first one there.
host_ns="$(awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf)"

# probe NAME [static-nameserver]
#   With a static name server, the command first discards whatever dhcpcd configured and
#   sets the address and route libguestfs gives the appliance (169.254.2.15/16 via
#   169.254.2.2), so DHCP is bypassed and only the data path is tested.
probe() {
    local name="$1" static_ns="${2:-}" overlay="$WORK/probe.qcow2" log="$WORK/probe.log"
    local since cmd rc backend lease dns inside
    since="$(date '+%Y-%m-%d %H:%M:%S')"
    rm -f "$overlay"
    qemu-img create -q -f qcow2 -F qcow2 -b "$image" "$overlay"
    cmd='{'
    if [ -n "$static_ns" ]; then
        cmd+=" echo '== static addressing'; ip -4 addr flush dev eth0; ip -4 addr add 169.254.2.15/16 dev eth0;"
        cmd+=" ip route replace default via 169.254.2.2 dev eth0; printf 'nameserver %s\n' $static_ns > /etc/resolv.conf;"
    fi
    cmd+=' echo "== /etc/resolv.conf"; cat /etc/resolv.conf;'
    cmd+=' echo "== addresses"; ip -4 addr; echo "== routes"; ip route;'
    cmd+=' echo "== getent hosts deb.debian.org"; getent hosts deb.debian.org || echo "(no answer)";'
    cmd+=' } > /root/pact-diag.txt 2>&1'
    timeout 900 virt-customize -v -x -a "$overlay" --run-command "$cmd" > "$log" 2>&1
    rc=$?
    inside="$(virt-cat -a "$overlay" /root/pact-diag.txt 2>&1)"
    echo "::group::$name"
    echo "-- backend and appliance DHCP"
    grep -aE 'run: passt|passt: not found|passt\[|-netdev|dhcpcd|dhclient|eth0: ' "$log" \
        | sed -e 's/\x1b\[[0-9;]*m//g' -e 's/\\x1b\[[0-9;]*m//g' | head -n 60
    echo "-- inside a virt-customize command"
    echo "$inside"
    echo "-- kernel log since this variant started (AppArmor, denials, passt)"
    sudo journalctl -k --no-pager --since "$since" 2> /dev/null | grep -iE 'apparmor|denied|passt' | tail -n 30
    sudo dmesg 2> /dev/null | grep -iE 'apparmor.*(passt|denied)' | tail -n 10
    [ "$rc" -eq 0 ] || { echo "-- virt-customize failed, last lines:"; tail -n 30 "$log"; }
    echo "::endgroup::"
    backend="slirp"; grep -q 'netdev stream' "$log" && backend="passt"
    lease="no"; grep -q 'eth0: leased' "$log" && lease="yes"
    dns="no"; grep -q '^== getent' <<< "$inside" && ! grep -q '(no answer)' <<< "$inside" && dns="yes"
    summary+=$'\n'"| $name | $backend | $lease | $dns | $rc |"
}

restrict_userns="$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2> /dev/null || echo)"

probe "1 passt, AppArmor as shipped"
probe "1s passt, AppArmor as shipped, static address" "$host_ns"

sudo apt-get install -y -qq apparmor-utils > /dev/null 2>&1
if sudo aa-complain /usr/bin/passt; then
    probe "2 passt, passt profile in complain mode"
    sudo aa-enforce /usr/bin/passt
else
    summary+=$'\n'"| 2 passt, passt profile in complain mode | - | aa-complain failed | - | - |"
fi

if [ -n "$restrict_userns" ]; then
    sudo sysctl -q -w kernel.apparmor_restrict_unprivileged_userns=0
    probe "3 passt, apparmor_restrict_unprivileged_userns=0"
    sudo sysctl -q -w "kernel.apparmor_restrict_unprivileged_userns=$restrict_userns"
else
    summary+=$'\n'"| 3 passt, apparmor_restrict_unprivileged_userns=0 | - | sysctl not present | - | - |"
fi

LIBGUESTFS_BACKEND_SETTINGS=force_tcg probe "6 passt, KVM off (force_tcg)"

sudo apt-get remove -y -qq passt > /dev/null 2>&1
probe "4 slirp (passt removed)"
probe "4s slirp, static address" 169.254.2.3
LIBGUESTFS_BACKEND_SETTINGS=force_tcg probe "6b slirp, KVM off (force_tcg)"
sudo apt-get install -y -qq passt > /dev/null 2>&1

echo "$summary"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    { echo "## libguestfs appliance network probe ($distro)"; echo; echo "$summary"; } >> "$GITHUB_STEP_SUMMARY"
fi
exit 0
