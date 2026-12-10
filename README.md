# netbsd-cs-remote-access

Remote access into a running NetBSD-CS machine, so an agent can work from
inside the system itself: shell access, file transfer, and running builds and
tests on the machine. This is the first step toward developing netbsd-cs from
the inside out.

The companion project is netbsd-cs, a NetBSD distribution for computer
scientists. This repository changes nothing in netbsd-cs itself. It only
adds a way in.

## Status

This is an initial implementation. No live NetBSD-CS machine exists yet, so
nothing here has been tested end to end against real hardware. The setup
script is defensive on purpose: it is idempotent, it prints what it is about
to do before doing it, it validates the SSH configuration before restarting
the daemon, and it refuses to proceed when anything is not as expected. See
CHECKLIST.md for what was verified without a live machine and what still
needs a real run.

## How it works

Transport is Tailscale. The NetBSD-CS machine joins the same tailnet as the
rest of the fleet, and nothing listens on the public internet. Tailscale is
available for NetBSD through pkgsrc as net/tailscale, actively maintained,
currently at 1.104.7 in pkgsrc HEAD and 1.102.4 in the pkgsrc-2026Q3 branch.
The setup script installs it from the official pkgsrc binary packages first
and falls back to building from pkgsrc source. There is no curl-pipe-to-shell
install path anywhere in this project.

Access is OpenSSH, key only. The setup script creates a dedicated agent user
named muse, locks that account against password login, installs one
operator-supplied public key with root-owned permissions so the agent cannot
add keys of its own, and hardens sshd so password authentication and root
login are refused. The agent user has no sudo access by default. Sudo is
available only as an explicit opt-in with a narrow allowlist of commands,
and every entry in that allowlist is documented in DESIGN.md.

No credential material lives in this repository. No keys, no tokens, no auth
keys, no tailnet material. The operator supplies the public key and the
Tailscale auth key at setup time from outside the repository. The example
key file in this repository is a placeholder that will never authenticate
anyone.

## Quick start for the operator

Run these steps on the NetBSD-CS machine, as root, from a checkout of this
repository. Read DESIGN.md first. Every step below is also covered by
CHECKLIST.md with expected outputs.

Prepare one public key for the agent user and one Tailscale auth key. The
auth key should be ephemeral and one-use, and tagged for this machine if
the tailnet uses tags. Keep both outside this repository.

Copy the setup script onto the machine and inspect it before running it.
Nothing in this project asks the operator to pipe a remote script into a
shell.

Run the dry run first. It prints every action without changing anything.

```
sh setup-remote-access.sh --dry-run --pubkey /root/muse.pub
```

Then apply it. The auth key is read from a file or from the environment,
never from the command line, and it is unset as soon as it has been used.

```
sh setup-remote-access.sh --apply --pubkey /root/muse.pub --authkey-file /root/ts-authkey
```

The script installs Tailscale, joins the tailnet, creates the agent user,
installs the key, hardens sshd, validates the configuration, and prints a
summary that includes the machine's tailnet address and the SSH host key
fingerprint. Verify that summary against CHECKLIST.md before handing the
address to anyone.

From the agent side, set the machine address once and connect.

```
NETBSD_CS_HOST=netbsd-cs
netbsd-cs uname -a
```

The wrapper lives in tools/netbsd-cs and follows the same pattern as the
other fleet wrappers: the runtime HTTP proxy carries the connection to the
tailnet, the connection uses the agent key only, and an unknown host key
refuses the connection instead of asking.

## Files

README.md is this file. DESIGN.md holds the architecture, the threat model,
and the security controls with what is out of scope and what is untested.
CHECKLIST.md is the verification checklist for the first real run.

netbsd/setup-remote-access.sh is the setup script for the NetBSD-CS side.
It is POSIX sh, idempotent, and has dry-run, apply, and check modes.
netbsd/sshd-agent.conf records the exact SSH settings the script applies.
netbsd/authorized_keys.example is a placeholder key file showing the
expected format. It authenticates nobody.

tools/netbsd-cs is the SSH wrapper for the agent side. tools/netbsd-cs-scp
is the matching file-transfer wrapper. Both need NETBSD_CS_HOST set to the
machine's tailnet name or address. After checkout, make both executable
with chmod +x tools/netbsd-cs tools/netbsd-cs-scp; the repository push
path does not preserve file modes, so this step is part of installation
rather than part of the commit.

## Trust model in one paragraph

The operator owns the machine and the tailnet. The agent is a guest with a
single key, a single unprivileged account, and no path to root unless the
operator explicitly opts into the documented sudo allowlist. The machine
exposes nothing to the public internet. Every session is logged by sshd at
VERBOSE level so the operator can see what the agent did, and revocation is
removing the key, removing the node from the tailnet, or both. The full
model, including what this design does not protect against, is in DESIGN.md.

## What this does not do

This repository does not build netbsd-cs, does not change its installer or
its packages, and does not manage the tailnet. It does not enable Tailscale
SSH, it does not open any inbound port, and it does not set up unattended
upgrades, backups, or monitoring. Those are separate decisions for later.
