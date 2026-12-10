# Design

## Purpose

Give an agent shell access, file transfer, and the ability to run builds and
tests on a running NetBSD-CS machine, so netbsd-cs can be developed from
the inside. The access path must be small, reviewable, and fail closed: a
misconfigured machine refuses access rather than silently allowing it.

## Architecture

The path has three parts and nothing else. Tailscale carries the network.
OpenSSH carries the session. A dedicated unprivileged account carries the
identity.

The NetBSD-CS machine runs tailscaled from pkgsrc and joins the fleet
tailnet. The agent reaches the machine over that tailnet only, through the
same HTTP proxy tunnel the rest of the fleet uses. The machine runs the
system sshd, hardened, with key-only authentication for one account named
muse. File transfer is scp over the same SSH session. There is no second
access path: no Tailscale SSH, no VNC, no web console, no inbound port on
the public internet.

The setup script on the NetBSD side performs every step in order and stops
at the first failure. It installs Tailscale, joins the tailnet, creates the
agent user, installs the operator-supplied public key, hardens sshd,
validates the configuration, and restarts the daemon only after validation
passes. It can be run again safely: every step checks current state first
and changes only what is missing or wrong.

## Components

netbsd/setup-remote-access.sh is the only program that changes the machine.
It is POSIX sh with no dependencies beyond base NetBSD tools, pkgin or
pkg_add, and the Tailscale client. It has three modes. Dry-run prints every
action and changes nothing. Apply performs the actions. Check verifies each
control and reports pass or fail per control, exiting non-zero if any
control is not in place.

netbsd/sshd-agent.conf records the exact SSH settings the script applies,
so a reviewer can read the intent without reading shell code.

tools/netbsd-cs and tools/netbsd-cs-scp are thin wrappers on the agent
side. They select the machine from the NETBSD_CS_HOST environment variable,
use the agent key only, refuse unknown host keys, and connect through the
runtime proxy tunnel. They add no authentication of their own.

## Threat model

The machine sits on a network the operator does not fully control, and the
agent is a semi-trusted guest: it is expected to run code and build
software, which means it will execute untrusted inputs as part of its work.
The design assumes the agent account itself could be misused, and limits
what that misuse can reach.

Internet scanners are the first threat. The design answers by exposing
nothing: sshd listens on the tailnet address only in practice because no
port is forwarded and no public address is published for the machine, and
Tailscale's coordination server never exposes the node to the internet.
Password guessing is answered by refusing password authentication entirely,
for every account, and by refusing root login over SSH.

A stolen agent key is the second threat. The design answers by making the
key useful only for one account on one machine, and by making revocation a
single operator action: remove the key from the machine, or remove the node
from the tailnet, and access stops. The key cannot be used to reach other
fleet machines because each machine holds only the keys its operator
installed.

A compromised tailnet account is the third threat. The design answers
partly, and only partly: the tailnet ACL is expected to allow only
authorized nodes to reach the NetBSD-CS machine, so a compromised
unrelated node still cannot connect. The ACL itself lives in the Tailscale
admin console, outside this repository, and the operator must confirm it.
If the tailnet itself is fully compromised, this design does not protect
the machine. That is stated here rather than hidden.

A malicious or malfunctioning agent is the fourth threat. The design
answers with least privilege: the agent account cannot read other users'
home directories by default file permissions, cannot become root without
the explicit sudo opt-in, cannot add SSH keys of its own because its
authorized key file is root-owned, and cannot forward TCP connections or
open tunnels because forwarding is refused in sshd. Its sessions are
logged, so misuse is visible after the fact.

Supply chain tampering is the fifth threat. The design answers by
installing Tailscale only from the official pkgsrc binary packages over
HTTPS, or by building it from the pkgsrc tree, and by refusing any
curl-pipe-to-shell install path. The pkgsrc package builds from a fork of
Tailscale that adds NetBSD support, maintained in pkgsrc by its package
maintainer; that fork is a supply-chain dependency the operator accepts by
running the script, and it is named here so the acceptance is explicit.

## Fail-closed inventory

Every control below fails toward refusal, not toward access. A machine that
does not satisfy all of them is not a working remote-access machine.

Password authentication is refused in sshd for every user, not only for the
agent account. Root login over SSH is refused. Empty passwords are refused.
Keyboard-interactive authentication is refused. The agent account has an
unusable password hash, so no password can ever authenticate it.

The setup script validates the SSH configuration with sshd -t before
restarting the daemon. If validation fails, the script restores the backup
configuration and exits non-zero, leaving the previous daemon running.

If the sshd configuration already contains a Match block the script does
not understand, the script refuses to edit the file and tells the operator
to review it by hand. Automated editing of a configuration with unknown
structure would risk silently changing the meaning of existing rules.

The agent key file must be supplied by the operator and must parse as a
single SSH public key. A missing file, a malformed key, or the placeholder
key shipped in this repository all abort the setup.

The Tailscale auth key is accepted only from a file or from the
environment, never from the command line where it would be visible in the
process list, and it is unset immediately after use. Tailscale SSH is
explicitly disabled at join time, so the tailnet does not open a second
access path.

The SSH wrapper on the agent side refuses to connect when the host is
unknown, when the host key is unknown, or when the key file is missing.
It never falls back to password authentication.

## Least privilege

The agent user muse exists only to develop. It owns its home directory and
nothing else. It can read the system, run compilers and tools installed
for all users, check out source, build software in its own directories,
and run the netbsd-cs test tooling that does not need root.

It cannot become root, cannot read other users' files beyond normal
system-wide readability, cannot modify system configuration, cannot
install packages, and cannot restart services. It cannot add SSH keys,
because its authorized key file and its .ssh directory are owned by root
and not writable by the agent account.

Sudo is off by default. If the operator passes --allow-sudo, the script
installs sudo and writes a narrow allowlist, and nothing else. The
allowlist names exact commands: updating and installing pkgsrc packages,
running csupdate, and restarting only the tailscaled service. Each entry
is printed before it takes effect, the sudoers syntax is validated, and
the script verifies the effective privilege list for the agent user and
aborts if it does not match.

One entry deserves a plain warning. The allowlist can include running the
netbsd-cs installer as root, because developing the system from the inside
needs that step. That entry is root-equivalent by design: the installer
runs arbitrary code as root. The operator should include it only when the
agent actually needs to install a build, and should understand that it is
the widest hole in the allowlist. The entry is omitted unless the
operator asks for it by name, and it is documented here so the decision
is visible.

## Credentials

No credential material exists in this repository, and none may be added.
No private keys, no public keys belonging to a real operator, no Tailscale
auth keys, no tokens. The operator supplies the agent public key and the
Tailscale auth key at setup time from outside the repository. The example
key file is a placeholder that cannot authenticate anyone, and the setup
script refuses it.

Key rotation is an operator action: replace the authorized key file on the
machine, or generate a new agent key pair and install the new public key.
There is no rotation schedule in this repository; the operator sets one.

## Tailnet and ACL

The machine must join the fleet tailnet and no other network should reach
its sshd. The expected ACL allows the operator's nodes and the agent node
to reach the NetBSD-CS machine on TCP port 22, and nothing else to reach
it. The ACL is managed in the Tailscale admin console, not in this
repository, and the operator confirms it before the first connection.

The expected shape is: the NetBSD-CS node carries a tag identifying it,
only the operator's identity and the agent's node can initiate SSH to
that tag, and no auto-approvers or subnet routes are enabled for the
machine. The setup script does not set the ACL and cannot verify it from
inside the machine; the checklist asks the operator to confirm it in the
console.

Revocation has three independent levers, any one of which stops access.
Remove the public key from the agent account on the machine. Remove the
node from the tailnet in the admin console. Or stop tailscaled on the
machine. The checklist records all three with the exact commands.

## Auditability

sshd runs at VERBOSE log level, so the authentication log records the
key fingerprint used for every login, along with the source address and
the session outcome. The operator reviews sessions with the commands in
CHECKLIST.md: the auth log, the last-login record, and the list of
currently connected sessions.

The setup script writes no log of its own beyond its printed output; the
operator should keep that output for the first run. The agent-side
wrappers add no logging beyond what SSH itself produces.

Full keystroke logging is deliberately out of scope. It would break
non-interactive use such as scp and scripted builds, and it would create
a sensitive log that itself needs protecting. Session-level logging at the
sshd layer is the chosen balance.

## Supply chain

Tailscale for NetBSD comes from pkgsrc, package net/tailscale. The
package builds from a fork of upstream Tailscale that adds NetBSD support;
upstream does not officially support NetBSD. The fork is fetched from its
upstream source by pkgsrc, built with the Go toolchain from pkgsrc, and
installed either as an official binary package or from source by the
operator's own pkgsrc tree. The setup script pins a minimum version of
1.102 and records the installed version at setup time.

Binary packages are fetched over HTTPS from the official pkgsrc CDN only.
The script sets PKG_PATH to that CDN and installs with pkgin or pkg_add.
It never downloads and executes a remote script, and it never installs a
package from an unlisted source.

The setup script itself is the only code this repository asks the
operator to run as root, and the operator is expected to read it before
running it. The dry-run mode exists so the operator can see every action
first.

## Out of scope

Tailscale SSH is out of scope and explicitly disabled. A graphical
desktop or VNC is out of scope. Unattended upgrades, backups, and
monitoring are out of scope. Managing the tailnet, its ACLs, and its auth
keys is out of scope for this repository; the design states what the ACL
must be and the operator enforces it. Secrets management beyond the two
operator-supplied keys is out of scope. Hardening the NetBSD-CS system
itself beyond the SSH and account controls in this design is out of
scope; that belongs to netbsd-cs.

## Untested

No live NetBSD-CS machine exists yet, so none of this has been verified
against real hardware. What was verified without a machine is listed in
CHECKLIST.md: shell syntax, the exact SSH settings, and the wrapper
invocation shape. The following are explicitly untested and must be
proven on the first real run: that the pkgsrc binary package for
Tailscale installs cleanly on NetBSD 11.1 amd64, that tailscaled starts
and joins the tailnet from the script, that the sshd configuration edits
apply to the NetBSD 11.1 default sshd_config without conflict, that the
sudoers drop-in location is honored by the pkgsrc sudo package, and that
the agent can connect through the proxy tunnel and transfer files. The
first real run is expected to find problems. The script is written to
fail loudly when it does, rather than to paper over them.
