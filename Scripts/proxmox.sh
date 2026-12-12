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
#   --cloudinit-password=PASS  Cloud-Init default password (stored in plaintext by Proxmox; SSH keys are safer)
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
#   for 802; final VMIDs must stay below 100000000, which VMID_BASE <= 99999000 ensures),
#   checking the exit code of every qm step. If any step fails, only the temporary VM is
#   destroyed and the existing template is left untouched. On success the old template is
#   destroyed and the temporary one is full-cloned to the final VMID (Proxmox cannot
#   renumber a VM in place), marked as a template, and the temporary VM is removed.
#   The one remaining failure window is that last swap: if the clone fails after the old
#   template was removed, the finished replacement is kept at the temporary VMID and the
#   error message says how to finish by hand. A VMID with no existing VM is built in place
#   and removed again if any step fails, so a failed build never leaves an orphan VM.
#   With --run-packer the base template is an intermediate (its description contains
#   "pact-intermediate"); one left behind by an interrupted run is replaced automatically
#   on the next run instead of blocking it.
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
    --cloudinit-password=PASS  Cloud-Init default password (plaintext in the VM config; SSH keys are safer).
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
PROMOTE_DESCRIPTION=""
DISCARD_TEMP=""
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
        --promote-description=*) PROMOTE_DESCRIPTION="${arg#*=}" ;;
        --discard-temp=*) DISCARD_TEMP="${arg#*=}" ;;
        --help) print_usage; exit 0 ;;
        *) echo "Unknown option: $arg"; print_usage; exit 1 ;;
    esac
done

# Strict input checks: these values end up in qm commands, so reject anything unexpected
# up front. (build.sh validates the same patterns before it ever reaches this script.)
PACT_TEMP_VMID_OFFSET=900000000   # temporary VMID = this + the final VMID
PACT_VMID_MIN=100
PACT_VMID_BASE_MAX=99999000       # keeps every final VMID (base + 100 + offset) below 100000000
PACT_INTERMEDIATE_MARK="pact-intermediate"

if ! [[ "$VMID_BASE" =~ ^[1-9][0-9]*$ ]] || [ "${#VMID_BASE}" -gt 8 ] \
        || [ "$VMID_BASE" -lt "$PACT_VMID_MIN" ] || [ "$VMID_BASE" -gt "$PACT_VMID_BASE_MAX" ]; then
    echo "Error: VMID base must be an integer between $PACT_VMID_MIN and $PACT_VMID_BASE_MAX (got '$VMID_BASE')." >&2
    exit 1
fi
if ! [[ "$PROXMOX_STORAGE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
    echo "Error: invalid storage name '$PROXMOX_STORAGE' (letters, digits, '.', '_' and '-' only)." >&2
    exit 1
fi
if [ -n "$CLOUDINIT_USER" ] && ! [[ "$CLOUDINIT_USER" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}$ ]]; then
    echo "Error: invalid Cloud-Init user name '$CLOUDINIT_USER'." >&2
    exit 1
fi
for _v in "$PROMOTE_FROM" "$PROMOTE_TO" "$DISCARD_TEMP"; do
    if [ -n "$_v" ] && ! [[ "$_v" =~ ^[1-9][0-9]{2,8}$ ]]; then
        echo "Error: invalid VMID '$_v'." >&2
        exit 1
    fi
done
if ! [[ "$PROMOTE_NAME" =~ ^[A-Za-z0-9._-]*$ ]] || ! [[ "$PROMOTE_DESCRIPTION" =~ ^[A-Za-z0-9\ ._:,\(\)-]*$ ]]; then
    echo "Error: invalid template name or description." >&2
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
    echo "Warning: Cloud-Init default password will be stored in PLAINTEXT in each VM's Proxmox config (qm config <vmid>). Prefer SSH keys where possible." >&2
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

# --- Temporary VMIDs and VM state helpers ---------------------------------------------

# The temporary VMID used while (re)building the template that belongs at VMID $1.
temp_vmid_for() {
    echo $(($1 + PACT_TEMP_VMID_OFFSET))
}

# Check if a VMID already exists
check_vmid_exists() {
    local vmid="$1"
    if qm status "$vmid" &>/dev/null; then
        return 0  # VMID exists
    else
        return 1  # VMID does not exist
    fi
}

# True when the VM at $1 is recognisably one PACT created as a temporary build VM: it sits
# in the reserved temporary range and is named pact-tmp-<vmid> (base builds) or PACT-<distro>
# (Packer builds). Anything else in that range is somebody else's VM and is never touched.
is_pact_temp_vm() {
    local vmid="$1" cfg
    [ "$vmid" -ge "$PACT_TEMP_VMID_OFFSET" ] || return 1
    cfg="$(qm config "$vmid" 2>/dev/null)" || return 1
    grep -Eq '^name: (pact-tmp-|PACT-)' <<< "$cfg"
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
        echo "Removing unfinished VMID $vmid ..." >&2
        qm destroy "$vmid" >&2 || echo "Warning: could not remove unfinished VMID $vmid; remove it with: qm destroy $vmid" >&2
    fi
}

# Make sure the temporary VMID for final VMID $1 is free, removing a leftover PACT temporary
# VM from an interrupted run. Fails if something that is not ours occupies it.
reclaim_temp_slot() {
    local temp
    temp="$(temp_vmid_for "$1")"
    check_vmid_exists "$temp" || return 0
    if is_pact_temp_vm "$temp"; then
        echo "Removing leftover temporary VMID $temp from an interrupted run."
        qm destroy "$temp" && return 0
        echo "Error: could not remove leftover temporary VMID $temp." >&2
        return 1
    fi
    echo "Error: temporary VMID $temp is in use by a VM that PACT did not create; refusing to touch it." >&2
    echo "       Temporary VMIDs are 900000000 + the final VMID; free it or choose another VMID_BASE." >&2
    return 1
}

# Replace the template at VMID $2 with the finished template at temporary VMID $1.
# $3 = name for the final template (empty: keep the temporary VM's name), $4 = optional
# description. Proxmox cannot renumber a
# VM, so: destroy the old template, full-clone the temporary one to the final VMID, mark it
# as a template and remove the temporary VM. If the clone fails after the old template is
# gone, the finished replacement is kept at the temporary VMID and the message says how to
# finish by hand.
promote_template() {
    local temp="$1" final="$2" name="$3" description="${4:-}"
    local -a clone_args

    if [ "$temp" != "$(temp_vmid_for "$final")" ]; then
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

    if check_vmid_exists "$final"; then
        echo "Replacing template at VMID $final"
        if ! qm destroy "$final"; then
            echo "Error: could not remove the existing VMID $final; it is unchanged and the replacement is kept at VMID $temp." >&2
            return 1
        fi
    fi

    clone_args=(clone "$temp" "$final" --name "$name" --full 1)
    [ -n "$description" ] && clone_args+=(--description "$description")
    PENDING_VMID="$final"
    if ! qm "${clone_args[@]}" || ! qm template "$final"; then
        discard_pending
        echo "Error: could not move the new template into VMID $final. The previous template there has" >&2
        echo "       already been removed, but the finished replacement is intact at VMID $temp." >&2
        echo "       To finish by hand: qm clone $temp $final --name $name --full 1 && qm template $final && qm destroy $temp" >&2
        return 1
    fi
    PENDING_VMID=""

    if ! qm destroy "$temp"; then
        echo "Warning: could not remove temporary VMID $temp; remove it with: qm destroy $temp" >&2
    fi
    echo "Template $name is now at VMID $final"
}

# Create the VM at $1 and turn it into a finished template. Every qm step is checked; the
# caller destroys the VM via discard_pending when this returns non-zero.
build_vm() {
    local vmid="$1" name="$2" image="$3" storage="$4" description="$5"

    if ! qm create "$vmid" --name "$name" --ostype l26; then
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
    if [ -n "$description" ]; then
        qm set "$vmid" --description "$description" \
            || { echo "Error: failed to set the description on VMID $vmid" >&2; return 1; }
    fi

    # Optional Cloud-Init defaults (username/password/SSH key) baked into the template so
    # every VM cloned from it picks them up unless overridden in the Proxmox UI at clone time.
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
    local description="" target="$vmid" temp

    # With Packer, the base template is only an intermediate: mark it so an interrupted run's
    # leftover can be recognised and replaced by the next run (see manage_vmid_lifecycle).
    if [ "$RUN_PACKER" = true ]; then
        description="PACT intermediate base template (${PACT_INTERMEDIATE_MARK}), removed after Packer customization"
    fi

    temp="$(temp_vmid_for "$vmid")"
    reclaim_temp_slot "$vmid" || return 1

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
        target="$temp"
        echo "Building replacement for $template_name at temporary VMID $temp (existing VMID $vmid stays until it is complete)"
        build_vm "$target" "pact-tmp-${vmid}" "$image" "$proxmox_storage" "$description" || { discard_pending; return 1; }
        promote_template "$target" "$vmid" "$template_name" "$description" || return 1
    else
        echo "Creating template $template_name (VMID: $vmid)"
        build_vm "$vmid" "$template_name" "$image" "$proxmox_storage" "$description" || { discard_pending; return 1; }
    fi
}

# Decide whether the template at $1 (and, with Packer, $1+100) may be built. Without
# --rebuild-templates an existing VMID is an error (nothing is changed). With it, the
# existing VMs are left in place here: create_template replaces them only after the
# replacement is complete. Returning 0 with an existing VM at $1 therefore means it will be
# replaced.
manage_vmid_lifecycle() {
    local vmid="$1" cfg

    if [ "$REBUILD_TEMPLATES" = true ]; then
        return 0
    fi

    if check_vmid_exists "$vmid"; then
        # With Packer, a base template carrying the intermediate mark is a leftover of an
        # interrupted run (it is removed once Packer succeeds); replace it rather than
        # blocking the next run. Any other VM is never replaced without --rebuild-templates.
        cfg="$(qm config "$vmid" 2>/dev/null)"
        if [ "$RUN_PACKER" = true ] && grep -q "$PACT_INTERMEDIATE_MARK" <<< "$cfg"; then
            echo "VMID $vmid is a leftover intermediate template from an interrupted run; replacing it."
        else
            echo "Error: VMID $vmid is already in use. Use --rebuild-templates to replace it, or choose a different VMID_BASE." >&2
            return 1
        fi
    fi
    # Check packer VMID only if packer is enabled
    if [ "$RUN_PACKER" = true ]; then
        if check_vmid_exists "$((vmid + 100))"; then
            echo "Error: Packer VMID $((vmid + 100)) is already in use. Use --rebuild-templates to replace it, or choose a different VMID_BASE." >&2
            return 1
        fi
    fi
    return 0
}

# Private working directory for downloaded images, created fresh for every run with
# mktemp so concurrent runs (and other tools) never share it, and so we never touch a
# directory we did not create. Absolute path so `qm ... import-from` resolves correctly no
# matter which user/home the script runs from. Cloud images are several GB, so it lives
# next to this script by default (build.sh puts the script in its own per-run directory
# under the login directory) rather than in a possibly small /tmp; set PACT_WORK_BASE to
# use another location with enough free space.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_BASE="${PACT_WORK_BASE:-$SCRIPT_DIR}"
if ! WORKING_DIR="$(mktemp -d "$WORK_BASE/pact_images.XXXXXX")"; then
    echo "Error: could not create a working directory under $WORK_BASE (set PACT_WORK_BASE to a writable path with free space)." >&2
    exit 1
fi
# The downloaded cloud images are imported into Proxmox storage during template creation,
# so remove them (and the working dir) when we exit - on success or failure. Only the
# directory created above is ever removed. A VM still pending at exit (interrupted run) is
# destroyed too, so an interrupt cannot leave a half-built VM behind.
cleanup_on_exit() {
    discard_pending
    rm -rf "$WORKING_DIR"
}
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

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
# and then fails with a clear message; waiting is friendlier than failing at once because
# a queued run (e.g. a scheduled rebuild) just proceeds when the host is free.
# PACT_LOCK_FILE overrides the lock file location (used by the tests).
LOCK_FILE="${PACT_LOCK_FILE:-}"
if [ -z "$LOCK_FILE" ]; then
    for _lockdir in /run/lock /var/lock "${TMPDIR:-/tmp}"; do
        if [ -d "$_lockdir" ] && [ -w "$_lockdir" ]; then
            LOCK_FILE="$_lockdir/pact-proxmox.lock"
            break
        fi
    done
fi
if [ -z "$LOCK_FILE" ]; then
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

# --- Internal modes used by build.sh around the Packer phase ---------------------------

# Remove the temporary VM for final VMID $DISCARD_TEMP if a PACT temporary VM is there
# (leftover of an interrupted or failed Packer build); a no-op when it does not exist.
if [ -n "$DISCARD_TEMP" ]; then
    reclaim_temp_slot "$DISCARD_TEMP" || exit 1
    exit 0
fi

# Move a finished Packer template from its temporary VMID into place.
if [ -n "$PROMOTE_FROM" ] || [ -n "$PROMOTE_TO" ]; then
    if [ -z "$PROMOTE_FROM" ] || [ -z "$PROMOTE_TO" ]; then
        echo "Error: --promote-from and --promote-to must be given together." >&2
        exit 1
    fi
    promote_template "$PROMOTE_FROM" "$PROMOTE_TO" "$PROMOTE_NAME" "$PROMOTE_DESCRIPTION" || exit 1
    exit 0
fi

# --- Build mode ------------------------------------------------------------------------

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

    # Handle VMID lifecycle (validate; existing VMs are only replaced after the new one is built)
    if ! manage_vmid_lifecycle "$vmid"; then
        exit 1
    fi

    # Build the template
    echo "Creating base ${distro_name} Template"
    if ! create_template "$vmid" "$template_name" "$filename" "$url" "$PROXMOX_STORAGE" "$checksum_url" "$checksum_algo"; then
        echo "Error: failed to build ${distro_name} template (VMID $vmid). Aborting." >&2
        exit 1
    fi
done
