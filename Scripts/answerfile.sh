#!/bin/bash

################################################################################
# Answerfile loader
#
# Answerfiles (and .env.local) are DATA, never code: this file is read line by
# line and is never sourced or evaluated. Accepted lines:
#
#   KEY=value            optional leading "export ", optional surrounding spaces
#   KEY="value"          one level of matching single or double quotes is removed
#   KEY=value  # note    a trailing comment after whitespace is ignored
#   # comment            and blank lines
#
# Values are taken literally: no $VAR expansion, no command substitution, no
# backslash processing. Only the keys in PACT_ANSWERFILE_KEYS are applied; other
# keys produce a warning and are ignored. Any other line is an error.
#
# Usage: load_answerfile PATH   (returns 1 on a malformed line or unreadable file)
################################################################################

# Variables build.sh reads from an answerfile (each has a PACT_* env counterpart).
PACT_ANSWERFILE_KEYS=(
    RUN_PACKER REBUILD_TEMPLATES INTERACTIVE_MODE SSH_PRIVATE_KEY_PATH
    PROXMOX_IS_REMOTE CUSTOM_PACKERFILE CUSTOM_ANSIBLE_PLAYBOOK
    CUSTOM_ANSIBLE_VARFILE BUILD_DISTROS PACKER_TOKEN_ID PACKER_TOKEN_SECRET
    PROXMOX_HOST PROXMOX_SSH_USER PROXMOX_SSH_PASSWORD PROXMOX_STORAGE
    PROXMOX_TARGET_NODE VMID_BASE SKIP_CHECKSUM_VERIFY CUSTOMIZE_CLOUDINIT
    CLOUDINIT_USER CLOUDINIT_PASSWORD CLOUDINIT_SSH_KEYS CLOUDINIT_SSH_KEY_FILE
    SSH_KNOWN_HOSTS_PATH PACKER_VERIFY_TLS
)

load_answerfile() {
    local file="$1" line key value lineno=0 rc=0 allowed k
    local re_line='^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$'
    local re_dq_clean='^"([^"]*)"[[:space:]]*(#.*)?$'
    local re_dq_full='^"(.*)"[[:space:]]*$'
    local re_sq_clean="^'([^']*)'[[:space:]]*(#.*)?\$"
    local re_sq_full="^'(.*)'[[:space:]]*\$"
    local re_bare='^([^[:space:]"'"'"']*)([[:space:]]+#.*|[[:space:]]*)$'

    if [ ! -r "$file" ]; then
        echo "Error: cannot read answerfile: $file" >&2
        return 1
    fi

    while IFS= read -r line || [ -n "$line" ]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"
        # Blank lines and full-line comments.
        if [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]]; then
            continue
        fi
        if ! [[ "$line" =~ $re_line ]]; then
            echo "Error: $file:$lineno: not a KEY=value line" >&2
            rc=1
            continue
        fi
        key="${BASH_REMATCH[2]}"
        value="${BASH_REMATCH[3]}"
        # Drop whitespace after the = sign.
        value="${value#"${value%%[![:space:]]*}"}"

        if [[ "$value" =~ $re_dq_clean ]] || [[ "$value" =~ $re_dq_full ]]; then
            value="${BASH_REMATCH[1]}"
        elif [[ "$value" =~ $re_sq_clean ]] || [[ "$value" =~ $re_sq_full ]]; then
            value="${BASH_REMATCH[1]}"
        elif [[ "$value" =~ $re_bare ]]; then
            value="${BASH_REMATCH[1]}"
        else
            echo "Error: $file:$lineno: cannot parse the value for $key (quote it, or check for stray quotes/spaces)" >&2
            rc=1
            continue
        fi

        allowed=false
        for k in "${PACT_ANSWERFILE_KEYS[@]}"; do
            if [ "$k" = "$key" ]; then allowed=true; break; fi
        done
        if [ "$allowed" = false ]; then
            echo "Warning: $file:$lineno: ignoring unknown setting $key" >&2
            continue
        fi
        printf -v "$key" "%s" "$value"
    done < "$file"
    return "$rc"
}
