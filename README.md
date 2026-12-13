# Proxmox-PACT — Packer Ansible CloudInit Templates

<img src="Images/Logo.jpg" alt="Application Logo" width="200"/>

Proxmox-PACT builds a set of ready-to-use Linux VM templates on your Proxmox
instance from a range of distros and versions. Every template is preconfigured
for **Cloud-Init** (resize disks, set users/passwords, inject SSH keys from the
Proxmox UI) and ships with **qemu-guest-agent** so Proxmox can talk to the VM
cleanly. Optionally, **Packer + Ansible** generalize and customize the images —
and you can supply your own playbooks to make them yours.

> Disclaimer: AI tools helped generate some functionality; the core scripts are
> refinements of earlier scripts I wrote.

[![Support](https://img.shields.io/badge/Support-Buy_Me_A_Coffee-yellow?style=for-the-badge&logo=buy%20me%20a%20coffee&color=FFDD00)](https://www.buymeacoffee.com/ColtonDx)

## Quick start

**Zero-clone** — fetches what it needs and prompts you:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ColtonDx/Proxmox-PACT/main/Scripts/build.sh)
```

**Or clone and run interactive mode:**

```bash
git clone https://github.com/ColtonDx/Proxmox-PACT.git && cd Proxmox-PACT
./Scripts/build.sh --interactive
```

Use `bash <(curl …)`, not `curl … | bash`, so the prompts work. You can run from
any Linux machine or directly on the Proxmox host — SSH vs. local is handled
automatically.

## The guided installer

Interactive mode is a guided, step-by-step interview in your terminal. Every
question shows its default in `[brackets]` — press Enter to take it.

**Stuck on a question? Answer `?` and a penguin explains it:**

```
  Base VMID [800]  [? for help]
  > ?

            ╭──────────────────────────────────────────────────────────────╮
   .--.     │ Every VM in Proxmox has a numeric ID, and PACT assigns them  │
  |o_o |    │ by adding a fixed offset to this base. With the default base │
  |:_/ |    │ of 800 you get Debian 12 at 802 and Ubuntu 24.04 at 812.     │
 //   \ \   │ Change it if 800-830 is already occupied on your cluster —   │
(|     | )  │ pick a free block, for example 700 or 900. It must be a      │
/'\_   _/`\ │ plain number and needs enough room above it for every        │
\___)=(___/ │ distro you selected.                                         │
            ╰──────────────────────────────────────────────────────────────╯
```

The penguin covers every prompt — distro selection, Cloud-Init, VMIDs, SSH,
storage pools, API tokens, and custom playbooks — so you never have to leave
the installer to look something up. The explanations live in
[`Scripts/tui.sh`](Scripts/tui.sh).

Prefer it plain? `--no-tui` (or `PACT_NO_TUI=1`, or `NO_COLOR`) drops the colors,
boxes, and penguin while keeping the same questions and the same `?` help. The
decoration is also skipped automatically when output is not a terminal, so piped
logs stay clean.

## How it works

1. **`build.sh`** (your machine or the Proxmox host) collects settings from CLI
   flags, interactive prompts, `PACT_*` env vars, or an answerfile.
2. It runs **`proxmox.sh`** on the Proxmox host (over SSH, or locally with
   `--local`) to download cloud images and turn them into Cloud-Init templates.
3. Optionally, with **`--run-packer`**, Packer + Ansible customize each template,
   producing a second set at VMID + 100.

## Command structure

```bash
./Scripts/build.sh [connection] [what-to-build] [packer] [options]
```

| Common flag | Meaning |
|-------------|---------|
| `--interactive` | Guided interview; answer `?` at any prompt for an explanation |
| `--no-tui` | Plain prompts — no colors, boxes, or penguin (may accompany `--interactive`) |
| `--local` | Run on the Proxmox host, no SSH |
| `--proxmox-host=HOST` | Proxmox hostname or IP (default `pve.local`) |
| `--proxmox-ssh-user=USER` | SSH user (default `root`) |
| `--proxmox-ssh-password=PASS` / `--ssh-private-key-path=PATH` | Auth (prefer an SSH key, or `PACT_PROXMOX_SSH_PASSWORD`; see [Security notes](#security-notes)) |
| `--ssh-known-hosts-path=PATH` | known_hosts file for the Proxmox host key (default `~/.ssh/known_hosts`) |
| `--packer-verify-tls` | Verify the Proxmox API certificate in Packer (default off; see [Security notes](#security-notes)) |
| `--proxmox-storage=POOL` | Storage pool (default `local-lvm`) |
| `--build-distros=LIST` | `all`, a family (`debian`/`ubuntu`/`fedora`), or names |
| `--run-packer` | Enable Packer customization (needs API token flags) |
| `--customize-cloudinit` | Bake a default username/password/SSH key into the templates |
| `--dry-run` | Print the plan and exit — no host or credentials needed |

Full flag list and answerfile settings: **[CLI Reference](../../wiki/CLI-Reference)**.

## Replacing templates safely

`--rebuild-templates` never removes a template before its replacement exists. The new
template is built at a temporary VMID (`900000000 + the final VMID`, e.g. `900000802`
for `802`), and every `qm` step is checked. If anything fails, only the temporary VM is
removed and the existing template stays exactly as it was. When the build succeeds the
old template is removed and the new one is full-cloned into the final VMID (Proxmox
cannot renumber a VM), tagged, marked as a template, and the temporary VM is deleted.
A VMID that is free is built in place and removed again if any step fails, so a failed
run never leaves a half-built VM behind.

Before anything is downloaded, PACT checks every selected VMID: temporary VMIDs must be
free or reclaimable, and a template that is about to be replaced (including the Packer
template at `base + 100`) must have no linked clones; if it has, the run stops and names
them.

The only moment without a template at a VMID is the swap itself. If it is interrupted
after the old template was removed, the finished replacement stays at the temporary VMID
and the next run completes the promotion instead of deleting it (a partial, unlocked
PACT VM left at the final VMID by an interrupted clone is removed first). That template
then counts as built for that run. If the final VMID is locked or is not PACT's, nothing
is changed and the message gives the commands to finish by hand. The temporary copy is
only ever treated as a stale extra when the final VMID holds a finished template.

With `--run-packer`, Packer builds at a temporary VMID too and is moved into `base + 100`
only on success, so a failed Packer run leaves the existing customized template alone.
The base template is an intermediate (tagged `pact-intermediate`) and is removed once its
Packer template is in place. A leftover base from an interrupted run is recognised by that
tag and replaced automatically on the next run; it never blocks it.

**Ownership and locking.** Every VM PACT creates carries the tags `pact` and
`pact-run-<id>` while it is being built. Once a template is finished it keeps only `pact`
(plus any tags a custom Packer template set itself), so clones you make from it do not look
like leftovers; a Packer intermediate base keeps its run tag and `pact-intermediate` until
its run removes it. Automatic clean-up only considers VMs in the temporary VMID range and
intermediate bases tagged `pact-intermediate`; it goes by the `pact` tag, never by name (a
custom Packer template can name its VMs anything), and the intermediate is removed only by
the run that built it. A VM in the temporary range without the tag is left alone and
reported. One host-wide lock is held for the whole run, including the Packer phase, so a
second run waits instead of interfering. The default Packer template receives the tags
through the `vm_tags` variable; a custom template that does not declare it is tagged
right after Packer finishes, before it is promoted.

### Known limits

- `VMID_BASE` must be between 100 and 99999000. The cap keeps every final VMID below
  100000000 so the temporary range (`900000000` and up) can never overlap it and every
  temporary VMID stays a valid Proxmox VMID (maximum 999999999).
- Linked clones are found by the base volume name in VM/CT configs on any cluster node
  (LVM-thin, ZFS, Ceph). Linked clones on plain file storage (qcow2 backing files) are
  not named in the config and are not detected.
- A custom Packer template that neither declares `vm_tags` nor gets tagged (for example if
  the run is killed in the instant between Packer finishing and the tagging step) leaves a
  VM PACT cannot prove is its own. The next run refuses to touch it and tells you which
  VMID to remove by hand.
- Remote interrupts: on the host, `proxmox.sh` runs in its own process group and writes
  its output to a log that is relayed to your terminal, so a lost connection cannot kill
  it or its clean-up with a broken pipe. If the connection is lost or `build.sh` is killed,
  the host side sees its input close and stops the whole process group (curl, virt-customize,
  qm); `proxmox.sh`'s exit handler then removes the VM it was building. The lock is held
  until that process has ended (without a time limit), and the run directory is not removed
  while it is alive; `build.sh` itself waits at most 15 minutes (`PACT_RELEASE_WAIT`) for
  this on exit. ssh sends keep-alives (`ServerAliveInterval=15`). A `kill -9` of
  `proxmox.sh` on the host itself, or a host crash, is not covered; a locked partial VM
  needs `qm unlock` and is otherwise reclaimed by the next run.
- The Packer build runs on the machine running `build.sh`; the lock is held on the Proxmox
  host for the whole run, but Packer itself is not stopped by it.

## Security notes

- **SSH host keys** are trusted on first use (`StrictHostKeyChecking=accept-new`): an
  unknown host is added to `~/.ssh/known_hosts`, a changed key is refused (with a hint to
  remove the old entry using `ssh-keygen -R`). Point to a dedicated file with
  `--ssh-known-hosts-path=PATH`, `PACT_SSH_KNOWN_HOSTS_PATH` or `SSH_KNOWN_HOSTS_PATH` in an
  answerfile. Earlier versions disabled host key checking.
- **Secrets** are not passed on command lines: the SSH password goes to `sshpass -e`
  through the environment, and the Packer API token reaches Packer as `PKR_VAR_*`
  variables (a custom Packer template that does not declare the token variables gets them
  through `-var` with a warning, since Packer would otherwise ignore them silently). The
  flags `--proxmox-ssh-password=`, `--packer-token-secret=` and `--cloudinit-password=`
  still work but print a warning, because values typed on the command line end up in shell
  history. Prefer `PACT_PROXMOX_SSH_PASSWORD`, `PACT_PACKER_TOKEN_SECRET`,
  `PACT_CLOUDINIT_PASSWORD` or an answerfile.
- **Cloud-Init password**: `build.sh` hashes it (`openssl passwd -6`, password on stdin) and
  only the hash is sent to the host and stored in the VM config; anyone who can read the
  config can still try to crack it, so SSH keys remain the better choice. A value that is
  already a crypt hash (`$6$...`) is used as given. `openssl` is required for this.
- **Scripts on the host** are copied from your checkout (or the bootstrap download that
  this `build.sh` itself came from), never fetched again from a moving branch.
- **Packer TLS**: Proxmox ships a self-signed certificate, so Packer skips verification of
  the API certificate by default (`insecure_skip_tls_verify`). If your API has a trusted
  certificate, turn verification on with `--packer-verify-tls`, `PACT_PACKER_VERIFY_TLS=true`
  or `PACKER_VERIFY_TLS=true`; in a custom Packer template, declare the
  `proxmox_insecure_skip_tls_verify` variable (see `Packer/Templates/universal.pkr.hcl`).
- **Input checks**: the host, SSH user, storage pool, target node, distro list (spaces and
  capitals are tidied first), Cloud-Init user and VMID base are validated against strict
  patterns before anything is sent to the Proxmox host, and every remote command is built
  with each argument shell-quoted.
- `libguestfs-tools` (for `virt-customize`) is only installed on the Proxmox host when it
  is missing, and the build stops with the installer's error if that fails.

## Image verification

Every cloud image is checked against the checksum its distro publishes before anything
else happens to it — the verification runs *before* `virt-customize` touches the image
and before it is imported into Proxmox storage, so a corrupt or tampered download can
never become a template. On a mismatch the build stops and the image is deleted.

This is on by default and needs no configuration. PACT tracks the checksum file for each
distro alongside its image URL and handles the three published formats (Debian
`SHA512SUMS`, Ubuntu `SHA256SUMS`, Fedora `*-CHECKSUM`).

If a mirror's checksum file is temporarily unreachable and you need to build anyway,
`--skip-checksum-verify` (or `SKIP_CHECKSUM_VERIFY=true`) opts out for that run and logs
a warning. Only reach for it when you have to.

## Cloud-Init customization

By default, templates ship with an empty Cloud-Init drive — you set the username,
password, and SSH keys per-VM from the Proxmox UI when you clone one. If you'd rather
bake defaults into the templates themselves, pass `--customize-cloudinit` plus any of:

| Flag | Answerfile var | Meaning |
|------|----------------|---------|
| `--cloudinit-user=USER` | `CLOUDINIT_USER` | Default Cloud-Init username |
| `--cloudinit-password=PASS` | `CLOUDINIT_PASSWORD` | Default password — hashed by `build.sh`; the **hash** is stored in each VM's Proxmox config (`qm config`); prefer SSH keys |
| `--cloudinit-ssh-keys=KEY` | `CLOUDINIT_SSH_KEYS` | A literal SSH public key to inject |
| `--cloudinit-ssh-key-file=PATH` | `CLOUDINIT_SSH_KEY_FILE` | Path to a file of SSH public keys (one per line); mutually exclusive with the literal form |

At least one value is required when `--customize-cloudinit` is set. You can also omit
the values and answer prompts instead — `--interactive` mode asks for them, and running
without enough values on a terminal (e.g. `--customize-cloudinit` alone) prompts for
them too. These settings are global for a given run (the same values apply to every
distro you build) and can be combined with any of the standard config methods: CLI
flags, `PACT_CUSTOMIZE_CLOUDINIT` / `PACT_CLOUDINIT_*` env vars, or the `.env.local`
answerfile.

### Don't have an SSH key yet?

When prompted for the SSH key, the first option generates one for you:

```
  SSH public key for the Cloud-Init user:
    1) Generate a new key pair for me
    2) Read one from a file (use this for multiple keys)
    3) Paste a single key
    4) Skip - don't set an SSH key
```

Option 1 creates an ed25519 pair (default `~/.ssh/pact-<timestamp>`, no passphrase, so
first login is unattended) and injects the public half into every template it builds. It
will not overwrite an existing file. You can also ask for a **PuTTY `.ppk`** for
PuTTY/WinSCP on Windows — needs `puttygen` (`putty-tools`), which it offers to install,
and produces a PPK v3 file readable by PuTTY 0.75 and newer.

When the build finishes, the key paths are printed last, along with the exact `ssh -i`
command to log in. You can optionally have the private key itself printed to the
terminal — handy when you're building on a remote box, but it does leave the key in your
scrollback, so it's off by default.

## Examples

Copy-paste configs, one-liners, answerfiles, and a sample playbook live in
**[`examples/`](examples/)**:

- [One-liners](examples/oneliners.md) · [Command recipes](examples/commands.md)
- [Answerfiles](examples/answerfiles/) — copy one to `.env.local` and run
- [Custom playbook + vars](examples/playbooks/)

## Supported distros

| Distro | Id | Base VMID |
|--------|----|----------:|
| Debian 12 | `debian12` | 802 |
| Debian 13 | `debian13` | 803 |
| Ubuntu 22.04 | `ubuntu2204` | 811 |
| Ubuntu 24.04 | `ubuntu2404` | 812 |
| Ubuntu 26.04 | `ubuntu2604` | 814 |
| Ubuntu 26.10 | `ubuntu2610` | 815 |
| Fedora 44 | `fedora44` | 824 |
| Fedora 45 | `fedora45` | 825 |

Every distro is defined in one place, [`Scripts/distros.list`](Scripts/distros.list): its
id, VMID offset, family, image and checksum URLs. Adding one is a line there plus a row in
this table; CI fails if they disagree.

Only ids in that file are accepted. An unknown or retired id (for example `debian11`) in
`--build-distros`, `BUILD_DISTROS` in an answerfile, or `proxmox.sh --build` stops the run
before anything is downloaded or created, so remove retired ids from your answerfiles.

VMIDs are `base + offset` (default base `800`). With Packer, customized
templates get `base + 100 + offset` (e.g. Debian 12 → 902).

> Debian 11 was removed ahead of its end of life on 31 August 2026. VMID 801 is
> now unused; every other VMID is unchanged, so existing templates keep their IDs.
> If you have `debian11` in an answerfile or `--build-distros`, drop it — the
> build will otherwise stop with an unknown-distro error.
>
> Fedora 43 was removed after its end of life on 1 December 2026 and replaced by
> Fedora 45 (VMID 825). VMID 823 is now unused; drop `fedora43` from answerfiles
> and `--build-distros`.

Ubuntu 26.10 is an interim release, supported until July 2027 — pick 26.04 LTS
for anything long-lived. New releases can be pre-staged ahead of their upstream
date by giving them the status `staged` in `Scripts/distros.list`: a staged id is left
out of `all` and the family groups and is only built when named explicitly.

## Testing

`Scripts/test.sh` builds every selected image in an isolated 88xxx VMID range,
boots each one to prove it works, then deletes everything — the pre-release gate.
Static checks (ShellCheck, Packer validate, yamllint, Ansible syntax) run in CI
on every push. See **[Testing and CI](../../wiki/Testing-and-CI)**.

Two more automated layers run without a Proxmox host:

- **Image check** (`image-check.yml`, weekly and on changes to `Scripts/distros.list`):
  confirms every distro's image URL responds and its checksum file lists the image.
  Scheduled runs open an issue when an upstream file has moved or disappeared.
- **Boot test** (`boot-test.yml`, on pull requests that touch the build files): applies
  the same `virt-customize` step `proxmox.sh` does to the cloud image, boots it under
  QEMU/KVM, runs `Ansible/Playbooks/image_customizations.yml` the way Packer does, and
  checks the VM reboots cleanly. It covers the distros whose line in `distros.list`
  changed plus a smoke set, or every released distro when shared files change.

Neither replaces `Scripts/test.sh`, the only test that builds real templates on Proxmox.

A release is only published when the static checks, the stubbed build-plan tests
(`build.sh` and `proxmox.sh` run end to end against fake `qm`/`ssh`/`packer`) and the boot
test all pass. The release boot test covers the smoke set plus every distro changed since
the previous release (every released distro if shared build files changed). Pre-staged
distros are never boot-tested, and the image check reports a pre-staged image that is not
published yet as a warning rather than a failure.

## Documentation

- **[`examples/`](examples/)** — copy-paste configurations and commands
- **[Wiki](../../wiki)** — interactive-mode walkthrough, full CLI/answerfile
  reference, `proxmox.sh` usage, testing details

## Links

- [Packer Documentation](https://www.packer.io/docs)
- [Ansible Documentation](https://docs.ansible.com/)
- [Packer Proxmox Clone builder](https://developer.hashicorp.com/packer/integrations/hashicorp/proxmox/latest/components/builder/clone)
