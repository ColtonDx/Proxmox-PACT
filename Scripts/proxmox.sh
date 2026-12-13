#!/bin/bash

################################################################################
# Proxmox Template Creation Script
#
# This script is executed on the Proxmox server to download cloud images and
# create VM templates with cloud-init and QEMU-guest-agent support.
#
# Normally executed remotely by build.sh via SSH, but can also be run locally
# on the Proxmox host directly.
#
# CLI Arguments:
#   --vmid-base=NUM             Base VMID for templates (default: 800)
#                               Also accepts: --vmid=NUM (for backward compatibility)
#   --proxmox-storage=NAME      Storage pool name (default: local-lvm)
#                               Also accepts: --storage=NAME (for backward compatibility)
#   --build=LIST                Comma-separated list of distros to create
#                               Options: all, debian, ubuntu, or individual names
#                               Example: debian12,ubuntu2404,fedora44
#   --rebuild-templates         Replace existing templates at the target VMIDs. The old
#                               template is only removed once its replacement has been
#                               built successfully (see "Transactional replace" below)
#   --run-packer                Packer will customize templates after creation
#                               Also accepts: --packer-enabled (for backward compatibility)
#   --customize-cloudinit       Apply Cloud-Init defaults (username/password/SSH key) to templates
#   --cloudinit-user=USER       Cloud-Init default username (requires --customize-cloudinit)
#   --cloudinit-password=PASS  Cloud-Init default password (stored by Proxmox as a hash; SSH keys are safer)
#   --cloudinit-ssh-key-file=PATH  Local path (on this host) to a file of SSH public keys, one per line
#   --help                      Display help message
#
# When run remotely by build.sh, the Cloud-Init password and SSH keys are instead passed
# via PACT_CI_USER_B64/PACT_CI_PASSWORD_B64/PACT_CI_SSHKEYS_B64 environment variables
# (base64-encoded so arbitrary content survives the SSH command line intact).
#
# Distro Options:
#   Individual: debian12, debian13, ubuntu2204, ubuntu2404, ubuntu2604, ubuntu2610, fedora44, fedora45
#   Groups:     debian (all Debian versions), ubuntu (all Ubuntu versions), fedora (all Fedora versions)
#   Special:    all (create every released distro)
#
#   Pre-staged distros are wired up ahead of their upstream release. They are left out of
#   "all" and of the family groups so a normal build never reaches for an image that is
#   not published yet; name one explicitly (--build=<id>) to opt in. See
#   STAGED_DISTRO_IDS below.
#
# VMIDs Assignment (with default VMID_BASE=800):
#   debian12: 802,   debian13: 803
#   ubuntu2204: 811, ubuntu2404: 812, ubuntu2604: 814, ubuntu2610: 815
#   fedora44: 824,   fedora45: 825
#
# If Packer is enabled (--run-packer), customized VMs get base+100 offset
# Example: debian12 base template = 802, Packer customized = 902
#
# Transactional replace (--rebuild-templates):
#   A VMID that already exists is never destroyed before its replacement is complete.
#   The replacement is built at a temporary VMID (900000000 + final VMID, e.g. 900000802
#   for 802; see pact-common.sh), checking the exit code of every qm step. If any step
#   fails, only the temporary VM is destroyed and the existing template is left untouched.
#   On success the old template is destroyed and the temporary one is full-cloned to the
#   final VMID (Proxmox cannot renumber a VM in place), marked as a template, and the
#   temporary VM is removed. The one remaining failure window is that last swap: if it is
#   interrupted after the old template was removed, the finished replacement stays at the
#   temporary VMID and the next run completes the promotion instead of deleting it.
#   A VMID with no existing VM is built in place and removed again if any step fails.
#   Everything is checked up front, before any download: temporary VMIDs must be free or
#   reclaimable, and a template that is about to be replaced must have no linked clones.
#
# Ownership and locking:
#   Every VM this script creates is tagged "pact" and "pact-run-<run id>"; base templates
#   built for Packer also get "pact-intermediate". Only VMs carrying the "pact" tag are
#   ever cleaned up automatically (names are not used), and never one of the running run.
#   One host-wide lock (flock) is held for the whole run; build.sh holds it for the full
#   run including the Packer phase and tells this script so with PACT_LOCK_HELD=1.
#   A leftover intermediate base from an interrupted run is replaced on the next run.
#
# Usage Examples:
#   # Create Debian 12 and Ubuntu 24.04 templates
#   ./proxmox.sh --vmid-base=800 --proxmox-storage=local-lvm --build=debian12,ubuntu2404
#
#   # Create all templates and enable Packer customization
#   ./proxmox.sh --vmid-base=800 --proxmox-storage=local-lvm --build=all --run-packer
#
#   # Rebuild existing templates (delete and recreate)
#   ./proxmox.sh --vmid-base=800 --proxmox-storage=local-lvm --build=debian --rebuild-templates
#
################################################################################

# Shared constants (temporary VMID range, VMID cap, ownership tags, input patterns). It must
# sit next to this script; build.sh ships both files together.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ ! -f "$SCRIPT_DIR/pact-common.sh" ]; then
    echo "Error: $SCRIPT_DIR/pact-common.sh not found (it must be next to proxmox.sh)." >&2
    exit 1
fi
# shellcheck source=Scripts/pact-common.sh
. "$SCRIPT_DIR/pact-common.sh"

# Identifies this run in the tags of the VMs it creates. build.sh passes one id for the whole
# run (build and Packer phases); a direct run makes its own.
PACT_RUN_ID="${PACT_RUN_ID:-$(date +%s)$RANDOM}"

# Where Proxmox keeps cluster-wide VM/CT configs (overridable for tests).
PACT_PVE_DIR="${PACT_PVE_DIR:-/etc/pve}"

# --- CLI parameter handling ---
# Defaults if not provided on the command line
DEFAULT_VMID_BASE=800
DEFAULT_PROXMOX_STORAGE="local-lvm"

# Define distro metadata: id|name|vmid_offset|filename|download_url|checksum_url|checksum_algo
# The id field is used for filtering (debian12, ubuntu2404, etc.)
#
# checksum_url points at the checksum file the distro publishes alongside the image, and
# checksum_algo selects the tool used to verify it (sha512 -> sha512sum, etc). Three
# different layouts are in play and verify_image_checksum() handles all of them:
#   Debian  SHA512SUMS  GNU coreutils : "<hash>  <name>"
#   Ubuntu  SHA256SUMS  GNU, binary   : "<hash> *<name>"
#   Fedora  *-CHECKSUM  BSD tagged    : "SHA256 (<name>) = <hash>"
declare -a DISTRO_METADATA=(
    "debian12|Debian-12|2|debian-12-template.qcow2|https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2|https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS|sha512"
    "debian13|Debian-13|3|debian-13-template.qcow2|https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2|https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS|sha512"
    "ubuntu2204|Ubuntu-2204|11|ubuntu-2204-template.img|https://cloud-images.ubuntu.com/releases/22.04/release/ubuntu-22.04-server-cloudimg-amd64.img|https://cloud-images.ubuntu.com/releases/22.04/release/SHA256SUMS|sha256"
    "ubuntu2404|Ubuntu-2404|12|ubuntu-2404-template.img|https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img|https://cloud-images.ubuntu.com/releases/24.04/release/SHA256SUMS|sha256"
    "ubuntu2604|Ubuntu-2604|14|ubuntu-2604-template.img|https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img|https://cloud-images.ubuntu.com/releases/26.04/release/SHA256SUMS|sha256"
    "ubuntu2610|Ubuntu-2610|15|ubuntu-2610-template.img|https://cloud-images.ubuntu.com/releases/stonking/release/ubuntu-26.10-server-cloudimg-amd64.img|https://cloud-images.ubuntu.com/releases/stonking/release/SHA256SUMS|sha256"
    "fedora44|Fedora-44|24|fedora-44-template.qcow2|https://fedora.mirror.constant.com/fedora/linux/releases/44/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-44-1.7.x86_64.qcow2|https://fedora.mirror.constant.com/fedora/linux/releases/44/Cloud/x86_64/images/Fedora-Cloud-44-1.7-x86_64-CHECKSUM|sha256"
    "fedora45|Fedora-45|25|fedora-45-template.qcow2|https://fedora.mirror.constant.com/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2|https://fedora.mirror.constant.com/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-45-1.4-x86_64-CHECKSUM|sha256"
)

# List of known distro ids, derived from DISTRO_METADATA above (single source of truth).
declare -a DISTRO_IDS=()
for _entry in "${DISTRO_METADATA[@]}"; do
    DISTRO_IDS+=("${_entry%%|*}")
done

# Distros wired up ahead of their upstream release. Their metadata row above is complete
# and correct, but the image it points at is not published yet, so they are excluded from
# "all" and from family-group matches ("ubuntu"); naming one explicitly opts in.
# build.sh and test.sh read this list from here, so it stays a single source of truth.
# On release day, deleting the id from this list is the only functional change needed to
# promote it; the docs that call it out by name (README, .env.local.sample,
# examples/commands.md) want refreshing at the same time. Empty: nothing is pre-staged.
declare -a STAGED_DISTRO_IDS=()

# True when the given distro id is pre-staged (see STAGED_DISTRO_IDS above).
is_staged() {
    local candidate="$1" staged
    for staged in "${STAGED_DISTRO_IDS[@]}"; do
        [ "$staged" = "$candidate" ] && return 0
    done
    return 1
}

# Rendered into --help only when something is pre-staged, so the section disappears by
# itself once every distro has been promoted.
_staged_usage=""
if [ "${#STAGED_DISTRO_IDS[@]}" -gt 0 ]; then
    _staged_usage="
                      Pre-staged (not in 'all' or a group; name it to opt in):
                        ${STAGED_DISTRO_IDS[*]}"
fi

print_usage() {
        cat <<EOF
Usage: $0 [--vmid-base=800] [--proxmox-storage=local-lvm] [--build=LIST] [--rebuild-templates] [--run-packer]

Options:
    --vmid-base=NUM        Base VMID to use. Defaults to ${DEFAULT_VMID_BASE}.
    --proxmox-storage=NAME Storage pool to use. Defaults to ${DEFAULT_PROXMOX_STORAGE}.
    --build=LIST      Comma-separated list of distros to build. Special values:
                        all      - build every released distro (default)
                        debian   - debian12, debian13
                        ubuntu   - ubuntu2204, ubuntu2404, ubuntu2604, ubuntu2610
                        fedora   - fedora44, fedora45
                      Individual names: ${DISTRO_IDS[*]}${_staged_usage}
    --rebuild-templates     Replace existing templates at the target VMIDs (destructive, but only
                      once the replacement has been built; a failed build leaves the old
                      template untouched). Without this flag, existing VMs are preserved.
    --run-packer      Packer will be used for customization. Checks both base and packer VMIDs.
    --skip-checksum-verify  Do NOT verify downloaded images against the distro's published
                      checksum. Verification is on by default; only skip it if a mirror's
                      checksum file is unavailable.
    --customize-cloudinit    Apply Cloud-Init defaults (username/password/SSH key) to created templates.
    --cloudinit-user=USER    Cloud-Init default username (requires --customize-cloudinit).
    --cloudinit-password=PASS  Cloud-Init default password (stored as a hash in the VM config; SSH keys are safer).
    --cloudinit-ssh-key-file=PATH  Local path to a file of SSH public keys, one per line.
    --help            Show this help and exit
EOF
}

# Runtime defaults (CLI arguments below may override these)
VMID_BASE="${DEFAULT_VMID_BASE}"
PROXMOX_STORAGE="${PROXMOX_STORAGE:-$DEFAULT_PROXMOX_STORAGE}"
BUILD_DISTROS="all"
REBUILD_TEMPLATES=false
RUN_PACKER=false
PROMOTE_FROM=""
PROMOTE_TO=""
PROMOTE_NAME=""
DISCARD_TEMP=""
DESTROY_INTERMEDIATE=""
VERIFY_CHECKSUMS=true
CUSTOMIZE_CLOUDINIT=false
CLOUDINIT_USER=""
CLOUDINIT_PASSWORD=""
CLOUDINIT_SSH_KEYS=""
CLOUDINIT_SSH_KEY_FILE=""

# When build.sh drives this script over SSH, Cloud-Init password/SSH key content is handed
# off via base64-encoded environment variables (set right before this script runs) rather
# than CLI arguments, so arbitrary content (spaces, newlines) survives the SSH command line
# intact. CLI arguments (parsed below) still take precedence for direct/manual invocation.
[ -n "${PACT_CI_USER_B64:-}" ]     && CLOUDINIT_USER="$(printf '%s' "$PACT_CI_USER_B64" | base64 -d)"
[ -n "${PACT_CI_PASSWORD_B64:-}" ] && CLOUDINIT_PASSWORD="$(printf '%s' "$PACT_CI_PASSWORD_B64" | base64 -d)"
[ -n "${PACT_CI_SSHKEYS_B64:-}" ]  && CLOUDINIT_SSH_KEYS="$(printf '%s' "$PACT_CI_SSHKEYS_B64" | base64 -d)"

for arg in "$@"; do
    case "$arg" in
        --vmid-base=*) VMID_BASE="${arg#*=}" ;;
        --vmid=*) VMID_BASE="${arg#*=}" ;;
        --proxmox-storage=*) PROXMOX_STORAGE="${arg#*=}" ;;
        --storage=*) PROXMOX_STORAGE="${arg#*=}" ;;
        --build=*) BUILD_DISTROS="${arg#*=}" ;;
        --rebuild-templates) REBUILD_TEMPLATES=true ;;
        --run-packer) RUN_PACKER=true ;;
        --packer-enabled) RUN_PACKER=true ;;
        --skip-checksum-verify) VERIFY_CHECKSUMS=false ;;
        --customize-cloudinit) CUSTOMIZE_CLOUDINIT=true ;;
        --cloudinit-user=*) CLOUDINIT_USER="${arg#*=}" ;;
        --cloudinit-password=*) CLOUDINIT_PASSWORD="${arg#*=}" ;;
        --cloudinit-ssh-key-file=*) CLOUDINIT_SSH_KEY_FILE="${arg#*=}" ;;
        # Internal modes used by build.sh for the Packer phase (see promote_template and
        # the --discard-temp handling below); not meant to be typed by hand.
        --promote-from=*) PROMOTE_FROM="${arg#*=}" ;;
        --promote-to=*) PROMOTE_TO="${arg#*=}" ;;
        --promote-name=*) PROMOTE_NAME="${arg#*=}" ;;
        --discard-temp=*) DISCARD_TEMP="${arg#*=}" ;;
        --destroy-intermediate=*) DESTROY_INTERMEDIATE="${arg#*=}" ;;
        --help) print_usage; exit 0 ;;
        *) echo "Unknown option: $arg"; print_usage; exit 1 ;;
    esac
done

# Strict input checks: these values end up in qm commands, so reject anything unexpected
# up front. (build.sh validates the same patterns before it ever reaches this script.)
if ! pact_valid_vmid_base "$VMID_BASE"; then
    echo "Error: VMID base must be an integer between $PACT_VMID_MIN and $PACT_VMID_BASE_MAX (got '$VMID_BASE')." >&2
    exit 1
fi
if ! [[ "$PROXMOX_STORAGE" =~ $PACT_RE_STORAGE ]]; then
    echo "Error: invalid storage name '$PROXMOX_STORAGE' (letters, digits, '.', '_' and '-' only)." >&2
    exit 1
fi
if [ -n "$CLOUDINIT_USER" ] && ! [[ "$CLOUDINIT_USER" =~ $PACT_RE_USER ]]; then
    echo "Error: invalid Cloud-Init user name '$CLOUDINIT_USER'." >&2
    exit 1
fi
for _v in "$PROMOTE_FROM" "$PROMOTE_TO" "$DISCARD_TEMP" "$DESTROY_INTERMEDIATE"; do
    if [ -n "$_v" ] && ! [[ "$_v" =~ ^[1-9][0-9]{2,8}$ ]]; then
        echo "Error: invalid VMID '$_v'." >&2
        exit 1
    fi
done
if ! [[ "$PROMOTE_NAME" =~ ^[A-Za-z0-9._-]*$ ]]; then
    echo "Error: invalid template name." >&2
    exit 1
fi
if ! [[ "$PACT_RUN_ID" =~ $PACT_RE_RUN_ID ]]; then
    echo "Error: invalid PACT_RUN_ID '$PACT_RUN_ID'." >&2
    exit 1
fi

# A local key file (only meaningful when this script is invoked directly on the host that
# has it; build.sh always sends key content via PACT_CI_SSHKEYS_B64 instead) overrides any
# key content picked up above.
if [ -n "$CLOUDINIT_SSH_KEY_FILE" ]; then
    if [ ! -f "$CLOUDINIT_SSH_KEY_FILE" ]; then
        echo "Error: Cloud-Init SSH key file not found: $CLOUDINIT_SSH_KEY_FILE" >&2
        exit 1
    fi
    CLOUDINIT_SSH_KEYS="$(cat "$CLOUDINIT_SSH_KEY_FILE")"
fi

if [ "$CUSTOMIZE_CLOUDINIT" = true ] && [ -n "$CLOUDINIT_PASSWORD" ]; then
    if [[ "$CLOUDINIT_PASSWORD" =~ $PACT_RE_CRYPT_HASH ]]; then
        echo "Warning: the Cloud-Init default password hash is stored in each VM's Proxmox config (qm config <vmid>). Prefer SSH keys where possible." >&2
    else
        echo "Warning: the Cloud-Init default password is given in plain text here; Proxmox stores a hash of it in each VM's config (qm config <vmid>). Prefer SSH keys, or let build.sh hash it first." >&2
    fi
fi

# Parse the build list into SELECTED_DISTROS. "all"/empty selects every released distro; a
# group prefix (debian/ubuntu/fedora) selects its released members; otherwise an individual
# id is matched. An exact id is the only way to select a pre-staged distro. Unknown items
# are warned about and ignored.
SELECTED_DISTROS=""
if [ -z "${BUILD_DISTROS}" ] || [ "${BUILD_DISTROS}" = "all" ]; then
    for id in "${DISTRO_IDS[@]}"; do
        is_staged "$id" || SELECTED_DISTROS="${SELECTED_DISTROS} $id"
    done
else
    for item in $(echo "$BUILD_DISTROS" | tr ',' ' '); do
        matched=false
        staged_only=false
        for id in "${DISTRO_IDS[@]}"; do
            if [ "$id" = "$item" ]; then
                # An exact id opts in, pre-staged or not.
                SELECTED_DISTROS="${SELECTED_DISTROS} $id"; matched=true
            elif [[ "$id" == "$item"* ]]; then
                # A group/prefix match never drags in a pre-staged distro.
                if is_staged "$id"; then
                    staged_only=true
                else
                    SELECTED_DISTROS="${SELECTED_DISTROS} $id"; matched=true
                fi
            fi
        done
        if [ "$matched" = false ]; then
            if [ "$staged_only" = true ]; then
                echo "Warning: '$item' only matches pre-staged distros (${STAGED_DISTRO_IDS[*]}) - name one explicitly to build it. Ignoring." >&2
            else
                echo "Warning: unknown build item '$item' - ignoring" >&2
            fi
        fi
    done
fi

# Remove duplicates and normalize spacing
SELECTED_DISTROS="$(echo "$SELECTED_DISTROS" | tr ' ' '\n' | sort -u | tr '\n' ' ' | xargs)"

# A pre-staged distro was asked for by name: build it, but say plainly that the image may
# not exist yet, so a 404 here reads as "not released" rather than a broken script.
for id in $SELECTED_DISTROS; do
    if is_staged "$id"; then
        echo "Warning: $id is pre-staged - its cloud image may not be published upstream yet, in which case the download below will fail." >&2
    fi
done


echo "Using VMID_BASE=${VMID_BASE}, storage=${PROXMOX_STORAGE}, build='${BUILD_DISTROS}', selected='${SELECTED_DISTROS}', rebuild-templates=${REBUILD_TEMPLATES}, run-packer=${RUN_PACKER}, customize-cloudinit=${CUSTOMIZE_CLOUDINIT}, verify-checksums=${VERIFY_CHECKSUMS}"

# Verify a downloaded image against the checksum its distro publishes alongside it.
#
# The checksum file lists the *upstream* filename, which is not the name we save the image
# under locally, so matching is done on the basename taken from the download URL. Both
# published layouts are handled: the GNU coreutils one used by Debian and Ubuntu
# ("<hash>  name", or "<hash> *name" in binary mode) and the BSD tagged one used by Fedora
# ("SHA256 (name) = <hash>"). On mismatch the image is deleted so a bad download can never
# reach virt-customize or get imported into Proxmox storage.
verify_image_checksum() {
    local image="$1" download_url="$2" checksum_url="$3" algo="$4" label="$5"
    local remote_name="${download_url##*/}"
    local sumfile="$WORKING_DIR/checksums.tmp"
    local expected actual

    if ! command -v "${algo}sum" >/dev/null 2>&1; then
        echo "Error: ${algo}sum not found; cannot verify $label." >&2
        return 1
    fi

    echo "Verifying $label against $checksum_url"
    if ! curl -fsSL --retry 3 --retry-delay 2 -o "$sumfile" "$checksum_url"; then
        echo "Error: could not download the checksum file for $label from $checksum_url" >&2
        echo "       Pass --skip-checksum-verify to build without verification." >&2
        return 1
    fi

    expected="$(awk -v f="$remote_name" '
        # BSD tagged: SHA256 (name) = hash
        /^[A-Za-z0-9]+ \(/ { n = $2; gsub(/[()]/, "", n); if (n == f) { print $NF; exit } next }
        # GNU coreutils: hash  name   (binary mode prefixes the name with *)
        NF >= 2            { n = $2; sub(/^\*/, "", n); if (n == f) { print $1; exit } }
    ' "$sumfile" | tr '[:upper:]' '[:lower:]')"
    rm -f "$sumfile"

    if [ -z "$expected" ]; then
        echo "Error: $checksum_url lists no $algo checksum for $remote_name" >&2
        return 1
    fi

    actual="$("${algo}sum" "$image" | awk '{print $1}')"
    if [ "$expected" != "$actual" ]; then
        echo "Error: $algo checksum MISMATCH for $label" >&2
        echo "       expected: $expected" >&2
        echo "       actual:   $actual" >&2
        echo "       The download is corrupt or has been tampered with; discarding it." >&2
        rm -f "$image"
        return 1
    fi

    echo "Checksum OK ($algo)"
}

# --- VM state helpers -----------------------------------------------------------------

# Check if a VMID already exists
check_vmid_exists() {
    local vmid="$1"
    if qm status "$vmid" &>/dev/null; then
        return 0  # VMID exists
    else
        return 1  # VMID does not exist
    fi
}

# Tags every VM created by this run carries.
run_tags() {
    echo "${PACT_TAG};${PACT_TAG_RUN_PREFIX}${PACT_RUN_ID}"
}

# One tag per line for the VM at $1 (qm config prints them as "tags: a;b").
vm_tags() {
    qm config "$1" 2>/dev/null | sed -n 's/^tags: *//p' | head -1 | tr ';, ' '\n'
}

vm_has_tag() {
    vm_tags "$1" | grep -Fxq "$2"
}

# True when the VM at $1 was created by PACT (carries the "pact" tag). Names are never used
# to decide ownership, so a custom Packer template can name its VMs anything.
is_pact_vm() {
    vm_has_tag "$1" "$PACT_TAG"
}

# Run id recorded in the VM's tags (empty if none).
vm_run_id() {
    vm_tags "$1" | sed -n "s/^${PACT_TAG_RUN_PREFIX}//p" | head -1
}

vm_is_template() {
    qm config "$1" 2>/dev/null | grep -q '^template: 1'
}

# A VM with a "lock:" line is mid-operation (or was killed mid-operation).
vm_has_lock() {
    qm config "$1" 2>/dev/null | grep -q '^lock:'
}

# A finished template: converted to a template and not locked.
vm_is_finished() {
    vm_is_template "$1" && ! vm_has_lock "$1"
}

# Tags to put on a VM that is being finished: whatever tags VM $1 already has (a custom Packer
# template's own tags survive), without run tags unless it is a Packer intermediate (an
# intermediate keeps its run tag until the run that built it removes it), plus "pact" (and
# "pact-intermediate" when $2 is true), joined with ";". A finished template that users
# clone from therefore does not look like the leftover of a run.
final_tags() {
    local src="$1" inter="${2:-false}" keep_run=false
    [ "$inter" = true ] && keep_run=true
    {
        vm_tags "$src" | while IFS= read -r t; do
            case "$t" in
                "${PACT_TAG_RUN_PREFIX}"*) [ "$keep_run" = true ] && echo "$t" ;;
                "$PACT_TAG_INTERMEDIATE") ;;
                *) echo "$t" ;;
            esac
        done
        echo "$PACT_TAG"
        [ "$inter" = true ] && echo "$PACT_TAG_INTERMEDIATE"
    } | awk 'NF && !seen[$0]++' | paste -sd';'
}

# Existing tags of VM $1 plus "pact" and this run's tag (used on a temporary VM).
temp_tags() {
    { vm_tags "$1"; echo "$PACT_TAG"; echo "${PACT_TAG_RUN_PREFIX}${PACT_RUN_ID}"; } | awk 'NF && !seen[$0]++' | paste -sd';'
}

# VM/CT ids (space separated) whose config references a disk of base template $1 as a
# linked-clone parent. Looks at every node through the cluster file system; disks of
# linked clones on LVM-thin, ZFS and Ceph name their base volume (base-<vmid>-disk-N).
# Linked clones on plain file storage (qcow2 backing files) are not named in the config
# and are NOT detected.
linked_clones_of() {
    local vmid="$1" f id out=""
    for f in "$PACT_PVE_DIR"/nodes/*/qemu-server/*.conf "$PACT_PVE_DIR"/nodes/*/lxc/*.conf; do
        [ -f "$f" ] || continue
        id="$(basename "$f" .conf)"
        [ "$id" = "$vmid" ] && continue
        grep -Eq "base-${vmid}-disk-[0-9]+" "$f" && out="$out $id"
    done
    echo "${out# }"
}

# Fail with a clear message if the template at $1 has linked clones (it cannot be replaced
# while they exist).
check_no_linked_clones() {
    local vmid="$1" clones
    clones="$(linked_clones_of "$vmid")"
    [ -z "$clones" ] && return 0
    echo "Error: VMID $vmid cannot be replaced: it has linked clones (VMID $clones)." >&2
    echo "       Destroy them, or turn them into full clones (qm move-disk / full clone), then run again." >&2
    return 1
}

# VMID that was created by this run and is not yet a finished template. It is destroyed by
# discard_pending on any failure, and by the EXIT trap if the script is interrupted, so a
# failed build never leaves an orphan VM behind. Only ever set after our own successful
# `qm create`/`qm clone`, so a VM we did not create is never destroyed.
PENDING_VMID=""

discard_pending() {
    local vmid="$PENDING_VMID"
    PENDING_VMID=""
    [ -n "$vmid" ] || return 0
    if check_vmid_exists "$vmid"; then
        # Destroy first and log afterwards: if the output channel is gone, writing could kill
        # this handler before the VM is removed. The VM is ours alone (just created), so a
        # leftover lock and half-imported disks go with it.
        if qm destroy "$vmid" --skiplock 1 --purge 1 --destroy-unreferenced-disks 1 >/dev/null 2>&1; then
            echo "Removed unfinished VMID $vmid" >&2
        else
            echo "Warning: could not remove unfinished VMID $vmid; remove it with: qm unlock $vmid; qm destroy $vmid" >&2
        fi
    fi
}

# Replace the template at VMID $2 with the finished template at temporary VMID $1.
# $3 = name for the final template (empty: keep the temporary VM's name), $4 = "true" when
# the result is a Packer intermediate base. Proxmox cannot renumber a VM, so: destroy the old
# template, full-clone the temporary one to the final VMID, tag it, mark it as a template and
# remove the temporary VM. If the clone fails after the old template is gone, the finished
# replacement is kept at the temporary VMID (the next run completes the promotion).
promote_template() {
    local temp="$1" final="$2" name="${3:-}" intermediate="${4:-false}" tags
    local -a clone_args

    if [ "$temp" != "$(pact_temp_vmid "$final")" ]; then
        echo "Error: refusing to promote VMID $temp to $final (not its temporary VMID)." >&2
        return 1
    fi
    if ! check_vmid_exists "$temp"; then
        echo "Error: the replacement template at temporary VMID $temp does not exist." >&2
        return 1
    fi
    # No name given (Packer builds): keep the name the temporary template already has.
    if [ -z "$name" ]; then
        name="$(qm config "$temp" 2>/dev/null | sed -n 's/^name: //p' | head -1)"
        if ! [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
            echo "Error: cannot determine a valid name for the template at VMID $temp." >&2
            return 1
        fi
    fi
    tags="$(final_tags "$temp" "$intermediate")"

    if check_vmid_exists "$final"; then
        check_no_linked_clones "$final" || return 1
        echo "Replacing template at VMID $final"
        if ! qm destroy "$final"; then
            echo "Error: could not remove the existing VMID $final; it is unchanged and the replacement is kept at VMID $temp." >&2
            return 1
        fi
    fi

    # --full 1 always: a linked clone of the temporary template would die with it.
    clone_args=(clone "$temp" "$final" --name "$name" --full 1)
    PENDING_VMID="$final"
    if ! qm "${clone_args[@]}" || ! qm set "$final" --tags "$tags" || ! qm template "$final"; then
        discard_pending
        echo "Error: could not move the new template into VMID $final. The previous template there has" >&2
        echo "       already been removed, but the finished replacement is intact at VMID $temp." >&2
        echo "       Run again to complete the promotion, or by hand:" >&2
        echo "       qm clone $temp $final --name $name --full 1 && qm template $final && qm destroy $temp" >&2
        return 1
    fi
    PENDING_VMID=""

    if ! qm destroy "$temp"; then
        echo "Warning: could not remove temporary VMID $temp; remove it with: qm destroy $temp" >&2
    fi
    echo "Template $name is now at VMID $final"
}

# VMIDs whose interrupted promotion this run completed; the run treats them as done.
RESUMED_VMIDS=" "

# Make the temporary VMID for final VMID $1 usable. $2 = "base" or "packer" (what the
# template at $1 is); $3 = "resume" to finish an interrupted promotion, "discard" to
# only remove leftovers (this run's own leftovers included: the lock excludes other runs).
#   - free: nothing to do
#   - not tagged "pact", or (when resuming) tagged with this run's id: refused, never touched
#   - an unfinished build: removed
#   - a finished template is the only copy of a replacement whose promotion was interrupted
#     unless the final VMID holds a finished template (then it is a stale extra copy):
#       final missing                       -> resume the promotion ("discard": refuse)
#       final is a partial PACT VM, no lock -> remove the partial, resume ("discard": refuse)
#       anything else (locked, foreign)     -> refuse, printing the manual recovery commands
# The caller holds the host lock, so a PACT VM of another run cannot be live. Only
# temporary-range VMIDs are ever touched here.
reclaim_temp_slot() {
    local final="$1" kind="$2" mode="$3" temp rid intermediate=false
    temp="$(pact_temp_vmid "$final")"
    [ "$temp" -ge "$PACT_TEMP_VMID_OFFSET" ] || return 1
    check_vmid_exists "$temp" || return 0
    if ! is_pact_vm "$temp"; then
        echo "Error: temporary VMID $temp is in use by a VM that PACT did not create (no '$PACT_TAG' tag); refusing to touch it." >&2
        echo "       Temporary VMIDs are 900000000 + the final VMID. If it is a leftover of a custom Packer build, remove it with: qm destroy $temp" >&2
        return 1
    fi
    rid="$(vm_run_id "$temp")"
    if [ "$mode" = resume ] && [ -n "$rid" ] && [ "$rid" = "$PACT_RUN_ID" ]; then
        echo "Error: temporary VMID $temp belongs to this run; refusing to reclaim it." >&2
        return 1
    fi
    if vm_is_template "$temp"; then
        local recover="qm destroy $final --skiplock 1; qm clone $temp $final --name <name> --full 1 && qm template $final && qm destroy $temp"
        if check_vmid_exists "$final" && vm_is_finished "$final"; then
            echo "Removing stale copy at temporary VMID $temp (VMID $final holds a finished template)."
        elif ! check_vmid_exists "$final" || { is_pact_vm "$final" && ! vm_has_lock "$final" && ! vm_is_template "$final"; }; then
            if [ "$mode" != resume ]; then
                echo "Error: temporary VMID $temp is the only finished copy of the template for VMID $final; not discarding it." >&2
                return 1
            fi
            if check_vmid_exists "$final"; then
                echo "VMID $final is a partial leftover of an interrupted promotion; removing it."
                qm destroy "$final" || { echo "Error: could not remove partial VMID $final. The finished copy is intact at $temp. By hand: $recover" >&2; return 1; }
            fi
            [ "$kind" = base ] && vm_has_tag "$temp" "$PACT_TAG_INTERMEDIATE" && intermediate=true
            echo "VMID $final is missing but a finished replacement exists at $temp (interrupted run); completing the promotion."
            promote_template "$temp" "$final" "" "$intermediate" || return 1
            RESUMED_VMIDS="${RESUMED_VMIDS}${final} "
            return 0
        else
            echo "Error: VMID $final is locked or not a PACT leftover, and $temp holds the only finished copy of its replacement." >&2
            echo "       Nothing was changed. To finish by hand: $recover" >&2
            echo "       (if $final is locked by an interrupted clone: qm unlock $final first)" >&2
            return 1
        fi
    else
        echo "Removing leftover temporary VMID $temp from an earlier run."
    fi
    qm destroy "$temp" --skiplock 1 && return 0
    echo "Error: could not remove leftover temporary VMID $temp." >&2
    return 1
}

# Create the VM at $1 and turn it into a finished template. Every qm step is checked; the
# caller destroys the VM via discard_pending when this returns non-zero.
build_vm() {
    local vmid="$1" name="$2" image="$3" storage="$4" in_place="${5:-false}" tags
    tags="$(run_tags)"
    [ "$RUN_PACKER" = true ] && tags="${tags};${PACT_TAG_INTERMEDIATE}"

    if ! qm create "$vmid" --name "$name" --ostype l26 --tags "$tags"; then
        echo "Error: qm create failed for VMID $vmid" >&2
        return 1
    fi
    PENDING_VMID="$vmid"

    qm set "$vmid" --net0 virtio,bridge=vmbr0 \
        || { echo "Error: failed to configure networking on VMID $vmid" >&2; return 1; }
    qm set "$vmid" --serial0 socket --vga serial0 \
        || { echo "Error: failed to configure the serial console on VMID $vmid" >&2; return 1; }
    qm set "$vmid" --memory 1024 --cores 4 --cpu host \
        || { echo "Error: failed to configure CPU/memory on VMID $vmid" >&2; return 1; }
    # Import the downloaded disk. Uses the same absolute $image path the download wrote to,
    # so it works regardless of the SSH user's home directory.
    qm set "$vmid" --scsi0 "${storage}:0,import-from=${image},discard=on" \
        || { echo "Error: failed to import the disk for $name (VMID $vmid)" >&2; return 1; }
    qm set "$vmid" --boot order=scsi0 --scsihw virtio-scsi-single \
        || { echo "Error: failed to configure boot on VMID $vmid" >&2; return 1; }
    qm set "$vmid" --agent enabled=1,fstrim_cloned_disks=1 \
        || { echo "Error: failed to enable the guest agent on VMID $vmid" >&2; return 1; }
    qm set "$vmid" --ide3 "${storage}:cloudinit" \
        || { echo "Error: failed to add the Cloud-Init drive to VMID $vmid" >&2; return 1; }

    # Optional Cloud-Init defaults (username/password/SSH key) baked into the template so
    # every VM cloned from it picks them up unless overridden in the Proxmox UI at clone time.
    # build.sh sends the password already hashed; Proxmox keeps a value that is already a
    # crypt hash as it is and hashes anything else itself.
    if [ "$CUSTOMIZE_CLOUDINIT" = true ]; then
        if [ -n "$CLOUDINIT_USER" ]; then
            qm set "$vmid" --ciuser "$CLOUDINIT_USER" \
                || { echo "Error: failed to set the Cloud-Init user on VMID $vmid" >&2; return 1; }
        fi
        if [ -n "$CLOUDINIT_PASSWORD" ]; then
            qm set "$vmid" --cipassword "$CLOUDINIT_PASSWORD" \
                || { echo "Error: failed to set the Cloud-Init password on VMID $vmid" >&2; return 1; }
        fi
        if [ -n "$CLOUDINIT_SSHKEYS_FILE" ]; then
            qm set "$vmid" --sshkeys "$CLOUDINIT_SSHKEYS_FILE" \
                || { echo "Error: failed to set the Cloud-Init SSH keys on VMID $vmid" >&2; return 1; }
        fi
    fi

    qm disk resize "$vmid" scsi0 8G \
        || { echo "Error: failed to resize the disk of VMID $vmid" >&2; return 1; }
    # Built in place at its final VMID: from here on it is a finished template, so it keeps
    # no run tag (except a Packer intermediate, which keeps it until its run removes it).
    if [ "$in_place" = true ]; then
        qm set "$vmid" --tags "$(final_tags "$vmid" "$RUN_PACKER")" \
            || { echo "Error: failed to tag VMID $vmid" >&2; return 1; }
    fi
    qm template "$vmid" \
        || { echo "Error: failed to convert VMID $vmid to a template" >&2; return 1; }
    PENDING_VMID=""
}

# Create and configure a VM template
create_template() {
    local vmid="$1"
    local template_name="$2"
    local filename="$3"
    local download_url="$4"
    local proxmox_storage="$5"
    local checksum_url="$6"
    local checksum_algo="$7"
    local image="$WORKING_DIR/$filename"
    local temp
    temp="$(pact_temp_vmid "$vmid")"

    echo "Downloading the image from $download_url"
    # -f fails (non-zero) on an HTTP error page instead of saving it as the disk image;
    # --retry rides out transient mirror hiccups.
    if ! curl -fSL --retry 3 --retry-delay 2 -o "$image" "$download_url"; then
        echo "Error: failed to download image for $template_name from $download_url" >&2
        return 1
    fi

    # Verify before virt-customize touches the image (which would change its hash).
    if [ "$VERIFY_CHECKSUMS" = true ]; then
        if [ -z "$checksum_url" ]; then
            echo "Error: no checksum URL defined for $template_name." >&2
            echo "       Pass --skip-checksum-verify to build without verification." >&2
            return 1
        fi
        if ! verify_image_checksum "$image" "$download_url" "$checksum_url" "$checksum_algo" "$template_name"; then
            return 1
        fi
    else
        echo "WARNING: skipping checksum verification for $template_name (--skip-checksum-verify)." >&2
    fi

    echo "Installing qemu-guest-agent into the image"
    if ! virt-customize -a "$image" --install qemu-guest-agent,bash-completion > /dev/null; then
        echo "Error: virt-customize failed for $template_name" >&2
        return 1
    fi

    # Replacing an existing template (only reachable when manage_vmid_lifecycle allowed it):
    # build the new one at the temporary VMID so the old one stays intact until the end.
    if check_vmid_exists "$vmid"; then
        echo "Building replacement for $template_name at temporary VMID $temp (existing VMID $vmid stays until it is complete)"
        build_vm "$temp" "$template_name" "$image" "$proxmox_storage" || { discard_pending; return 1; }
        promote_template "$temp" "$vmid" "$template_name" "$RUN_PACKER" || return 1
    else
        echo "Creating template $template_name (VMID: $vmid)"
        build_vm "$vmid" "$template_name" "$image" "$proxmox_storage" true || { discard_pending; return 1; }
    fi
}

# Decide whether the template at $1 (and, with Packer, $1+100) may be built. Without
# --rebuild-templates an existing VMID is an error (nothing is changed). With it, the
# existing VMs are left in place here: create_template replaces them only after the
# replacement is complete. Returning 0 with an existing VM at $1 therefore means it will
# be replaced.
manage_vmid_lifecycle() {
    local vmid="$1" rid

    # Recovered from an interrupted promotion earlier in this run: nothing left to do.
    [[ "$RESUMED_VMIDS" == *" $vmid "* ]] && return 0

    if [ "$REBUILD_TEMPLATES" = true ]; then
        return 0
    fi

    if check_vmid_exists "$vmid"; then
        # With Packer, a base carrying the intermediate tag from another run is a leftover
        # of an interrupted run (it is removed once Packer succeeds); replace it rather than
        # blocking the next run. Any other VM is never replaced without --rebuild-templates.
        rid="$(vm_run_id "$vmid")"
        if [ "$RUN_PACKER" = true ] && is_pact_vm "$vmid" && vm_has_tag "$vmid" "$PACT_TAG_INTERMEDIATE" && [ "$rid" != "$PACT_RUN_ID" ]; then
            echo "VMID $vmid is a leftover intermediate template from an interrupted run; replacing it."
        else
            echo "Error: VMID $vmid is already in use. Use --rebuild-templates to replace it, or choose a different VMID_BASE." >&2
            return 1
        fi
    fi
    # Check packer VMID only if packer is enabled
    if [ "$RUN_PACKER" = true ] && [[ "$RESUMED_VMIDS" != *" $((vmid + 100)) "* ]]; then
        if check_vmid_exists "$((vmid + 100))"; then
            echo "Error: Packer VMID $((vmid + 100)) is already in use. Use --rebuild-templates to replace it, or choose a different VMID_BASE." >&2
            return 1
        fi
    fi
    return 0
}

# Everything that can be checked before the first download, for every selected distro:
# temporary VMIDs are free or reclaimable (finishing an interrupted promotion if needed),
# existing VMIDs may be replaced, and templates about to be replaced have no linked clones.
preflight_all() {
    local distro_config distro_id distro_name offset vmid
    for distro_config in "${DISTRO_METADATA[@]}"; do
        IFS='|' read -r distro_id distro_name offset _ <<< "$distro_config"
        [[ " $SELECTED_DISTROS " == *" $distro_id "* ]] || continue
        vmid=$((VMID_BASE + offset))
        reclaim_temp_slot "$vmid" base resume || return 1
        if [ "$RUN_PACKER" = true ]; then
            reclaim_temp_slot "$((vmid + 100))" packer resume || return 1
        fi
    done
    for distro_config in "${DISTRO_METADATA[@]}"; do
        IFS='|' read -r distro_id distro_name offset _ <<< "$distro_config"
        [[ " $SELECTED_DISTROS " == *" $distro_id "* ]] || continue
        vmid=$((VMID_BASE + offset))
        manage_vmid_lifecycle "$vmid" || return 1
        if check_vmid_exists "$vmid"; then
            check_no_linked_clones "$vmid" || return 1
        fi
        if [ "$RUN_PACKER" = true ] && check_vmid_exists "$((vmid + 100))"; then
            check_no_linked_clones "$((vmid + 100))" || return 1
        fi
    done
}

# Private working directory for downloaded images, created fresh for every run with
# mktemp so concurrent runs (and other tools) never share it, and so we never touch a
# directory we did not create. Absolute path so `qm ... import-from` resolves correctly no
# matter which user/home the script runs from. Cloud images are several GB, so it lives
# next to this script by default (build.sh puts the script in its own per-run directory
# under the login directory) rather than in a possibly small /tmp; set PACT_WORK_BASE to
# use another location with enough free space.
WORK_BASE="${PACT_WORK_BASE:-$SCRIPT_DIR}"
if ! WORKING_DIR="$(mktemp -d "$WORK_BASE/pact_images.XXXXXX")"; then
    echo "Error: could not create a working directory under $WORK_BASE (set PACT_WORK_BASE to a writable path with free space)." >&2
    exit 1
fi
# The downloaded cloud images are imported into Proxmox storage during template creation,
# so remove them (and the working dir) when we exit - on success or failure. Only the
# directory created above is ever removed. A VM still pending at exit (interrupted run) is
# destroyed too, so an interrupt cannot leave a half-built VM behind. (A signal is handled
# once the qm command that is running at that moment returns.)
cleanup_on_exit() {
    discard_pending
    rm -rf "$WORKING_DIR"
}
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
# Never die from a write to a closed output channel (a vanished ssh client): the exit handler
# above must still get to remove the VM that is being built.
trap '' PIPE

# `qm set --sshkeys` reads its keys from a file (one OpenSSH public key per line), so write
# the resolved key content out once and reuse the same file for every selected distro.
CLOUDINIT_SSHKEYS_FILE=""
if [ "$CUSTOMIZE_CLOUDINIT" = true ] && [ -n "$CLOUDINIT_SSH_KEYS" ]; then
    CLOUDINIT_SSHKEYS_FILE="$WORKING_DIR/cloudinit_authorized_keys"
    printf '%s\n' "$CLOUDINIT_SSH_KEYS" > "$CLOUDINIT_SSHKEYS_FILE"
fi

# Host-level lock: VMIDs are a host-wide resource, so two runs (even from different
# working directories or users) must not create/destroy templates at the same time. A
# second run waits for the first to finish (up to PACT_LOCK_TIMEOUT seconds, default 3600)
# and then fails with a clear message. When build.sh drives this script it holds the lock
# itself for its whole run (build and Packer phases) and sets PACT_LOCK_HELD=1, so this
# script does not take it again.
if [ -z "${PACT_LOCK_HELD:-}" ]; then
    if ! LOCK_FILE="$(pact_lock_file)"; then
        echo "Error: no writable directory for the run lock (tried /run/lock, /var/lock, TMPDIR)." >&2
        exit 1
    fi
    if ! exec 9>>"$LOCK_FILE"; then
        echo "Error: cannot open lock file $LOCK_FILE" >&2
        exit 1
    fi
    if ! flock -n 9; then
        echo "Another PACT template build is running on this host; waiting for it to finish..."
        if ! flock -w "${PACT_LOCK_TIMEOUT:-3600}" 9; then
            echo "Error: timed out waiting for the other PACT run to finish (lock: $LOCK_FILE)." >&2
            exit 1
        fi
    fi
fi

# --- Internal modes used by build.sh around the Packer phase ---------------------------

# Remove the temporary VM for final VMID $DISCARD_TEMP if a PACT temporary VM is there
# (leftover of an interrupted or failed Packer build); a no-op when it does not exist.
if [ -n "$DISCARD_TEMP" ]; then
    reclaim_temp_slot "$DISCARD_TEMP" packer discard || exit 1
    exit 0
fi

# Remove the Packer intermediate base at VMID $DESTROY_INTERMEDIATE once its Packer template
# is in place. Only a VM that carries the pact and pact-intermediate tags AND this run's
# run tag is removed; anything else is left alone.
if [ -n "$DESTROY_INTERMEDIATE" ]; then
    check_vmid_exists "$DESTROY_INTERMEDIATE" || exit 0
    if is_pact_vm "$DESTROY_INTERMEDIATE" && vm_has_tag "$DESTROY_INTERMEDIATE" "$PACT_TAG_INTERMEDIATE" \
            && [ "$(vm_run_id "$DESTROY_INTERMEDIATE")" = "$PACT_RUN_ID" ]; then
        qm destroy "$DESTROY_INTERMEDIATE" || exit 1
        exit 0
    fi
    echo "Error: VMID $DESTROY_INTERMEDIATE is not an intermediate template of this run; not removing it." >&2
    exit 1
fi

# Move a finished Packer template from its temporary VMID into place. The temporary VM is
# tagged first (a custom Packer template may not have done it), so a promotion that is
# interrupted can be recognised and resumed by the next run.
if [ -n "$PROMOTE_FROM" ] || [ -n "$PROMOTE_TO" ]; then
    if [ -z "$PROMOTE_FROM" ] || [ -z "$PROMOTE_TO" ]; then
        echo "Error: --promote-from and --promote-to must be given together." >&2
        exit 1
    fi
    if [ "$PROMOTE_FROM" != "$(pact_temp_vmid "$PROMOTE_TO")" ]; then
        echo "Error: refusing to promote VMID $PROMOTE_FROM to $PROMOTE_TO (not its temporary VMID)." >&2
        exit 1
    fi
    if check_vmid_exists "$PROMOTE_FROM" && ! qm set "$PROMOTE_FROM" --tags "$(temp_tags "$PROMOTE_FROM")"; then
        echo "Error: could not tag the Packer template at VMID $PROMOTE_FROM." >&2
        exit 1
    fi
    promote_template "$PROMOTE_FROM" "$PROMOTE_TO" "$PROMOTE_NAME" false || exit 1
    exit 0
fi

# --- Build mode ------------------------------------------------------------------------

# Everything that can fail cheaply is checked before the first download.
preflight_all || exit 1

# virt-customize (libguestfs-tools) is needed to install the guest agent into the image.
# Only install it when it is missing, and stop with a clear message if that fails.
if ! command -v virt-customize >/dev/null 2>&1; then
    echo "virt-customize not found; installing libguestfs-tools ..."
    if ! command -v apt-get >/dev/null 2>&1; then
        echo "Error: virt-customize is missing and apt-get is not available; install libguestfs-tools manually." >&2
        exit 1
    fi
    if ! _apt_out="$(apt-get install -y libguestfs-tools 2>&1)"; then
        echo "$_apt_out" >&2
        echo "Error: failed to install libguestfs-tools (are you root?). Install it manually and re-run." >&2
        exit 1
    fi
    if ! command -v virt-customize >/dev/null 2>&1; then
        echo "Error: libguestfs-tools was installed but virt-customize is still not on PATH." >&2
        exit 1
    fi
fi

# Process all selected distros
for distro_config in "${DISTRO_METADATA[@]}"; do
    IFS='|' read -r distro_id distro_name offset filename url checksum_url checksum_algo <<< "$distro_config"

    # Check if this distro was selected for building
    if [[ " $SELECTED_DISTROS " != *" $distro_id "* ]]; then
        continue
    fi

    vmid=$((VMID_BASE + offset))
    template_name="Template-${distro_name}"

    if [[ "$RESUMED_VMIDS" == *" $vmid "* ]]; then
        echo "Template for VMID $vmid was recovered from an interrupted run; nothing to build for ${distro_name}."
        continue
    fi

    # Build the template (existing VMs are only replaced after the new one is built)
    echo "Creating base ${distro_name} Template"
    if ! create_template "$vmid" "$template_name" "$filename" "$url" "$PROXMOX_STORAGE" "$checksum_url" "$checksum_algo"; then
        echo "Error: failed to build ${distro_name} template (VMID $vmid). Aborting." >&2
        exit 1
    fi
done
