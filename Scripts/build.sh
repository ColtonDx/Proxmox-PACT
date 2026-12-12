#!/bin/bash

################################################################################
# Proxmox-PACT Build Script
#
# This script orchestrates the complete build process for creating Proxmox VM
# templates and customizing them with Packer. It supports three configuration modes:
#
#  - Interactive mode: Guided TUI that prompts for all settings. Answer "?" at
#    any prompt and an ASCII penguin explains that option (see Scripts/tui.sh).
#  - CLI arguments: Pass settings directly (--proxmox-host=, --build-distros=, etc.)
#  - Answerfile: Load from .env.local configuration file
#
# Multiple template creation methods:
#  * SSH mode (default): SSH to Proxmox and run proxmox.sh to create templates
#  * Local mode (--local): Run directly on Proxmox host without SSH
#
# Optional Packer customization:
#  * --run-packer: Enable Packer customization phase with API tokens
#  * --custom-packerfile: Use custom Packer template (local path or URL)
#  * --custom-ansible: Use custom Ansible playbook in Packer (local path or URL)
#  * --custom-ansible-varfile: Use custom variables file in Packer (local path or URL)
#
# Smart dependency management:
#  * Installs only required packages based on selected options
#  * Installs Packer only if --run-packer is specified
#
# Usage: ./build.sh [OPTIONS]
#
# Configuration modes (choose one):
#   ./build.sh --interactive       Guided TUI; "?" at any prompt explains it
#   ./build.sh --interactive --no-tui   Same questions, plain text, no penguin
#   ./build.sh [CLI arguments]     Use command-line arguments directly
#   ./build.sh                     Load from .env.local (if exists), then prompts missing values
#   ./build.sh --answerfile-path=FILE   Load from custom answerfile, then prompts missing values
#
# CLI argument options:
#   --run-packer                       Enable Packer customization phase
#   --rebuild-templates                   Replace existing templates (the old one is only removed
#                                  once its replacement has been built successfully)
#   --local                        Run directly on Proxmox host (no SSH needed)
#   --proxmox-host=HOSTNAME        Proxmox hostname or IP address
#   --proxmox-ssh-user=USERNAME        SSH username for Proxmox (default: root)
#   --proxmox-ssh-password=PASS    SSH password for Proxmox authentication
#   --ssh-private-key-path=PATH   Path to SSH private key for authentication
#   --ssh-known-hosts-path=PATH    known_hosts file for the Proxmox host key (default: ~/.ssh/known_hosts).
#                                  New hosts are trusted on first use (StrictHostKeyChecking=accept-new);
#                                  a changed host key is always refused.
#   --proxmox-storage=POOL         Proxmox storage pool name (default: local-lvm)
#   --build-distros=LIST               Comma-separated list of distros to build (e.g., debian12,ubuntu2404)
#                                  Also accepts: all, debian, ubuntu, fedora
#                                  Pre-staged distros (STAGED_DISTRO_IDS) are excluded from
#                                  'all' and from groups; name one explicitly to build it
#   --answerfile-path=PATH              Path to custom answerfile (.env.local used by default if exists)
#   --custom-packerfile=PATH       Path to custom Packer template file
#   --custom-ansible-playbook=PATH     Path to custom Ansible playbook for Packer
#   --custom-ansible-varfile=PATH  Path to custom variables file for Ansible in Packer
#   --packer-token-id=TOKEN        Proxmox API Token ID for Packer
#   --packer-token-secret=SEC      Proxmox API Token Secret for Packer
#   --packer-verify-tls[=true|false]  Verify the Proxmox API's TLS certificate in Packer (default: off,
#                                  because Proxmox ships a self-signed certificate)
#   --skip-checksum-verify         Skip verifying downloaded images against published checksums
#   --customize-cloudinit          Bake Cloud-Init defaults (username/password/SSH key) into templates
#   --cloudinit-user=USER          Cloud-Init default username (requires --customize-cloudinit)
#   --cloudinit-password=PASS      Cloud-Init default password (hashed before it is sent; SSH keys are safer)
#   --cloudinit-ssh-keys=KEY       Literal SSH public key to inject (mutually exclusive with the file variant below)
#   --cloudinit-ssh-key-file=PATH  Local path to a file of SSH public keys, one per line
#   --help                         Show help message
#
# Answerfile (.env.local) variables:
#   PROXMOX_HOST                   Proxmox hostname (overridden by CLI args)
#   PROXMOX_TARGET_NODE            Proxmox cluster node name (default: pve)
#   PROXMOX_SSH_USER               SSH username (overridden by CLI args)
#   PROXMOX_SSH_PASSWORD           SSH password (overridden by CLI args)
#   SSH_PRIVATE_KEY_PATH           SSH key path (overridden by CLI args)
#   SSH_KNOWN_HOSTS_PATH           known_hosts file for the Proxmox host key (default: ~/.ssh/known_hosts)
#   PACKER_VERIFY_TLS              Verify the Proxmox API TLS certificate in Packer (true/false, default: false)
#   PROXMOX_STORAGE                Storage pool name (overridden by CLI args)
#   VMID_BASE                      Base VMID for templates (override with PACT_VMID_BASE env var)
#   BUILD_DISTROS                   Distros to build, comma-separated (overridden by CLI args)
#   PROXMOX_IS_REMOTE              Use SSH to Proxmox (true/false, default: true)
#   RUN_PACKER                     Enable Packer customization (true/false, default: false)
#   REBUILD_TEMPLATES                     Replace existing templates (true/false, default: false)
#   PACKER_TOKEN_ID                Proxmox API Token ID (required if RUN_PACKER=true)
#   PACKER_TOKEN_SECRET            Proxmox API Token Secret (required if RUN_PACKER=true)
#   CUSTOM_PACKERFILE              Custom Packer template path (optional)
#   CUSTOM_ANSIBLE_PLAYBOOK        Custom Ansible playbook for Packer (optional)
#   CUSTOM_ANSIBLE_VARFILE         Custom Ansible variables file for Packer (optional)
#   SKIP_CHECKSUM_VERIFY           Skip image checksum verification (true/false, default: false)
#   CUSTOMIZE_CLOUDINIT            Bake Cloud-Init defaults into templates (true/false, default: false)
#   CLOUDINIT_USER                 Cloud-Init default username (optional, requires CUSTOMIZE_CLOUDINIT=true)
#   CLOUDINIT_PASSWORD             Cloud-Init default password (optional; hashed before it is sent, the hash is stored by Proxmox)
#   CLOUDINIT_SSH_KEYS             Literal SSH public key(s) to inject (optional, one per line)
#   CLOUDINIT_SSH_KEY_FILE         Path to a file of SSH public keys (optional, overrides CLOUDINIT_SSH_KEYS)
#
################################################################################

#####################################################################################
################### WORKING DIRECTORY SETUP
#####################################################################################

# Generate a unique working directory name to avoid conflicts
WORK_DIR_NAME="pact_build_$(date +%s)_${RANDOM}"

# Identifies this run in the tags of every VM it creates (build and Packer phases alike).
PACT_RUN_ID="$(date +%s)${RANDOM}"

# Number of CLI args the user passed (used to decide whether to show the bootstrap prompt).
PACT_ARGC=$#

# Directory containing this script (empty when curl-piped via process substitution).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || SCRIPT_DIR=""

# Where companion files (proxmox.sh, tui.sh, the Packer template, the Ansible files) are
# fetched from when build.sh is run standalone (curl-piped) instead of from a clone.
# PACT_REF is the git ref (branch, tag or commit) to fetch from, and PACT_BASE_URL is the
# full base URL built from it. Both can be overridden via the environment, e.g.
# PACT_REF=my-branch to test a branch, or PACT_BASE_URL to use a fork or mirror.
PACT_REF="${PACT_REF:-main}"
PACT_BASE_URL="${PACT_BASE_URL:-https://raw.githubusercontent.com/ColtonDx/Proxmox-PACT/$PACT_REF}"

# Cleanup for URL-download temp files and the bootstrap working tree (single EXIT trap;
# resolve_file_reference must NOT set its own trap, as an in-function trap inside a command
# substitution would fire and delete the download the moment it returned).
PACT_TMP_FILES=()
PACT_BOOTSTRAP_DIR=""
cleanup() {
    [ "${#PACT_TMP_FILES[@]}" -gt 0 ] && rm -f "${PACT_TMP_FILES[@]}"
    # Release the host lock and remove the per-run directory (defined further down).
    declare -F release_run >/dev/null && release_run
    [ -n "$PACT_BOOTSTRAP_DIR" ] && rm -rf "$PACT_BOOTSTRAP_DIR"
}
trap cleanup EXIT
# A signal ends the run through the EXIT trap, which closes the connection to the Proxmox
# host; the host side notices and cleans up (see run_proxmox_sh).
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# Clone vs standalone. When standalone, download the companion files into a temp working
# tree and cd into it so the rest of the script behaves exactly as it would from a clone.
if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/proxmox.sh" ]; then
    :   # running from a clone: companion files are right here
else
    PACT_BOOTSTRAP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pact_bootstrap.XXXXXX")"
    echo "Bootstrapping companion files from $PACT_BASE_URL ..."
    mkdir -p "$PACT_BOOTSTRAP_DIR/Scripts" \
             "$PACT_BOOTSTRAP_DIR/Packer/Templates" \
             "$PACT_BOOTSTRAP_DIR/Ansible/Playbooks" \
             "$PACT_BOOTSTRAP_DIR/Ansible/Variables"
    for _f in Scripts/proxmox.sh \
              Scripts/tui.sh \
              Scripts/answerfile.sh \
              Scripts/pact-common.sh \
              Scripts/pact-remote.sh \
              Packer/Templates/universal.pkr.hcl \
              Ansible/Playbooks/image_customizations.yml \
              Ansible/Variables/vars.yml; do
        if ! curl -fsSL "$PACT_BASE_URL/$_f" -o "$PACT_BOOTSTRAP_DIR/$_f"; then
            echo "Error: failed to fetch $_f from $PACT_BASE_URL" >&2
            exit 1
        fi
    done
    SCRIPT_DIR="$PACT_BOOTSTRAP_DIR/Scripts"
    cd "$PACT_BOOTSTRAP_DIR" || exit 1
fi

# Repository root (parent of the Scripts dir). Companion files are resolved by absolute path
# from here so build.sh works no matter what directory it is invoked from.
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# TUI helpers (box chrome, step headers, and the "?"-aware ask/ask_secret/ask_yesno
# prompts backed by the explaining penguin). Sourced for every run because the
# gap-fill prompts further down use them too, not just full --interactive mode.
# shellcheck source=Scripts/tui.sh
if [ -f "$SCRIPT_DIR/tui.sh" ]; then
    source "$SCRIPT_DIR/tui.sh"
else
    echo "Error: could not find $SCRIPT_DIR/tui.sh" >&2
    exit 1
fi

# Shared constants/helpers (also shipped to the Proxmox host next to proxmox.sh) and the
# ssh/scp transport helpers.
for _lib in pact-common.sh pact-remote.sh; do
    if [ ! -f "$SCRIPT_DIR/$_lib" ]; then
        echo "Error: could not find $SCRIPT_DIR/$_lib" >&2
        exit 1
    fi
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/$_lib"
done

# Answerfile loader: answerfiles are parsed as data (allowlisted KEY=value lines), never
# sourced, so an answerfile or a downloaded URL can't run code.
# shellcheck source=Scripts/answerfile.sh
if [ -f "$SCRIPT_DIR/answerfile.sh" ]; then
    source "$SCRIPT_DIR/answerfile.sh"
else
    echo "Error: could not find $SCRIPT_DIR/answerfile.sh" >&2
    exit 1
fi

#####################################################################################
################### CLI OPTION PARSING
#####################################################################################

# Detect whether we're running on a Proxmox host itself (its cluster filesystem or tools
# are present). If so, default to local execution instead of SSH.
ON_PROXMOX=false
if [ -d /etc/pve ] || command -v pveversion &>/dev/null; then
    ON_PROXMOX=true
fi

# Default flags and values (lowest precedence: the answerfile, then PACT_* env vars,
# then CLI arguments each override these in turn)
RUN_PACKER=false
REBUILD_TEMPLATES=false
INTERACTIVE_MODE=false
DRY_RUN=false
SSH_PRIVATE_KEY_PATH=""
SSH_KNOWN_HOSTS_PATH=""
# Proxmox ships a self-signed certificate, so Packer skips API TLS verification unless asked.
PACKER_VERIFY_TLS=false
# On a Proxmox host, default to local execution; otherwise default to remote (SSH).
if [ "$ON_PROXMOX" = true ]; then PROXMOX_IS_REMOTE=false; else PROXMOX_IS_REMOTE=true; fi
CUSTOM_PACKERFILE=""
CUSTOM_ANSIBLE_PLAYBOOK=""
CUSTOM_ANSIBLE_VARFILE=""
BUILD_DISTROS=""
PACKER_TOKEN_ID=""
PACKER_TOKEN_SECRET=""
ANSWERFILE_PATH=""
SKIP_CHECKSUM_VERIFY=false
CUSTOMIZE_CLOUDINIT=false
CLOUDINIT_USER=""
CLOUDINIT_PASSWORD=""
CLOUDINIT_SSH_KEYS=""
CLOUDINIT_SSH_KEY_FILE=""
# Set only when interactive setup generates a key pair for the user (see generate_ssh_key).
# The paths are reported after the build so they aren't buried under the build output.
GENERATED_KEY_PATH=""
GENERATED_PPK_PATH=""
WANT_PPK=false
PRINT_PRIVATE_KEY=false

#####################################################################################
# LOAD ANSWERFILE (.env.local by default, or --answerfile-path / PACT_ANSWERFILE_PATH)
#####################################################################################
# Resolve the answerfile path first (a CLI --answerfile-path beats PACT_ANSWERFILE_PATH),
# then load it HERE, before the PACT_* env block and the CLI parse loop further down.
# That ordering is what enforces the documented precedence:
#     CLI args  >  PACT_* env vars  >  answerfile  >  built-in defaults
# i.e. the answerfile can only override the defaults, never a value the user passed
# explicitly on the command line or via a PACT_* variable.
[ -n "${PACT_ANSWERFILE_PATH:-}" ] && ANSWERFILE_PATH="${PACT_ANSWERFILE_PATH}"
for arg in "$@"; do
    case "$arg" in
        --answerfile-path=*) ANSWERFILE_PATH="${arg#*=}" ;;
    esac
done

CONFIG_FILE_EXPANDED="${ANSWERFILE_PATH:-$REPO_DIR/.env.local}"
# Expand a leading tilde in the path
CONFIG_FILE_EXPANDED="${CONFIG_FILE_EXPANDED/#\~/$HOME}"
CONFIG_LOADED=false
if [ -f "$CONFIG_FILE_EXPANDED" ]; then
    echo "Loading configuration from $CONFIG_FILE_EXPANDED..."
    load_answerfile "$CONFIG_FILE_EXPANDED" || exit 1
    CONFIG_LOADED=true
fi

#####################################################################################
# LOAD ENVIRONMENT VARIABLES (PACT_ PREFIX)
#####################################################################################
# Override the answerfile/defaults with any PACT_* environment variables that are set.
# Priority: CLI args (parsed below) > PACT_* env > answerfile > script defaults
[ -n "${PACT_RUN_PACKER:-}" ] && RUN_PACKER="${PACT_RUN_PACKER}"
[ -n "${PACT_REBUILD_TEMPLATES:-}" ] && REBUILD_TEMPLATES="${PACT_REBUILD_TEMPLATES}"
[ -n "${PACT_INTERACTIVE_MODE:-}" ] && INTERACTIVE_MODE="${PACT_INTERACTIVE_MODE}"
[ -n "${PACT_SSH_PRIVATE_KEY_PATH:-}" ] && SSH_PRIVATE_KEY_PATH="${PACT_SSH_PRIVATE_KEY_PATH}"
[ -n "${PACT_SSH_KNOWN_HOSTS_PATH:-}" ] && SSH_KNOWN_HOSTS_PATH="${PACT_SSH_KNOWN_HOSTS_PATH}"
[ -n "${PACT_PACKER_VERIFY_TLS:-}" ] && PACKER_VERIFY_TLS="${PACT_PACKER_VERIFY_TLS}"
[ -n "${PACT_PROXMOX_IS_REMOTE:-}" ] && PROXMOX_IS_REMOTE="${PACT_PROXMOX_IS_REMOTE}"
[ -n "${PACT_CUSTOM_PACKERFILE:-}" ] && CUSTOM_PACKERFILE="${PACT_CUSTOM_PACKERFILE}"
[ -n "${PACT_CUSTOM_ANSIBLE_PLAYBOOK:-}" ] && CUSTOM_ANSIBLE_PLAYBOOK="${PACT_CUSTOM_ANSIBLE_PLAYBOOK}"
[ -n "${PACT_CUSTOM_ANSIBLE_VARFILE:-}" ] && CUSTOM_ANSIBLE_VARFILE="${PACT_CUSTOM_ANSIBLE_VARFILE}"
[ -n "${PACT_BUILD_DISTROS:-}" ] && BUILD_DISTROS="${PACT_BUILD_DISTROS}"
[ -n "${PACT_PACKER_TOKEN_ID:-}" ] && PACKER_TOKEN_ID="${PACT_PACKER_TOKEN_ID}"
[ -n "${PACT_PACKER_TOKEN_SECRET:-}" ] && PACKER_TOKEN_SECRET="${PACT_PACKER_TOKEN_SECRET}"
[ -n "${PACT_ANSWERFILE_PATH:-}" ] && ANSWERFILE_PATH="${PACT_ANSWERFILE_PATH}"
[ -n "${PACT_PROXMOX_HOST:-}" ] && PROXMOX_HOST="${PACT_PROXMOX_HOST}"
[ -n "${PACT_PROXMOX_SSH_USER:-}" ] && PROXMOX_SSH_USER="${PACT_PROXMOX_SSH_USER}"
[ -n "${PACT_PROXMOX_SSH_PASSWORD:-}" ] && PROXMOX_SSH_PASSWORD="${PACT_PROXMOX_SSH_PASSWORD}"
[ -n "${PACT_PROXMOX_STORAGE:-}" ] && PROXMOX_STORAGE="${PACT_PROXMOX_STORAGE}"
[ -n "${PACT_PROXMOX_TARGET_NODE:-}" ] && PROXMOX_TARGET_NODE="${PACT_PROXMOX_TARGET_NODE}"
[ -n "${PACT_VMID_BASE:-}" ] && VMID_BASE="${PACT_VMID_BASE}"
[ -n "${PACT_SKIP_CHECKSUM_VERIFY:-}" ] && SKIP_CHECKSUM_VERIFY="${PACT_SKIP_CHECKSUM_VERIFY}"
[ -n "${PACT_CUSTOMIZE_CLOUDINIT:-}" ] && CUSTOMIZE_CLOUDINIT="${PACT_CUSTOMIZE_CLOUDINIT}"
[ -n "${PACT_CLOUDINIT_USER:-}" ] && CLOUDINIT_USER="${PACT_CLOUDINIT_USER}"
[ -n "${PACT_CLOUDINIT_PASSWORD:-}" ] && CLOUDINIT_PASSWORD="${PACT_CLOUDINIT_PASSWORD}"
[ -n "${PACT_CLOUDINIT_SSH_KEYS:-}" ] && CLOUDINIT_SSH_KEYS="${PACT_CLOUDINIT_SSH_KEYS}"
[ -n "${PACT_CLOUDINIT_SSH_KEY_FILE:-}" ] && CLOUDINIT_SSH_KEY_FILE="${PACT_CLOUDINIT_SSH_KEY_FILE}"

# Distro metadata (ids, display names, VMID offsets) is defined once in
# Scripts/proxmox.sh. Parse it here so there is a single source of truth: adding or
# removing a distro only touches proxmox.sh and the Packer template, never this file.
declare -a DISTRO_IDS=()
declare -A DISTRO_NAME=()
declare -A DISTRO_OFFSET=()
while IFS= read -r _line; do
    _entry="${_line#*\"}"; _entry="${_entry%%\"*}"
    IFS='|' read -r _id _name _offset _ <<< "$_entry"
    [ -z "$_id" ] && continue
    DISTRO_IDS+=("$_id")
    DISTRO_NAME["$_id"]="$_name"
    DISTRO_OFFSET["$_id"]="$_offset"
done < <(grep -E '^[[:space:]]*"[a-z0-9]+\|' "$SCRIPT_DIR/proxmox.sh")

if [ "${#DISTRO_IDS[@]}" -eq 0 ]; then
    echo "Error: could not read distro metadata from $SCRIPT_DIR/proxmox.sh" >&2
    exit 1
fi

# Pre-staged distros are wired up ahead of their upstream release (image not published
# yet), so they stay out of "all" and out of family groups until promoted. Read the list
# from proxmox.sh for the same reason the metadata is read from there - one source of
# truth. An empty or missing list simply means nothing is pre-staged.
declare -a STAGED_DISTRO_IDS=()
_staged_line="$(grep -E '^declare -a STAGED_DISTRO_IDS=\(' "$SCRIPT_DIR/proxmox.sh" | head -1)"
if [[ "$_staged_line" =~ \((.*)\) ]]; then
    read -r -a STAGED_DISTRO_IDS <<< "${BASH_REMATCH[1]//\"/}"
fi

# True when the given distro id is pre-staged.
is_staged() {
    local candidate="$1" staged
    for staged in ${STAGED_DISTRO_IDS[@]+"${STAGED_DISTRO_IDS[@]}"}; do
        [ "$staged" = "$candidate" ] && return 0
    done
    return 1
}

# The released distro ids - i.e. everything "all" and the family groups resolve to.
declare -a RELEASED_DISTRO_IDS=()
for _id in "${DISTRO_IDS[@]}"; do
    is_staged "$_id" || RELEASED_DISTRO_IDS+=("$_id")
done

# Expand a build spec into concrete distro ids. Accepts "all", individual ids, or a
# group prefix (e.g. "debian" -> debian12/13). "all" and group prefixes resolve to
# released distros only; a pre-staged distro is selected only by its exact id. Prints the
# de-duped id list and returns 0; on an unknown token prints an error and returns 1.
expand_selected() {
    local spec="$1" token id out="" bad="" staged_token=""
    if [ -z "$spec" ] || [ "$spec" = "all" ]; then
        echo "${RELEASED_DISTRO_IDS[*]}"
        return 0
    fi
    for token in ${spec//,/ }; do
        local matched=false staged_only=false
        for id in "${DISTRO_IDS[@]}"; do
            if [ "$id" = "$token" ]; then
                # An exact id opts in, pre-staged or not.
                out="$out $id"; matched=true
            elif [[ "$id" == "$token"* ]]; then
                if is_staged "$id"; then
                    staged_only=true
                else
                    out="$out $id"; matched=true
                fi
            fi
        done
        if [ "$matched" = false ]; then
            if [ "$staged_only" = true ]; then
                staged_token="$staged_token $token"
            else
                bad="$bad $token"
            fi
        fi
    done
    if [ -n "$staged_token" ]; then
        echo "Error:$staged_token matches only pre-staged distros - name one explicitly to build it." >&2
        echo "Pre-staged: ${STAGED_DISTRO_IDS[*]}" >&2
        return 1
    fi
    if [ -n "$bad" ]; then
        echo "Error: unknown distro(s):$bad" >&2
        echo "Valid: all, a group (debian/ubuntu/fedora), or one of: ${DISTRO_IDS[*]}" >&2
        return 1
    fi
    echo "$out" | tr ' ' '\n' | sort -u | tr '\n' ' ' | xargs
}

# Selected distros to build (space-separated list of distro IDs)
SELECTED_DISTROS=""

# Generate a fresh SSH key pair for Cloud-Init, for users who don't already have one.
# On success sets CLOUDINIT_SSH_KEYS to the public key (so it gets baked into the
# templates like any other key) and records GENERATED_KEY_PATH for the post-build report.
# Returns 1 without touching CLOUDINIT_SSH_KEYS if the key could not be created, so the
# caller can re-offer the menu instead of silently continuing with no key.
generate_ssh_key() {
    if ! command -v ssh-keygen &>/dev/null; then
        tui_warn "ssh-keygen not found (install openssh-client). Pick another option."
        return 1
    fi

    local default_path key_path=""
    default_path="$HOME/.ssh/pact-$(date +%Y%m%d-%H%M%S)"
    ask key_path "Path for the new key" "$default_path" ssh_keygen_path
    key_path="${key_path/#\~/$HOME}"
    if [ -e "$key_path" ] || [ -e "$key_path.pub" ]; then
        tui_warn "$key_path already exists - refusing to overwrite an existing key."
        return 1
    fi
    if ! mkdir -p "$(dirname "$key_path")" 2>/dev/null; then
        tui_warn "Could not create $(dirname "$key_path")"
        return 1
    fi

    # ed25519: supported by every cloud image we build and by PuTTY 0.75+. No passphrase
    # (-N ""), because the point is an unattended first login to a fresh VM; the private
    # key lands in the user's ~/.ssh with ssh-keygen's default 0600.
    if ! ssh-keygen -t ed25519 -N "" -C "proxmox-pact-$(date +%Y%m%d)" -f "$key_path" >/dev/null; then
        tui_warn "ssh-keygen failed to create $key_path"
        return 1
    fi

    CLOUDINIT_SSH_KEYS="$(cat "$key_path.pub")"
    GENERATED_KEY_PATH="$key_path"
    tui_ok "Created $key_path and $key_path.pub"

    # The .ppk conversion itself is deferred to report_generated_key(), which runs after
    # install_pkgs() is defined and so can install putty-tools if it's missing.
    ask_yesno WANT_PPK "Also create a PuTTY .ppk file (for PuTTY/WinSCP on Windows)?" N ssh_keygen_ppk

    ask_yesno PRINT_PRIVATE_KEY "Print the private key to this terminal when the build finishes?" N ssh_keygen_print

    return 0
}

# Interactively prompt for optional Cloud-Init defaults, setting CLOUDINIT_USER,
# CLOUDINIT_PASSWORD, and CLOUDINIT_SSH_KEYS. Shared by full --interactive mode and the
# non-interactive gap-fill prompt (used when --customize-cloudinit is set with no values).
prompt_cloudinit_values() {
    ask CLOUDINIT_USER "Cloud-Init username (blank keeps the image's default user)" "" cloudinit_user

    tui_warn "A Cloud-Init password is stored (as a hash) in the Proxmox VM config (qm config) and can be cracked by anyone who can read it; SSH keys are safer."
    ask_secret CLOUDINIT_PASSWORD "Cloud-Init password (blank to skip)" cloudinit_password

    local choice="" keyfile=""
    while true; do
        tui_info "SSH public key for the Cloud-Init user:"
        tui_note "1) Generate a new key pair for me"
        tui_note "2) Read one from a file (use this for multiple keys)"
        tui_note "3) Paste a single key"
        tui_note "4) Skip - don't set an SSH key"
        ask choice "Choice" "4" cloudinit_sshkey_menu
        case "${choice:-4}" in
            1) generate_ssh_key && break ;;
            2) ask keyfile "SSH public key file path" "" cloudinit_sshkey
               keyfile="${keyfile/#\~/$HOME}"
               if [ -f "$keyfile" ]; then
                   CLOUDINIT_SSH_KEYS="$(cat "$keyfile")"
                   tui_ok "Loaded SSH key(s) from $keyfile"
                   break
               fi
               tui_warn "File not found: $keyfile" ;;
            3) ask CLOUDINIT_SSH_KEYS "Paste a single SSH public key" "" cloudinit_sshkey; break ;;
            4) break ;;
            *) tui_warn "Please enter 1, 2, 3, or 4." ;;
        esac
    done
}

print_usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --interactive              Prompt the user for all settings interactively.
  --no-tui                   Plain prompts: no colors, boxes, or ASCII penguin.
  --run-packer               Run Packer builds for image customization.
  --rebuild-templates        Replace existing templates (destructive, but the old template is only
                             removed once its replacement has been built successfully).
  --proxmox-host=HOSTNAME    Proxmox hostname or IP address (default: pve.local).
  --proxmox-ssh-user=USER    SSH username for Proxmox (default: root).
  --proxmox-ssh-password=PASS  SSH password for Proxmox authentication (prefer PACT_PROXMOX_SSH_PASSWORD
                             or an answerfile: command-line values end up in shell history).
  --ssh-private-key-path=PATH  Path to SSH private key for authentication.
  --ssh-known-hosts-path=PATH  known_hosts file used to check the Proxmox host key (default: ~/.ssh/known_hosts;
                             unknown hosts are trusted on first use, changed keys are refused).
  --proxmox-storage=POOL     Proxmox storage pool name (default: local-lvm).
  --proxmox-target-node=NODE Proxmox target node for Packer (default: pve).
  --local                    Run directly on Proxmox host (no SSH needed).
  --dry-run                  Print the resolved plan (target, VMIDs, files) and exit.
  --build-distros=LIST       Comma-separated list of distros to build (e.g., debian12,ubuntu2404).
  --answerfile-path=PATH     Path to custom answerfile (.env.local used by default if exists).
  --custom-packerfile=PATH   Path or URL to custom Packer template file instead of default.
  --custom-ansible-playbook=PATH  Path or URL to custom Ansible playbook for Packer customization.
  --custom-ansible-varfile=PATH  Path or URL to custom variables file for Ansible playbook (default: ./Ansible/Variables/vars.yml).
  --packer-token-id=TOKEN    Proxmox API Token ID for Packer (required with --run-packer).
  --packer-token-secret=SEC  Proxmox API Token Secret for Packer (required with --run-packer; prefer
                             PACT_PACKER_TOKEN_SECRET or an answerfile).
  --packer-verify-tls[=true|false]  Verify the Proxmox API TLS certificate in Packer (default: off,
                             since Proxmox uses a self-signed certificate unless you installed one).
  --skip-checksum-verify     Do not verify downloaded images against the distro's published
                             checksum (verification is on by default).
  --customize-cloudinit      Bake Cloud-Init defaults (username/password/SSH key) into the templates.
  --cloudinit-user=USER      Cloud-Init default username (with --customize-cloudinit).
  --cloudinit-password=PASS  Cloud-Init default password (hashed before it is sent; SSH keys are safer).
  --cloudinit-ssh-keys=KEY   Literal SSH public key to inject (mutually exclusive with --cloudinit-ssh-key-file).
  --cloudinit-ssh-key-file=PATH  Local path to a file of SSH public keys, one per line.
  --help                     Show this help and exit

Notes:
  - If --interactive is set, no other arguments are allowed (it overrides everything).
  - Without --local, defaults to SSH mode (remote Proxmox).
  - Without --rebuild-templates, existing VMs at target VMIDs are preserved (safer).
  - --build-distros accepts: all, debian, ubuntu, fedora, individual names (debian12, debian13, ubuntu2204, fedora44, etc.)
  - Pre-staged distros are wired up ahead of their upstream release and are left out of
    'all' and of the family groups; name one explicitly to build it.
  - --custom-packerfile allows using a custom Packer template with --run-packer.
  - --customize-cloudinit requires at least one of --cloudinit-user, --cloudinit-password,
    --cloudinit-ssh-keys, or --cloudinit-ssh-key-file.
EOF
}

# One-line warning for CLI flags that carry a secret: the value is visible in shell history
# and in the process list while the script runs. The flags keep working.
warn_secret_flag() {
    echo "Warning: $1 puts a secret on the command line (shell history, process list). Prefer $2 or an answerfile." >&2
}

# Parse CLI arguments
for arg in "$@"; do
    case "$arg" in
        --run-packer|--run-packer=true)
            RUN_PACKER=true
            ;;
        --run-packer=false)
            RUN_PACKER=false
            ;;
        --rebuild-templates|--rebuild-templates=true)
            REBUILD_TEMPLATES=true
            ;;
        --rebuild-templates=false)
            REBUILD_TEMPLATES=false
            ;;
        --no-tui)
            # Drop the box drawing, color, and the penguin; plain prompts only.
            PACT_TUI_ENABLED=false
            C_RESET=""; C_BOLD=""; C_DIM=""; C_CYAN=""; C_BLUE=""
            C_GREEN=""; C_YELLOW=""; C_WHITE=""
            ;;
        --interactive)
            INTERACTIVE_MODE=true
            ;;
        --proxmox-host=*)
            PROXMOX_HOST="${arg#*=}"
            ;;
        --proxmox-ssh-user=*)
            PROXMOX_SSH_USER="${arg#*=}"
            ;;
        --proxmox-ssh-password=*)
            PROXMOX_SSH_PASSWORD="${arg#*=}"
            warn_secret_flag "--proxmox-ssh-password" "PACT_PROXMOX_SSH_PASSWORD"
            ;;
        --ssh-private-key-path=*)
            SSH_PRIVATE_KEY_PATH="${arg#*=}"
            ;;
        --ssh-known-hosts-path=*)
            SSH_KNOWN_HOSTS_PATH="${arg#*=}"
            ;;
        --packer-verify-tls|--packer-verify-tls=true)
            PACKER_VERIFY_TLS=true
            ;;
        --packer-verify-tls=false)
            PACKER_VERIFY_TLS=false
            ;;
        --proxmox-storage=*)
            PROXMOX_STORAGE="${arg#*=}"
            ;;
        --proxmox-target-node=*)
            PROXMOX_TARGET_NODE="${arg#*=}"
            ;;
        --local)
            PROXMOX_IS_REMOTE=false
            ;;
        --dry-run)
            DRY_RUN=true
            ;;
        --build-distros=*)
            BUILD_DISTROS="${arg#*=}"
            ;;
        --answerfile-path=*)
            ANSWERFILE_PATH="${arg#*=}"
            ;;
        --custom-packerfile=*)
            CUSTOM_PACKERFILE="${arg#*=}"
            ;;
        --custom-ansible-playbook=*)
            CUSTOM_ANSIBLE_PLAYBOOK="${arg#*=}"
            ;;
        --custom-ansible-varfile=*)
            CUSTOM_ANSIBLE_VARFILE="${arg#*=}"
            ;;
        --packer-token-id=*)
            PACKER_TOKEN_ID="${arg#*=}"
            ;;
        --packer-token-secret=*)
            PACKER_TOKEN_SECRET="${arg#*=}"
            warn_secret_flag "--packer-token-secret" "PACT_PACKER_TOKEN_SECRET"
            ;;
        --skip-checksum-verify|--skip-checksum-verify=true)
            SKIP_CHECKSUM_VERIFY=true
            ;;
        --skip-checksum-verify=false)
            SKIP_CHECKSUM_VERIFY=false
            ;;
        --customize-cloudinit|--customize-cloudinit=true)
            CUSTOMIZE_CLOUDINIT=true
            ;;
        --customize-cloudinit=false)
            CUSTOMIZE_CLOUDINIT=false
            ;;
        --cloudinit-user=*)
            CLOUDINIT_USER="${arg#*=}"
            ;;
        --cloudinit-password=*)
            CLOUDINIT_PASSWORD="${arg#*=}"
            warn_secret_flag "--cloudinit-password" "PACT_CLOUDINIT_PASSWORD"
            ;;
        --cloudinit-ssh-keys=*)
            CLOUDINIT_SSH_KEYS="${arg#*=}"
            ;;
        --cloudinit-ssh-key-file=*)
            CLOUDINIT_SSH_KEY_FILE="${arg#*=}"
            ;;
        --help)
            print_usage
            exit 0
            ;;
        *)
            echo "Unknown option: $arg"
            print_usage
            exit 1
            ;;
    esac
done

# Validate that --interactive is not mixed with other arguments
if [ "$INTERACTIVE_MODE" = true ]; then
    # Check if any other non-help arguments were provided
    other_args=false
    for arg in "$@"; do
        case "$arg" in
            --interactive|--help|--no-tui)
                # --no-tui only changes presentation, not configuration, so it
                # is allowed alongside --interactive.
                continue
                ;;
            *)
                other_args=true
                break
                ;;
        esac
    done

    if [ "$other_args" = true ]; then
        echo "Error: --interactive cannot be mixed with other arguments" >&2
        echo "Use either: ./build.sh --interactive" >&2
        echo "Or use: ./build.sh [OPTIONS] (without --interactive)" >&2
        exit 1
    fi
fi

# Resolve a local Cloud-Init SSH key file (if given) into CLOUDINIT_SSH_KEYS. Done once,
# after every source (answerfile/env/CLI) has had a chance to set either variable.
if [ -n "$CLOUDINIT_SSH_KEY_FILE" ]; then
    if [ -n "$CLOUDINIT_SSH_KEYS" ]; then
        echo "Error: set only one of --cloudinit-ssh-keys or --cloudinit-ssh-key-file (CLOUDINIT_SSH_KEYS / CLOUDINIT_SSH_KEY_FILE)." >&2
        exit 1
    fi
    CLOUDINIT_SSH_KEY_FILE="${CLOUDINIT_SSH_KEY_FILE/#\~/$HOME}"
    if [ ! -f "$CLOUDINIT_SSH_KEY_FILE" ]; then
        echo "Error: Cloud-Init SSH key file not found: $CLOUDINIT_SSH_KEY_FILE" >&2
        exit 1
    fi
    CLOUDINIT_SSH_KEYS="$(cat "$CLOUDINIT_SSH_KEY_FILE")"
fi

# Set defaults for unset variables (CLI arguments take precedence)
: "${PROXMOX_SSH_USER:=root}"
: "${PROXMOX_HOST:=pve.local}"
: "${PROXMOX_TARGET_NODE:=pve}"
: "${PROXMOX_STORAGE:=local-lvm}"
: "${VMID_BASE:=800}"

#####################################################################################
# BOOTSTRAP PROMPT (only when run with no args and no config): offer interactive
# mode, or let the user point at an answerfile / custom playbook + varfile.
#####################################################################################
if [ "$PACT_ARGC" -eq 0 ] && [ "$INTERACTIVE_MODE" = false ] && [ "$CONFIG_LOADED" = false ] && [ -t 0 ]; then
    tui_banner
    # ask_yesno assigns through `printf -v`, so seed the variable first.
    _gate_yes=false
    ask_yesno _gate_yes "No configuration found. Continue in interactive mode?" Y interactive_gate
    if [ "$_gate_yes" = false ]; then
        ask _af "Answerfile path or URL (blank to skip)" "" answerfile
        if [ -n "$_af" ]; then
            if [[ "$_af" =~ ^https?:// ]]; then
                _aftmp="$(mktemp)"
                PACT_TMP_FILES+=("$_aftmp")
                if ! curl -fsSL "$_af" -o "$_aftmp"; then
                    echo "Error: failed to download answerfile from $_af" >&2
                    exit 1
                fi
                load_answerfile "$_aftmp" || exit 1
            else
                _af="${_af/#\~/$HOME}"
                if [ ! -f "$_af" ]; then
                    echo "Error: answerfile not found: $_af" >&2
                    exit 1
                fi
                load_answerfile "$_af" || exit 1
            fi
        fi
        ask _cap "Custom Ansible playbook URL/path (blank to skip)" "" custom_playbook
        [ -n "$_cap" ] && CUSTOM_ANSIBLE_PLAYBOOK="$_cap"
        ask _cav "Custom Ansible varfile URL/path (blank to skip)" "" custom_varfile
        [ -n "$_cav" ] && CUSTOM_ANSIBLE_VARFILE="$_cav"
    else
        INTERACTIVE_MODE=true
    fi
fi

#####################################################################################
# INTERACTIVE MODE
#####################################################################################
if [ "$INTERACTIVE_MODE" = true ]; then
    # No-op when the bootstrap gate above already drew it (tui_banner draws once).
    tui_banner

    # Q1: Ask which images to build
    tui_step "Choose your distros"
    tui_info "Groups: ${C_BOLD}all${C_RESET}, ${C_BOLD}debian${C_RESET}, ${C_BOLD}ubuntu${C_RESET}, ${C_BOLD}fedora${C_RESET}"
    tui_info "Individual: ${RELEASED_DISTRO_IDS[*]}"
    if [ "${#STAGED_DISTRO_IDS[@]}" -gt 0 ]; then
        tui_info "Pre-staged (not in 'all' - upstream image may not exist yet): ${STAGED_DISTRO_IDS[*]}"
    fi

    # Keep asking until valid input is provided
    BUILD_VALID=false
    while [ "$BUILD_VALID" = false ]; do
        ask build_input "Distros to build (comma-separated)" "all" distros
        BUILD_DISTROS="$(pact_normalise_distros "${build_input:-all}")"
        if ! [[ "$BUILD_DISTROS" =~ $PACT_RE_DISTROS ]]; then
            tui_warn "Use comma-separated names such as debian12,ubuntu2404 (letters and digits only)."
        elif SELECTED_DISTROS="$(expand_selected "$BUILD_DISTROS")"; then
            BUILD_VALID=true
        fi
    done
    tui_ok "Selected: $SELECTED_DISTROS"

    # Q2: Ask about Cloud-Init customization (username/password/SSH key baked into templates)
    tui_step "Cloud-Init defaults"
    tui_note "Bake a default user, password, or SSH key into every template, instead of setting them per-VM in the Proxmox UI."
    ask_yesno CUSTOMIZE_CLOUDINIT "Customize Cloud-Init defaults?" N cloudinit
    if [ "$CUSTOMIZE_CLOUDINIT" = true ]; then
        prompt_cloudinit_values
    fi

    # Q3: Ask about Packer customization
    tui_step "Packer + Ansible customization"
    tui_note "Optional second pass that provisions each template and saves it at VMID + 100."
    ask_yesno RUN_PACKER "Customize the templates with Packer/Ansible?" N packer

    # Q4: Ask for Base VMID
    tui_step "VMID range"
    ask vmid_input "Base VMID" "$VMID_BASE" vmid_base
    if [ -n "$vmid_input" ]; then
        VMID_BASE="$vmid_input"
    fi

    # Q5: Ask if Proxmox is remote (defaults to No when we're on a Proxmox host)
    tui_step "Where is Proxmox?"
    if [ "$ON_PROXMOX" = true ]; then
        tui_info "This looks like a Proxmox host, so local execution is the default."
        ask_yesno PROXMOX_IS_REMOTE "Is the Proxmox server remote (build over SSH instead)?" N remote
    else
        ask_yesno PROXMOX_IS_REMOTE "Is the Proxmox server remote?" Y remote
    fi

    # Ask Proxmox settings only if remote
    if [ "$PROXMOX_IS_REMOTE" = true ]; then
        tui_step "Proxmox connection"

        ask proxmox_host_input "Proxmox hostname or IP address" "$PROXMOX_HOST" proxmox_host
        if [ -n "$proxmox_host_input" ]; then
            PROXMOX_HOST="$proxmox_host_input"
        fi

        ask ssh_user_input "SSH username" "$PROXMOX_SSH_USER" ssh_user
        if [ -n "$ssh_user_input" ]; then
            PROXMOX_SSH_USER="$ssh_user_input"
        fi

        ask ssh_key_input "SSH private key path (blank for password auth)" "" ssh_key
        if [ -n "$ssh_key_input" ]; then
            SSH_PRIVATE_KEY_PATH="$ssh_key_input"
        else
            # Ask for SSH password if not using key
            ask_secret PROXMOX_SSH_PASSWORD "SSH password for $PROXMOX_SSH_USER@$PROXMOX_HOST" ssh_password
        fi
    fi

    # Ask for storage pool (for both remote and local)
    tui_step "Storage pool"
    ask storage_input "Proxmox storage pool" "$PROXMOX_STORAGE" storage
    if [ -n "$storage_input" ]; then
        PROXMOX_STORAGE="$storage_input"
    fi

    # Calculate VMIDs for selected distros
    declare -a SELECTED_VMIDS
    declare -a PACKER_VMIDS
    SELECTED_VMIDS=()
    PACKER_VMIDS=()

    for distro_id in "${DISTRO_IDS[@]}"; do
        if [[ " $SELECTED_DISTROS " == *" $distro_id "* ]]; then
            offset="${DISTRO_OFFSET[$distro_id]}"
            SELECTED_VMIDS+=("$((VMID_BASE + offset))")
            if [ "$RUN_PACKER" = true ]; then
                PACKER_VMIDS+=("$((VMID_BASE + 100 + offset))")
            fi
        fi
    done

    # Display VMID information as a panel, one row per distro.
    _vmid_rows=()
    for distro_id in "${DISTRO_IDS[@]}"; do
        [[ " $SELECTED_DISTROS " == *" $distro_id "* ]] || continue
        offset="${DISTRO_OFFSET[$distro_id]}"
        if [ "$RUN_PACKER" = true ]; then
            _vmid_rows+=("$(printf '%-18s %s%-6s%s -> Packer %s%s%s' \
                "${DISTRO_NAME[$distro_id]}" \
                "$C_DIM" "$((VMID_BASE + offset))*" "$C_RESET" \
                "$C_BOLD" "$((VMID_BASE + 100 + offset))" "$C_RESET")")
        else
            _vmid_rows+=("$(printf '%-18s %s%s%s' \
                "${DISTRO_NAME[$distro_id]}" "$C_BOLD" "$((VMID_BASE + offset))" "$C_RESET")")
        fi
    done
    if [ "$RUN_PACKER" = true ]; then
        _vmid_rows+=("")
        _vmid_rows+=("${C_DIM}* built temporarily, then removed during provisioning${C_RESET}")
    fi
    tui_panel "VMIDs that will be created" "${_vmid_rows[@]}"

    # Ask about rebuild with VMID information displayed
    tui_step "Existing VMs"
    tui_warn "Rebuilding REPLACES any VM already using the VMIDs above (the old one is removed only after its replacement is built)."
    ask_yesno REBUILD_TEMPLATES "Replace existing templates?" N rebuild

    # If Packer is enabled, ask for Packer configuration
    if [ "$RUN_PACKER" = true ]; then
        tui_step "Proxmox API token (for Packer)"
        tui_note "Create one in the Proxmox UI: Datacenter -> Permissions -> API Tokens."

        # Prompt for Packer Token ID only if not provided via CLI
        while [ -z "$PACKER_TOKEN_ID" ]; do
            ask packer_token_id_input "Proxmox API token ID (e.g. root@pam!packer)" "" token_id
            if [ -n "$packer_token_id_input" ]; then
                PACKER_TOKEN_ID="$packer_token_id_input"
            else
                tui_warn "The API token ID is required when using Packer."
            fi
        done

        # Prompt for Packer Token Secret only if not provided via CLI
        while [ -z "$PACKER_TOKEN_SECRET" ]; do
            ask_secret packer_token_secret_input "Proxmox API token secret" token_secret
            if [ -n "$packer_token_secret_input" ]; then
                PACKER_TOKEN_SECRET="$packer_token_secret_input"
            else
                tui_warn "The API token secret is required when using Packer."
            fi
        done

        ask proxmox_target_node_input "Proxmox target node" "${PROXMOX_TARGET_NODE:-pve}" target_node
        if [ -n "$proxmox_target_node_input" ]; then
            PROXMOX_TARGET_NODE="$proxmox_target_node_input"
        fi

        # Ansible/Packer customization files. Each accepts a local path OR a URL
        # (e.g. a GitLab/GitHub raw link); press Enter to use the built-in defaults.
        # This is asked in both remote (SSH) and local modes.
        tui_step "Your own playbook and template"
        tui_note "Each takes a local path or a URL. Leave blank for the built-in defaults."
        ask ansible_playbook_input "Custom Ansible playbook" "" custom_playbook
        [ -n "$ansible_playbook_input" ] && CUSTOM_ANSIBLE_PLAYBOOK="$ansible_playbook_input"
        ask ansible_varfile_input "Custom Ansible variables file" "" custom_varfile
        [ -n "$ansible_varfile_input" ] && CUSTOM_ANSIBLE_VARFILE="$ansible_varfile_input"
        ask packerfile_input "Custom Packer template" "" custom_packerfile
        [ -n "$packerfile_input" ] && CUSTOM_PACKERFILE="$packerfile_input"
    fi

    echo ""
fi

# Fill in still-missing required values for the non-interactive paths (CLI/answerfile/env).
# On a terminal we prompt for the gaps, so you can supply as much or as little up front;
# without a terminal the validation below fails with a clear message instead.
if [ "$INTERACTIVE_MODE" = false ]; then
    if [ -z "$BUILD_DISTROS" ] && [ -t 0 ]; then
        ask _bd "Which distros to build? (all, a family, or e.g. debian12,ubuntu2404)" "all" distros
        BUILD_DISTROS="$(pact_normalise_distros "${_bd:-all}")"
    fi
    if [ "$DRY_RUN" = false ] && [ "$PROXMOX_IS_REMOTE" = true ] && [ -z "$SSH_PRIVATE_KEY_PATH" ] && [ -z "${PROXMOX_SSH_PASSWORD:-}" ] && [ -t 0 ]; then
        ask_secret PROXMOX_SSH_PASSWORD "SSH password for $PROXMOX_SSH_USER@$PROXMOX_HOST" ssh_password
    fi
    if [ "$RUN_PACKER" = true ] && [ "$DRY_RUN" = false ] && [ -t 0 ]; then
        [ -z "$PACKER_TOKEN_ID" ]     && ask PACKER_TOKEN_ID "Proxmox API token ID (for Packer)" "" token_id
        [ -z "$PACKER_TOKEN_SECRET" ] && ask_secret PACKER_TOKEN_SECRET "Proxmox API token secret (for Packer)" token_secret
    fi
    if [ "$CUSTOMIZE_CLOUDINIT" = true ] && [ -z "$CLOUDINIT_USER" ] && [ -z "$CLOUDINIT_PASSWORD" ] && [ -z "$CLOUDINIT_SSH_KEYS" ] && [ "$DRY_RUN" = false ] && [ -t 0 ]; then
        tui_step "Cloud-Init defaults"
        tui_note "--customize-cloudinit is set but no values were provided."
        prompt_cloudinit_values
    fi
fi

# Strict validation of every value that is later placed in a remote command, an ssh/qm
# argument or a VMID calculation. Anything outside these patterns is rejected here, before
# any connection is made. (The remote commands are additionally built with printf %q, so
# this is a second layer, not the only one.)
invalid_input() {
    echo "Error: invalid $1: '$2' ($3)" >&2
    exit 1
}
BUILD_DISTROS="$(pact_normalise_distros "$BUILD_DISTROS")"
if [ "$PROXMOX_IS_REMOTE" = true ]; then
    [[ "$PROXMOX_HOST" =~ $PACT_RE_HOST ]] \
        || invalid_input "Proxmox host" "$PROXMOX_HOST" "letters, digits, '.', '-', ':' only; must not start with '-'"
    [[ "$PROXMOX_SSH_USER" =~ $PACT_RE_USER ]] \
        || invalid_input "SSH user (PROXMOX_SSH_USER)" "$PROXMOX_SSH_USER" "letters, digits, '_', '.', '-' only; up to 32 characters; must not start with a digit or '-'"
fi
[[ "$PROXMOX_STORAGE" =~ $PACT_RE_STORAGE ]] \
    || invalid_input "storage pool (PROXMOX_STORAGE)" "$PROXMOX_STORAGE" "letters, digits, '.', '_', '-' only"
if [ "$RUN_PACKER" = true ]; then
    [[ "$PROXMOX_TARGET_NODE" =~ $PACT_RE_NODE ]] \
        || invalid_input "target node (PROXMOX_TARGET_NODE)" "$PROXMOX_TARGET_NODE" "letters, digits, '.', '-' only"
fi
[[ -z "$BUILD_DISTROS" || "$BUILD_DISTROS" =~ $PACT_RE_DISTROS ]] \
    || invalid_input "distro list (BUILD_DISTROS)" "$BUILD_DISTROS" "comma-separated names such as debian12,ubuntu2404"
if [ -n "$CLOUDINIT_USER" ]; then
    [[ "$CLOUDINIT_USER" =~ $PACT_RE_USER ]] \
        || invalid_input "Cloud-Init user (CLOUDINIT_USER)" "$CLOUDINIT_USER" "letters, digits, '_', '.', '-' only; up to 32 characters; must not start with a digit or '-'"
fi
# VMIDs: Proxmox allows 100 and up. PACT uses VMID_BASE + offset (+100 with Packer) and, while
# replacing a template, a temporary VMID of 900000000 + that VMID (see pact-common.sh), so
# VMID_BASE is capped so every one of those stays valid and the ranges can never overlap.
if ! pact_valid_vmid_base "$VMID_BASE"; then
    echo "Error: VMID base must be an integer between $PACT_VMID_MIN and $PACT_VMID_BASE_MAX (got '$VMID_BASE')." >&2
    echo "Set it via PACT_VMID_BASE, the answerfile (VMID_BASE=), or interactive mode." >&2
    exit 1
fi
case "$PACKER_VERIFY_TLS" in true|false) ;; *) invalid_input "PACKER_VERIFY_TLS" "$PACKER_VERIFY_TLS" "must be true or false" ;; esac
if [ -n "$SSH_KNOWN_HOSTS_PATH" ]; then
    SSH_KNOWN_HOSTS_PATH="${SSH_KNOWN_HOSTS_PATH/#\~/$HOME}"
    [[ "$SSH_KNOWN_HOSTS_PATH" =~ ^[A-Za-z0-9_./+@:,=-]+$ ]] \
        || invalid_input "known_hosts path (SSH_KNOWN_HOSTS_PATH)" "$SSH_KNOWN_HOSTS_PATH" "no spaces or shell characters"
    [ -d "$(dirname "$SSH_KNOWN_HOSTS_PATH")" ] \
        || invalid_input "known_hosts path (SSH_KNOWN_HOSTS_PATH)" "$SSH_KNOWN_HOSTS_PATH" "directory does not exist"
fi

# Parse BUILD_DISTROS into SELECTED_DISTROS (set via --build-distros=, answerfile, env,
# or interactive mode). expand_selected handles all/groups/ids and reports bad input.
if [ -n "$BUILD_DISTROS" ]; then
    if ! SELECTED_DISTROS="$(expand_selected "$BUILD_DISTROS")"; then
        exit 1
    fi
fi

# Validate required variables for Packer
if [ "$RUN_PACKER" = true ] && [ "$DRY_RUN" = false ]; then
    if [ -z "$PACKER_TOKEN_ID" ] || [ -z "$PACKER_TOKEN_SECRET" ]; then
        echo "Error: PACKER_TOKEN_ID and PACKER_TOKEN_SECRET are required when using --run-packer" >&2
        exit 1
    fi
fi

# Validate that Cloud-Init customization has at least one value to apply.
if [ "$CUSTOMIZE_CLOUDINIT" = true ] && [ -z "$CLOUDINIT_USER" ] && [ -z "$CLOUDINIT_PASSWORD" ] && [ -z "$CLOUDINIT_SSH_KEYS" ]; then
    echo "Error: --customize-cloudinit is set but no username, password, or SSH key was provided." >&2
    echo "Set --cloudinit-user, --cloudinit-password, --cloudinit-ssh-keys, or --cloudinit-ssh-key-file (or use --interactive)." >&2
    exit 1
fi

# Validate that SSH authentication is available for remote mode.
if [ "$DRY_RUN" = false ] && [ "$PROXMOX_IS_REMOTE" = true ] && [ -z "$SSH_PRIVATE_KEY_PATH" ] && [ -z "${PROXMOX_SSH_PASSWORD:-}" ]; then
    echo "Error: SSH authentication required for $PROXMOX_SSH_USER@$PROXMOX_HOST." >&2
    echo "Provide --proxmox-ssh-password or --ssh-private-key-path, or use --local." >&2
    exit 1
fi

# Validate that at least one distro is selected
if [ -z "$SELECTED_DISTROS" ]; then
    echo "Error: At least one distro must be selected" >&2
    echo "Use --interactive mode for guidance or set BUILD_DISTROS via CLI/config file" >&2
    exit 1
fi

# Display configuration
if [ "$ON_PROXMOX" = true ] && [ "$PROXMOX_IS_REMOTE" = false ]; then
    echo "Note: detected a Proxmox host - executing locally (no SSH)."
fi
# Build the summary as panel rows. Secrets are reported as "(set)" only - the
# password and key material themselves are never printed.
_summary_rows=()
_summary_row() { _summary_rows+=("$(printf '%-24s %s' "$1" "$2")"); }
_summary_row "Proxmox host" "$PROXMOX_HOST"
_summary_row "Proxmox SSH user" "$PROXMOX_SSH_USER"
_summary_row "Proxmox is remote" "$PROXMOX_IS_REMOTE"
_summary_row "Storage pool" "$PROXMOX_STORAGE"
_summary_row "Base VMID" "$VMID_BASE"
_summary_row "Selected distros" "$SELECTED_DISTROS"
_summary_row "Run Packer" "$RUN_PACKER"
_summary_row "Rebuild templates" "$REBUILD_TEMPLATES"
if [ "$RUN_PACKER" = true ]; then
    [ -n "$CUSTOM_PACKERFILE" ]       && _summary_row "Custom Packer template" "$CUSTOM_PACKERFILE"
    [ -n "$CUSTOM_ANSIBLE_PLAYBOOK" ] && _summary_row "Custom Ansible playbook" "$CUSTOM_ANSIBLE_PLAYBOOK"
    [ -n "$CUSTOM_ANSIBLE_VARFILE" ]  && _summary_row "Custom Ansible varfile" "$CUSTOM_ANSIBLE_VARFILE"
fi
_summary_row "Customize Cloud-Init" "$CUSTOMIZE_CLOUDINIT"
if [ "$CUSTOMIZE_CLOUDINIT" = true ]; then
    [ -n "$CLOUDINIT_USER" ]     && _summary_row "  Cloud-Init user" "$CLOUDINIT_USER"
    [ -n "$CLOUDINIT_PASSWORD" ] && _summary_row "  Cloud-Init password" "(set)"
    [ -n "$CLOUDINIT_SSH_KEYS" ] && _summary_row "  Cloud-Init SSH key(s)" "(set)"
fi
tui_panel "Build Configuration" "${_summary_rows[@]}"
echo ""

# --dry-run: show the resolved plan and exit before doing anything.
if [ "$DRY_RUN" = true ]; then
    echo "Planned templates (VMID base $VMID_BASE):"
    for distro_id in "${DISTRO_IDS[@]}"; do
        [[ " $SELECTED_DISTROS " == *" $distro_id "* ]] || continue
        offset="${DISTRO_OFFSET[$distro_id]}"
        staged_note=""
        is_staged "$distro_id" && staged_note="  [pre-staged - upstream image may not be published yet]"
        if [ "$RUN_PACKER" = true ]; then
            echo "  ${DISTRO_NAME[$distro_id]}: base $((VMID_BASE + offset)) -> Packer $((VMID_BASE + 100 + offset))${staged_note}"
        else
            echo "  ${DISTRO_NAME[$distro_id]}: $((VMID_BASE + offset))${staged_note}"
        fi
    done
    if [ "$CUSTOMIZE_CLOUDINIT" = true ]; then
        echo ""
        echo "Cloud-Init customization: enabled (baked into each base template)"
    fi
    echo ""
    echo "Dry run - no changes made."
    exit 0
fi

#####################################################################################
###################FUNCTIONS
#####################################################################################

#####################################################################################
################### PROXMOX SSH/SCP HELPERS
#####################################################################################

pact_ssh_init

# --- One run, one lock ---------------------------------------------------------------
# The whole run (template build AND the Packer phase) happens under ONE host-wide lock, so
# another PACT run on the same host can never delete or reuse VMs this run is working with.
#   remote: a dedicated ssh session on the host takes flock and keeps it for as long as this
#           client keeps the session's stdin open; if this client dies the lock is released
#           (after any running proxmox.sh has finished cleaning up).
#   local:  this process holds the flock directly.
# proxmox.sh is told (PACT_LOCK_HELD=1) that the lock is already held.
RUN_DIR="./$WORK_DIR_NAME"      # per-run working directory (local, or on the Proxmox host)
RUN_READY=false
LOCK_FD=""
LOCK_OUT_FD=""
LOCK_PID=""
LOCK_TMP=""

# Script run (bash -c) on the host by the lock-holding session. $1 = run directory,
# $2 = seconds to wait for the lock.
read -r -d '' REMOTE_LOCK_SCRIPT <<'EOS'
dir=$1; wait_s=$2
. "$dir/pact-common.sh" || exit 1
lockfile=$(pact_lock_file) || { echo "Error: no writable directory for the run lock" >&2; exit 1; }
exec 9>>"$lockfile" || exit 1
trap 'while :; do a=0; for f in "$dir"/run.*.pid; do [ -e "$f" ] || continue; p=$(cat "$f" 2>/dev/null); if [ -z "$p" ] || kill -0 "$p" 2>/dev/null; then a=1; fi; done; [ "$a" = 0 ] && break; sleep 1; done; rm -rf "$dir"' EXIT
if ! flock -n 9; then
    echo "Another PACT run holds the lock on this host; waiting for it to finish..." >&2
    flock -w "$wait_s" 9 || { echo "Error: timed out waiting for the other PACT run (lock: $lockfile)" >&2; exit 3; }
fi
echo PACT_LOCKED
cat >/dev/null
EOS

# Script run (bash -c) on the host for every proxmox.sh call: $1 = run directory, then the
# proxmox.sh arguments. The Cloud-Init values arrive on stdin (so they are not in any
# command line). Stdin then stays open for the whole call: when the client goes away it
# reaches end-of-file, and the watcher stops proxmox.sh, whose exit trap removes any VM
# it was still building.
read -r -d '' REMOTE_RUN_SCRIPT <<'EOS'
dir=$1; shift
IFS= read -r PACT_CI_USER_B64
IFS= read -r PACT_CI_PASSWORD_B64
IFS= read -r PACT_CI_SSHKEYS_B64
export PACT_CI_USER_B64 PACT_CI_PASSWORD_B64 PACT_CI_SSHKEYS_B64
exec 3<&0
pidf="$dir/run.$$.pid"
log="$dir/run.$$.log"
: > "$pidf"
: > "$log"
# proxmox.sh runs in its own session and process group, writing to a log on the host rather
# than to this ssh channel, so a vanished client cannot kill it (or its exit handler) with a
# broken pipe. The pid file holds the group id.
setsid -w bash -c 'echo $$ > "$0"; exec "$@"' "$pidf" "$dir/proxmox.sh" "$@" </dev/null >"$log" 2>&1 &
spid=$!
# Relay the log to the client for as long as proxmox.sh runs; if the channel is gone this
# simply stops.
tail -n +1 -f -s 0.2 --pid="$spid" "$log" 2>/dev/null &
tpid=$!
# When the client goes away, stdin reaches end-of-file: stop the whole group (curl,
# virt-customize, qm ...); proxmox.sh's exit handler then removes the VM it was building.
( cat <&3 >/dev/null 2>&1
  for _ in $(seq 1 50); do [ -s "$pidf" ] && break; sleep 0.1; done
  [ -s "$pidf" ] && kill -TERM -- "-$(cat "$pidf")" 2>/dev/null ) >/dev/null 2>&1 &
wait "$spid"
rc=$?
wait "$tpid" 2>/dev/null
rm -f "$pidf" "$log"
exit "$rc"
EOS

# Prepare the per-run directory (proxmox.sh + pact-common.sh) and take the lock.
setup_run() {
    local wait_s=$(( ${PACT_LOCK_TIMEOUT:-3600} ))
    if [ "$PROXMOX_IS_REMOTE" = true ]; then
        # The files are copied from this checkout (or bootstrap directory), never fetched
        # from a moving ref, so the host runs exactly the version this build.sh belongs to.
        pve_run mkdir -p "$RUN_DIR" || return 1
        RUN_READY=true
        pve_scp "$SCRIPT_DIR/proxmox.sh" "$RUN_DIR/" || return 1
        pve_scp "$SCRIPT_DIR/pact-common.sh" "$RUN_DIR/" || return 1
        pve_run chmod +x "$RUN_DIR/proxmox.sh" || return 1
        LOCK_TMP="$(mktemp -d)" || return 1
        mkfifo "$LOCK_TMP/in" "$LOCK_TMP/out" || return 1
        pve_run bash -c "$REMOTE_LOCK_SCRIPT" pact-lock "$RUN_DIR" "$wait_s" < "$LOCK_TMP/in" > "$LOCK_TMP/out" &
        LOCK_PID=$!
        exec {LOCK_FD}> "$LOCK_TMP/in"
        exec {LOCK_OUT_FD}< "$LOCK_TMP/out"
        local line=""
        if ! read -r -t $((wait_s + 60)) -u "$LOCK_OUT_FD" line || [ "$line" != PACT_LOCKED ]; then
            echo "Error: could not take the run lock on $PROXMOX_HOST." >&2
            return 1
        fi
    else
        mkdir -p "$RUN_DIR" || return 1
        RUN_READY=true
        cp "$SCRIPT_DIR/proxmox.sh" "$SCRIPT_DIR/pact-common.sh" "$RUN_DIR/" || return 1
        chmod +x "$RUN_DIR/proxmox.sh"
        local lockfile
        lockfile="$(pact_lock_file)" || { echo "Error: no writable directory for the run lock." >&2; return 1; }
        exec {LOCK_FD}>> "$lockfile" || return 1
        if ! flock -n "$LOCK_FD"; then
            echo "Another PACT run holds the lock on this host; waiting for it to finish..." >&2
            flock -w "$wait_s" "$LOCK_FD" || { echo "Error: timed out waiting for the other PACT run (lock: $lockfile)" >&2; return 1; }
        fi
    fi
}

# Release the lock and remove the per-run directory (also the EXIT trap's job).
release_run() {
    pve_stream_close
    if [ -n "$LOCK_FD" ]; then
        exec {LOCK_FD}>&-
        LOCK_FD=""
    fi
    if [ -n "$LOCK_PID" ]; then
        # The lock session ends on end-of-file, waits for any proxmox.sh still cleaning up,
        # removes the run directory and exits.
        # Bounded: it also waits for a still-running proxmox.sh on the host, which can take a
        # while; past the limit the session is left to finish on its own.
        local _i
        for ((_i = 0; _i < ${PACT_RELEASE_WAIT:-900}; _i++)); do
            kill -0 "$LOCK_PID" 2>/dev/null || break
            sleep 1
        done
        kill -0 "$LOCK_PID" 2>/dev/null || wait "$LOCK_PID" 2>/dev/null
        LOCK_PID=""
    fi
    [ -n "$LOCK_OUT_FD" ] && { exec {LOCK_OUT_FD}<&-; LOCK_OUT_FD=""; }
    [ -n "$LOCK_TMP" ] && { rm -rf "$LOCK_TMP"; LOCK_TMP=""; }
    if [ "$RUN_READY" = true ]; then
        RUN_READY=false
        if [ "$PROXMOX_IS_REMOTE" = true ]; then
            pve_run rm -rf "$RUN_DIR" >/dev/null 2>&1 || true
        else
            rm -rf "$RUN_DIR"
        fi
    fi
    return 0
}

# Run proxmox.sh from the per-run directory with the given arguments and return its exit
# status. $1 = "build" (the Cloud-Init values travel along) or "aux" (Packer-phase helper
# calls). Remotely, the call is streamed so that if this client disappears the host side
# stops proxmox.sh, which then removes the VM it was still building.
run_proxmox_sh() {
    local kind="$1"; shift
    local preamble=""
    if [ "$PROXMOX_IS_REMOTE" = true ]; then
        if [ "$kind" = build ]; then
            printf -v preamble '%s\n%s\n%s\n' "$CI_USER_B64" "$CI_PASSWORD_B64" "$CI_SSHKEYS_B64"
        else
            preamble=$'\n\n\n'
        fi
        pve_stream "$preamble" env "PACT_RUN_ID=$PACT_RUN_ID" PACT_LOCK_HELD=1 \
            bash -c "$REMOTE_RUN_SCRIPT" pact-run "$RUN_DIR" "$@"
        return $?
    fi
    if [ "$kind" = build ]; then
        PACT_RUN_ID="$PACT_RUN_ID" PACT_LOCK_HELD=1 \
            PACT_CI_USER_B64="$CI_USER_B64" PACT_CI_PASSWORD_B64="$CI_PASSWORD_B64" PACT_CI_SSHKEYS_B64="$CI_SSHKEYS_B64" \
            "$RUN_DIR/proxmox.sh" "$@" < /dev/null
    else
        PACT_RUN_ID="$PACT_RUN_ID" PACT_LOCK_HELD=1 "$RUN_DIR/proxmox.sh" "$@" < /dev/null
    fi
}

#####################################################################################
################### HELPER FUNCTION FOR URL/PATH RESOLUTION
#####################################################################################

# (URL-download temp files are cleaned by the top-level cleanup()/EXIT trap.)

# Resolve a file reference that can be either a URL or a local path.
# For a URL it downloads to a temp file (tracked in PACT_TMP_FILES for cleanup); for a
# local path it validates the file exists. On success it sets the global RESOLVED_FILE
# to the usable local path and returns 0; on failure it prints an error and returns 1.
# Call it directly (not via $(...)) so RESOLVED_FILE and PACT_TMP_FILES persist.
resolve_file_reference() {
    local ref="$1"
    local name="$2"  # For error messages

    if [[ "$ref" =~ ^https?:// ]]; then
        # It's a URL - download it to a temp file
        local safe_name="${name// /-}"
        local temp_file="/tmp/pact_${safe_name}_$$_${RANDOM}.tmp"
        echo "Downloading $name from URL: $ref" >&2

        if ! command -v curl &> /dev/null; then
            echo "Error: curl is required to download $name from a URL" >&2
            return 1
        fi
        if ! curl -fsSL -o "$temp_file" "$ref"; then
            echo "Error: Failed to download $name from $ref" >&2
            return 1
        fi

        PACT_TMP_FILES+=("$temp_file")
        RESOLVED_FILE="$temp_file"
    else
        # It's a local path - validate it exists
        if [ ! -f "$ref" ]; then
            echo "Error: $name not found at path: $ref" >&2
            return 1
        fi
        RESOLVED_FILE="$ref"
    fi
}

#Function to customize selected distros with Packer.
start_packer() {
    # Resolve the Packer template and Ansible files ONCE (downloading any URLs a single
    # time) and initialize Packer once, then reuse them for every selected distro instead
    # of re-downloading / re-initializing per VM.
    local packerfile="${CUSTOM_PACKERFILE:-$REPO_DIR/Packer/Templates/universal.pkr.hcl}"
    local ansiblefile="${CUSTOM_ANSIBLE_PLAYBOOK:-$REPO_DIR/Ansible/Playbooks/image_customizations.yml}"
    local ansiblevarfile="${CUSTOM_ANSIBLE_VARFILE:-$REPO_DIR/Ansible/Variables/vars.yml}"

    resolve_file_reference "$packerfile" "Packer template" || return 1
    packerfile="$RESOLVED_FILE"
    resolve_file_reference "$ansiblefile" "Ansible playbook" || return 1
    ansiblefile="$RESOLVED_FILE"
    resolve_file_reference "$ansiblevarfile" "Ansible variables file" || return 1
    ansiblevarfile="$RESOLVED_FILE"

    if ! packer init "$packerfile"; then
        echo "Error: Packer init failed" >&2
        return 1
    fi

    # Iterate through selected distros, reusing the resolved files.
    for distro_id in "${DISTRO_IDS[@]}"; do
        # Check if this distro was selected
        if [[ " $SELECTED_DISTROS " != *" $distro_id "* ]]; then
            continue
        fi

        local offset="${DISTRO_OFFSET[$distro_id]}"
        local base_vmid=$((VMID_BASE + offset))
        local vmid=$((base_vmid + 100))
        packer_build "$distro_id" "$vmid" "$base_vmid" "${DISTRO_NAME[$distro_id]}" \
            "$packerfile" "$ansiblefile" "$ansiblevarfile" || return 1
    done
}

# Remove the intermediate base template once its Packer template is in place. The removal
# is done by proxmox.sh, which only removes a VM tagged pact-intermediate by this very run.
destroy_intermediate() {
    local vmid="$1"
    echo "  Destroying intermediate VMID $vmid..."
    run_proxmox_sh aux "--destroy-intermediate=$vmid" \
        || echo "Warning: intermediate VMID $vmid was not removed; the next run replaces it automatically." >&2
}

# True when the Packer template file $1 declares variable $2.
packerfile_declares() {
    grep -Eq "^[[:space:]]*variable[[:space:]]+\"$2\"" "$1"
}

#Function that runs a single Packer build with the already-resolved files.
#
# The build runs at a temporary VMID (see pact-common.sh); only when it succeeds is it moved
# into the final VMID (replacing any existing template there). A failed Packer build
# therefore never touches the existing template, and a failed run leaves behind only the
# base template, which carries the pact-intermediate tag so the next run replaces it
# instead of failing on it.
packer_build() {
    local distro_id="$1"
    local vmid="$2"
    local base_vmid="$3"
    local distro_name="$4"
    local packerfile="$5"
    local ansiblefile="$6"
    local ansiblevarfile="$7"
    local temp_vmid
    temp_vmid="$(pact_temp_vmid "$vmid")"

    # The default template clones the base template by VMID (names aren't unique in
    # Proxmox). Packer rejects -var for an undeclared variable, so only pass it to
    # templates that declare it (custom Packer files may still clone by name).
    local -a extra_vars=()
    if packerfile_declares "$packerfile" clone_vm_id; then
        extra_vars+=(-var "clone_vm_id=$base_vmid")
    fi
    # Ownership tags for the VM Packer creates, so an interrupted run's leftover can be
    # recognised. A custom template without this variable is tagged after the build instead.
    if packerfile_declares "$packerfile" vm_tags; then
        extra_vars+=(-var "vm_tags=${PACT_TAG};${PACT_TAG_RUN_PREFIX}${PACT_RUN_ID}")
    fi

    # Secrets go to Packer through PKR_VAR_* environment variables (set only inside the
    # subshell below), never on the command line where `ps` could show them. Packer silently
    # ignores PKR_VAR_* for variables a template does not declare, so for a custom template
    # that declares different ones fall back to -var (visible in `ps`) with a warning.
    local -a pk_env=()
    if packerfile_declares "$packerfile" proxmox_api_token_id && packerfile_declares "$packerfile" proxmox_api_token_secret; then
        pk_env+=("PKR_VAR_proxmox_api_token_id=$PACKER_TOKEN_ID" "PKR_VAR_proxmox_api_token_secret=$PACKER_TOKEN_SECRET")
    else
        echo "Warning: $packerfile does not declare proxmox_api_token_id/proxmox_api_token_secret; passing the token with -var (visible in the process list)." >&2
        extra_vars+=(-var "proxmox_api_token_id=$PACKER_TOKEN_ID" -var "proxmox_api_token_secret=$PACKER_TOKEN_SECRET")
    fi
    if [ "$PACKER_VERIFY_TLS" = true ]; then
        if packerfile_declares "$packerfile" proxmox_insecure_skip_tls_verify; then
            pk_env+=("PKR_VAR_proxmox_insecure_skip_tls_verify=false")
        else
            echo "Warning: $packerfile does not declare proxmox_insecure_skip_tls_verify; --packer-verify-tls has no effect on it." >&2
        fi
    fi

    # Free the temporary VMID (removes a leftover PACT temporary VM from an earlier run).
    if ! run_proxmox_sh aux "--discard-temp=$vmid"; then
        echo "Error: temporary VMID $temp_vmid is not available for the Packer build of $distro_name" >&2
        return 1
    fi

    if ! (
        for _kv in ${pk_env[@]+"${pk_env[@]}"}; do export "${_kv?}"; done
        packer build \
            -var "proxmox_target_node=$PROXMOX_TARGET_NODE" \
            -var "proxmox_api_url=https://${PROXMOX_HOST}:8006/api2/json" \
            -var "vmid=$temp_vmid" \
            -var "proxmox_storage=$PROXMOX_STORAGE" \
            -var "distro=$distro_id" \
            -var "ansible_playbook=$ansiblefile" \
            -var "ansible_varfile=$ansiblevarfile" \
            ${extra_vars[@]+"${extra_vars[@]}"} \
            "$packerfile"
    ); then
        echo "Error: Packer build failed for $distro_name; the existing template at VMID $vmid (if any) is untouched." >&2
        run_proxmox_sh aux "--discard-temp=$vmid" || echo "Warning: could not remove temporary VMID $temp_vmid; it is removed automatically by the next run." >&2
        return 1
    fi

    if ! run_proxmox_sh aux "--promote-from=$temp_vmid" "--promote-to=$vmid"; then
        echo "Error: could not move the Packer template for $distro_name into VMID $vmid (see the message above)." >&2
        return 1
    fi

    # The base template was only an input for this build.
    destroy_intermediate "$base_vmid"
}

# Detect the distribution of the runner
if [ -f /etc/os-release ]; then
    # shellcheck source=/dev/null
    . /etc/os-release
    OS=$ID
else
    echo "Unsupported distribution"
    exit 1
fi

#####################################################################################
###################REQUIREMENTS
#####################################################################################

# Install the given packages that aren't already on PATH (command name == package name
# for everything we need here, which avoids dpkg/rpm substring false positives).
install_pkgs() {
    local want=("$@") missing=() pkg
    for pkg in "${want[@]}"; do
        command -v "$pkg" &>/dev/null || missing+=("$pkg")
    done
    [ "${#missing[@]}" -eq 0 ] && return 0
    echo "Installing on $(hostname): ${missing[*]}"
    case "$OS" in
        ubuntu|debian) sudo apt-get update >/dev/null 2>&1; sudo apt-get install -y "${missing[@]}" ;;
        centos|rocky|almalinux|fedora|rhel) sudo dnf install -y "${missing[@]}" ;;
        opensuse|sles) sudo zypper install -y "${missing[@]}" ;;
        *) echo "Error: unsupported distribution '$OS'; install manually: ${missing[*]}" >&2; return 1 ;;
    esac || { echo "Error: failed to install: ${missing[*]}" >&2; return 1; }
}

# Report a key created by generate_ssh_key, and do the deferred .ppk conversion (deferred
# so install_pkgs is available for putty-tools). Called at the very end of the run so the
# paths are the last thing on screen instead of being buried under the build output.
report_generated_key() {
    [ -z "$GENERATED_KEY_PATH" ] && return 0

    if [ "$WANT_PPK" = true ]; then
        if ! command -v puttygen &>/dev/null; then
            echo "Installing putty-tools for the .ppk conversion ..."
            install_pkgs putty-tools >/dev/null 2>&1 || true
        fi
        if command -v puttygen &>/dev/null; then
            if puttygen "$GENERATED_KEY_PATH" -O private -o "$GENERATED_KEY_PATH.ppk" 2>/dev/null; then
                chmod 600 "$GENERATED_KEY_PATH.ppk"
                GENERATED_PPK_PATH="$GENERATED_KEY_PATH.ppk"
            else
                echo "Warning: puttygen could not convert the key; skipping the .ppk file." >&2
            fi
        else
            echo "Warning: puttygen unavailable (install putty-tools); skipping the .ppk file." >&2
        fi
    fi

    echo ""
    echo "=== SSH key for Cloud-Init ==="
    echo "  Private key : $GENERATED_KEY_PATH"
    echo "  Public key  : $GENERATED_KEY_PATH.pub"
    [ -n "$GENERATED_PPK_PATH" ] && echo "  PuTTY key   : $GENERATED_PPK_PATH"
    # Kept in a variable rather than inline: a ${VAR:-default} containing an apostrophe
    # inside a double-quoted string is a bash quoting trap.
    local login_user="$CLOUDINIT_USER"
    [ -z "$login_user" ] && login_user="<image default user>"

    echo ""
    echo "  The public key is baked into the templates. Once a VM cloned from one has an IP:"
    echo "    ssh -i $GENERATED_KEY_PATH $login_user@<vm-ip>"
    echo ""
    echo "  Keep the private key safe - anything cloned from these templates trusts it."

    if [ "$PRINT_PRIVATE_KEY" = true ]; then
        echo ""
        echo "  Private key follows. It stays in this terminal scrollback:"
        echo ""
        cat "$GENERATED_KEY_PATH"
    fi
}

# Warn (and, on a TTY, confirm) before installing tooling on what looks like a Proxmox host.
warn_local_install() {
    [ "$ON_PROXMOX" != true ] && return 0
    echo "Warning: this appears to be your Proxmox host. Installing $* here is NOT recommended;" >&2
    echo "         prefer running build.sh from a separate management machine." >&2
    if [ -t 0 ]; then
        read -p "Continue installing on the Proxmox host anyway? (y/N): " -r _ok
        [[ "$_ok" =~ ^[Yy]$ ]] || { echo "Aborted." >&2; exit 1; }
    fi
}

# For remote password auth we need sshpass just to reach the host. Install that first (it's
# tiny) so the connectivity preflight below runs before the heavier toolchain / downloads.
if [ "$PROXMOX_IS_REMOTE" = true ] && [ -z "$SSH_PRIVATE_KEY_PATH" ] && ! command -v sshpass &>/dev/null; then
    warn_local_install "sshpass"
    install_pkgs sshpass || exit 1
    command -v sshpass &>/dev/null || { echo "Error: sshpass is required for password auth but is not installed." >&2; exit 1; }
fi

# Preflight: confirm we can reach Proxmox and that 'qm' exists BEFORE installing the build
# toolchain or downloading any images, so a bad host/credentials/target fails in seconds.
if [ "$PROXMOX_IS_REMOTE" = true ]; then
    echo "Checking connectivity to $PROXMOX_SSH_USER@$PROXMOX_HOST ..."
    if ! _pf_err="$(pve_ssh 'command -v qm >/dev/null 2>&1' 2>&1)"; then
        [ -n "$_pf_err" ] && echo "$_pf_err" >&2
        echo "Error: cannot reach $PROXMOX_SSH_USER@$PROXMOX_HOST over SSH, or 'qm' is not available there." >&2
        echo "Check the hostname/credentials and that the target is a Proxmox host." >&2
        pact_hostkey_hint "$_pf_err"
        exit 1
    fi
    echo "Connected to Proxmox ('qm' found)."
    _q_storage="$(pact_shquote "$PROXMOX_STORAGE")"
    if pve_ssh "command -v pvesm >/dev/null 2>&1 && ! pvesm status --storage $_q_storage >/dev/null 2>&1"; then
        echo "Warning: storage pool '$PROXMOX_STORAGE' was not found on the Proxmox host; the build may fail." >&2
    fi
else
    if ! command -v qm &>/dev/null; then
        echo "Error: running locally but 'qm' was not found - is this a Proxmox host?" >&2
        echo "Use the SSH options (e.g. --proxmox-host=...) to target a remote Proxmox instead." >&2
        exit 1
    fi
    if command -v pvesm >/dev/null 2>&1 && ! pvesm status --storage "$PROXMOX_STORAGE" >/dev/null 2>&1; then
        echo "Warning: storage pool '$PROXMOX_STORAGE' was not found; the build may fail." >&2
    fi
fi

# Install the (heavier) Packer/Ansible toolchain now that connectivity is confirmed.
if [ "$RUN_PACKER" = true ]; then
    warn_local_install "Packer and Ansible"
    install_pkgs unzip git curl ansible || exit 1
fi

# Install Packer only if --run-packer option is enabled (regardless of local or remote)
if [ "$RUN_PACKER" = true ]; then
    # Keep this in sync with .github/workflows/ci.yml (the setup-packer version) so the
    # template is built with the same Packer that CI validates it against.
    PACKER_VERSION="1.16.3"
    if ! command -v packer &> /dev/null; then
        echo "Packer is not installed. Installing Packer ${PACKER_VERSION}..."
        packer_zip="packer_${PACKER_VERSION}_linux_amd64.zip"
        # Download and unpack in a temp dir so the archive's other files (LICENSE.txt, etc.)
        # never land in the working directory/repo; only the packer binary is installed.
        _pkdir="$(mktemp -d)"
        if ! curl -fSL -o "$_pkdir/$packer_zip" "https://releases.hashicorp.com/packer/${PACKER_VERSION}/${packer_zip}"; then
            echo "Error: Failed to download Packer ${PACKER_VERSION}" >&2
            rm -rf "$_pkdir"
            exit 1
        fi
        unzip -o -q "$_pkdir/$packer_zip" -d "$_pkdir"
        sudo mv "$_pkdir/packer" /usr/local/bin/
        rm -rf "$_pkdir"
        echo "Packer ${PACKER_VERSION} installed successfully."
    else
        echo "Packer is already installed."
    fi
fi

#####################################################################################
################### MAIN
#####################################################################################

# Base64-encode the Cloud-Init password/SSH keys once (empty strings encode to empty, so
# this is safe to compute unconditionally). Handed to proxmox.sh via env vars rather than
# CLI args so arbitrary content (spaces, newlines, quotes) survives the SSH command line
# intact and isn't exposed in `ps` output on the Proxmox host.
CI_USER_B64="" CI_PASSWORD_B64="" CI_SSHKEYS_B64=""
# The Cloud-Init password is hashed here (SHA-512 crypt, password on stdin, never on a
# command line) so only the hash is sent to the host and stored by Proxmox. A value that
# already is a crypt hash (Proxmox's own pattern) is passed through unchanged.
if [ "$CUSTOMIZE_CLOUDINIT" = true ] && [ -n "$CLOUDINIT_PASSWORD" ] && ! [[ "$CLOUDINIT_PASSWORD" =~ $PACT_RE_CRYPT_HASH ]]; then
    if ! command -v openssl >/dev/null 2>&1; then
        echo "Error: openssl is required to hash the Cloud-Init password (install openssl, or use SSH keys instead)." >&2
        exit 1
    fi
    if ! CLOUDINIT_PASSWORD="$(printf '%s' "$CLOUDINIT_PASSWORD" | openssl passwd -6 -stdin)" || [ -z "$CLOUDINIT_PASSWORD" ]; then
        echo "Error: could not hash the Cloud-Init password." >&2
        exit 1
    fi
fi
if [ "$CUSTOMIZE_CLOUDINIT" = true ]; then
    CI_USER_B64="$(printf '%s' "$CLOUDINIT_USER" | base64 | tr -d '\n')"
    CI_PASSWORD_B64="$(printf '%s' "$CLOUDINIT_PASSWORD" | base64 | tr -d '\n')"
    CI_SSHKEYS_B64="$(printf '%s' "$CLOUDINIT_SSH_KEYS" | base64 | tr -d '\n')"
fi

# Arguments for proxmox.sh. Built once here rather than per-branch: remote and local mode
# pass an identical argument list (they differ only in how the script is delivered and
# invoked), so keeping a single copy means a new flag can't be added to one path and
# silently forgotten on the other.
PROXMOX_SCRIPT_ARGS=("--vmid-base=$VMID_BASE" "--proxmox-storage=$PROXMOX_STORAGE")

# Add rebuild flag if enabled
if [ "$REBUILD_TEMPLATES" = true ]; then
    PROXMOX_SCRIPT_ARGS+=("--rebuild-templates")
fi

# Add run-packer flag if Packer will be run
if [ "$RUN_PACKER" = true ]; then
    PROXMOX_SCRIPT_ARGS+=("--run-packer")
fi

# Add customize-cloudinit flag if enabled (values travel via the PACT_CI_*_B64 env vars)
if [ "$CUSTOMIZE_CLOUDINIT" = true ]; then
    PROXMOX_SCRIPT_ARGS+=("--customize-cloudinit")
fi

# Image checksum verification is on by default in proxmox.sh; only pass the opt-out.
if [ "$SKIP_CHECKSUM_VERIFY" = true ]; then
    PROXMOX_SCRIPT_ARGS+=("--skip-checksum-verify")
fi

# Add build list to arguments
if [ -n "$BUILD_DISTROS" ]; then
    PROXMOX_SCRIPT_ARGS+=("--build=$BUILD_DISTROS")
fi

# Run proxmox.sh to create templates (SSH to remote or run locally)
if [ "$PROXMOX_IS_REMOTE" = true ]; then
    # Verify the private key file exists when key auth is requested.
    if [ -n "$SSH_PRIVATE_KEY_PATH" ]; then
        if [ ! -f "$SSH_PRIVATE_KEY_PATH" ]; then
            echo "Private key file not found: $SSH_PRIVATE_KEY_PATH" >&2
            exit 1
        fi
        echo "Starting build using public key authentication"
    else
        echo "Starting build using password authentication"
    fi
else
    echo "Running proxmox.sh locally..."
fi

# Per-run directory on the host (or here) holding proxmox.sh + pact-common.sh, and the lock
# that is held until the very end of the run.
if ! setup_run; then
    echo "Error: could not prepare the run on $([ "$PROXMOX_IS_REMOTE" = true ] && echo "$PROXMOX_HOST" || echo "this host")." >&2
    exit 1
fi

run_proxmox_sh build "${PROXMOX_SCRIPT_ARGS[@]}"
proxmox_exit=$?
if [ "$proxmox_exit" -ne 0 ]; then
    if [ "$PROXMOX_IS_REMOTE" = true ]; then
        echo "Error: template creation on the Proxmox host failed (exit $proxmox_exit). Aborting." >&2
    else
        echo "Error: template creation failed (exit $proxmox_exit). Aborting." >&2
    fi
    exit 1
fi

# Run Packer if enabled
if [ "$RUN_PACKER" = true ]; then
    echo "Running Packer builds..."
    if ! start_packer; then
        echo "Error: Packer build failed" >&2
        exit 1
    fi
else
    echo "Packer builds skipped"
fi

echo ""
echo "=== Build Complete ==="
echo "Template build process finished successfully!"

report_generated_key
