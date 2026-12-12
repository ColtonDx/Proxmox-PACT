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
#   --rebuild-templates            Delete existing VMs before building (destructive)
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
    --rebuild-templates     Delete existing VMs at target VMIDs before building (destructive).
                      Without this flag, existing VMs are preserved.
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
        --help) print_usage; exit 0 ;;
        *) echo "Unknown option: $arg"; print_usage; exit 1 ;;
    esac
done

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

    echo "Creating template $template_name (VMID: $vmid)"
    qm create "$vmid" --name "$template_name" --ostype l26 || return 1
    qm set "$vmid" --net0 virtio,bridge=vmbr0
    qm set "$vmid" --serial0 socket --vga serial0
    qm set "$vmid" --memory 1024 --cores 4 --cpu host
    # Import the downloaded disk. Uses the same absolute $image path the download wrote to,
    # so it works regardless of the SSH user's home directory.
    if ! qm set "$vmid" --scsi0 "${proxmox_storage}:0,import-from=${image},discard=on"; then
        echo "Error: failed to import disk for $template_name (VMID $vmid)" >&2
        return 1
    fi
    qm set "$vmid" --boot order=scsi0 --scsihw virtio-scsi-single
    qm set "$vmid" --agent enabled=1,fstrim_cloned_disks=1
    qm set "$vmid" --ide3 "${proxmox_storage}:cloudinit"

    # Optional Cloud-Init defaults (username/password/SSH key) baked into the template so
    # every VM cloned from it picks them up unless overridden in the Proxmox UI at clone time.
    if [ "$CUSTOMIZE_CLOUDINIT" = true ]; then
        [ -n "$CLOUDINIT_USER" ] && qm set "$vmid" --ciuser "$CLOUDINIT_USER"
        [ -n "$CLOUDINIT_PASSWORD" ] && qm set "$vmid" --cipassword "$CLOUDINIT_PASSWORD"
        [ -n "$CLOUDINIT_SSHKEYS_FILE" ] && qm set "$vmid" --sshkeys "$CLOUDINIT_SSHKEYS_FILE"
    fi

    qm disk resize "$vmid" scsi0 8G
    qm template "$vmid"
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

# Handle template rebuild/destruction (base + customization VMIDs)
manage_vmid_lifecycle() {
    local vmid="$1"

    if [ "$REBUILD_TEMPLATES" = true ]; then
        qm destroy "$vmid" 2>/dev/null
        # Only destroy packer VMID if packer is enabled
        if [ "$RUN_PACKER" = true ]; then
            qm destroy "$((vmid + 100))" 2>/dev/null
        fi
    else
        # Check base VMID
        if check_vmid_exists "$vmid"; then
            echo "Error: VMID $vmid is already in use. Use --rebuild-templates to replace it, or choose a different VMID_BASE." >&2
            return 1
        fi
        # Check packer VMID only if packer is enabled
        if [ "$RUN_PACKER" = true ]; then
            if check_vmid_exists "$((vmid + 100))"; then
                echo "Error: Packer VMID $((vmid + 100)) is already in use. Use --rebuild-templates to replace it, or choose a different VMID_BASE." >&2
                return 1
            fi
        fi
    fi
    return 0
}

apt-get install libguestfs-tools -y > /dev/null 2>&1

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
# directory created above is ever removed.
trap 'rm -rf "$WORKING_DIR"' EXIT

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
LOCK_FILE=""
for _lockdir in /run/lock /var/lock "${TMPDIR:-/tmp}"; do
    if [ -d "$_lockdir" ] && [ -w "$_lockdir" ]; then
        LOCK_FILE="$_lockdir/pact-proxmox.lock"
        break
    fi
done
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

# Process all selected distros
for distro_config in "${DISTRO_METADATA[@]}"; do
    IFS='|' read -r distro_id distro_name offset filename url checksum_url checksum_algo <<< "$distro_config"
    
    # Check if this distro was selected for building
    if [[ " $SELECTED_DISTROS " != *" $distro_id "* ]]; then
        continue
    fi
    
    vmid=$((VMID_BASE + offset))
    template_name="Template-${distro_name}"
    
    # Handle VMID lifecycle (destroy or validate)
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
