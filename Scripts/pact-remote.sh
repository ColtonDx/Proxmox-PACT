#!/bin/bash

################################################################################
# Transport helpers for build.sh: ssh/scp to the Proxmox host with trust-on-first-use
# host keys, passwords through sshpass -e, and shell-quoted remote commands.
#
# Expects these variables from the caller: PROXMOX_SSH_USER, PROXMOX_HOST,
# PROXMOX_SSH_PASSWORD, SSH_PRIVATE_KEY_PATH, SSH_KNOWN_HOSTS_PATH. Requires
# pact-common.sh (pact_shquote) to be sourced first. Sourcing has no side effects.
################################################################################

# Build the ssh/scp options. Host keys are trusted on first use (accept-new): an unknown
# host is added to known_hosts, a CHANGED key is refused. The user's ~/.ssh/known_hosts is
# used unless SSH_KNOWN_HOSTS_PATH names another file.
pact_ssh_init() {
    SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
    [ -n "${SSH_KNOWN_HOSTS_PATH:-}" ] && SSH_OPTS+=(-o "UserKnownHostsFile=$SSH_KNOWN_HOSTS_PATH")
    [ -n "${SSH_PRIVATE_KEY_PATH:-}" ] && SSH_OPTS=(-i "$SSH_PRIVATE_KEY_PATH" "${SSH_OPTS[@]}")
    return 0
}

# Run a command on the Proxmox host over SSH, using key or password auth automatically.
# The arguments are joined by ssh into ONE string that the remote shell parses, so callers
# must pass either a complete shell snippet as a single argument or use pve_run, which
# quotes every word. With no arguments ssh runs the login shell reading commands from stdin.
# The password goes to sshpass through the SSHPASS variable (sshpass -e), set only for that
# one command: it never appears on a command line.
pve_ssh() {
    # shellcheck disable=SC2029  # the remote command is meant to be expanded here, already quoted by the caller
    if [ -n "${SSH_PRIVATE_KEY_PATH:-}" ]; then
        ssh "${SSH_OPTS[@]}" "$PROXMOX_SSH_USER@$PROXMOX_HOST" "$@"
    else
        SSHPASS="$PROXMOX_SSH_PASSWORD" sshpass -e ssh "${SSH_OPTS[@]}" "$PROXMOX_SSH_USER@$PROXMOX_HOST" "$@"
    fi
}

# Run a command with arguments on the Proxmox host; every word is single-quoted
# (POSIX-safe, so it does not matter which shell the remote login uses) and the remote
# shell sees exactly the arguments given here, nothing re-parsed.
pve_run() {
    local cmd="" w
    for w in "$@"; do
        cmd+="$(pact_shquote "$w") "
    done
    pve_ssh "$cmd"
}

# Copy a local file to the Proxmox host over SCP (key or password auth).
pve_scp() {
    local src="$1" dest="$2"
    if [ -n "${SSH_PRIVATE_KEY_PATH:-}" ]; then
        scp "${SSH_OPTS[@]}" "$src" "$PROXMOX_SSH_USER@$PROXMOX_HOST:$dest"
    else
        SSHPASS="$PROXMOX_SSH_PASSWORD" sshpass -e scp "${SSH_OPTS[@]}" "$src" "$PROXMOX_SSH_USER@$PROXMOX_HOST:$dest"
    fi
}

# Print a hint when ssh output ($1) shows a host key problem.
pact_hostkey_hint() {
    case "$1" in
        *"Host key verification failed"* | *"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
            echo "Hint: the Proxmox host's SSH key does not match the one on record. If the host was reinstalled on purpose," >&2
            echo "      remove the old entry with: ssh-keygen -R ${PROXMOX_HOST}${SSH_KNOWN_HOSTS_PATH:+ -f $SSH_KNOWN_HOSTS_PATH}" >&2
            echo "      Otherwise do not continue: this may not be your Proxmox host." >&2
            ;;
    esac
}

# Run a command on the Proxmox host (like pve_run), feeding it the text $1 on stdin and
# then KEEPING STDIN OPEN until the command finishes. If this client goes away (killed,
# network drop), the remote side sees end-of-file on its stdin and can clean up and stop;
# see the wrapper in build.sh. Returns the remote exit status.
PVE_STREAM_FD=""
PVE_STREAM_DIR=""
pve_stream() {
    local preamble="$1" pid rc
    shift
    PVE_STREAM_DIR="$(mktemp -d)" || return 1
    if ! mkfifo "$PVE_STREAM_DIR/in"; then
        rm -rf "$PVE_STREAM_DIR"
        PVE_STREAM_DIR=""
        return 1
    fi
    pve_run "$@" < "$PVE_STREAM_DIR/in" &
    pid=$!
    exec {PVE_STREAM_FD}> "$PVE_STREAM_DIR/in"
    printf '%s' "$preamble" >&"$PVE_STREAM_FD"
    wait "$pid"
    rc=$?
    pve_stream_close
    return "$rc"
}

# Close the stream's stdin (the host side then sees end-of-file) and remove its fifo.
# Also called by build.sh's exit handler so an interrupted run closes it promptly.
pve_stream_close() {
    if [ -n "$PVE_STREAM_FD" ]; then
        exec {PVE_STREAM_FD}>&-
        PVE_STREAM_FD=""
    fi
    if [ -n "$PVE_STREAM_DIR" ]; then
        rm -rf "$PVE_STREAM_DIR"
        PVE_STREAM_DIR=""
    fi
    return 0
}
