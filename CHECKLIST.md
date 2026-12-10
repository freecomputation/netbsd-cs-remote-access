# Verification checklist

This is the checklist for the first real run against a NetBSD-CS machine.
No live machine exists yet, so the items marked untested have never been
proven. Work the list in order and stop at the first failure.

## What was verified without a live machine

The setup script passes sh -n syntax checks, and it refuses to run on a
non-NetBSD system, which was exercised on this Linux machine: it exits
with an error naming the system it found. The SSH settings in
netbsd/sshd-agent.conf were checked against the values the script writes.
The wrappers were checked for the same SSH options the other fleet
wrappers use. The Tailscale package was verified first-hand in pkgsrc:
net/tailscale exists, is actively maintained, and is at 1.104.7 in pkgsrc
HEAD and 1.102.4 in pkgsrc-2026Q3, with binary packages published for
NetBSD 11.0 x86_64. A prebuilt binary for NetBSD 11.1 specifically was
not verified; the script falls back to a source build if the binary
package is absent.

## Before the run

Confirm the machine boots NetBSD 11.1 amd64 and has network access.
Confirm the tailnet ACL allows only authorized nodes to reach the machine
on TCP port 22, and confirm that in the Tailscale admin console rather
than assuming it. Prepare the agent public key as a single-line file and
a one-use Tailscale auth key, both outside this repository. Read the
setup script in full before running it.

## Dry run

Copy the script onto the machine and run it as root with --dry-run and
the public key file. Expected result: every action is printed with a
DRY-RUN prefix and nothing changes. Read the printed actions and confirm
each one is expected before proceeding.

```
sh setup-remote-access.sh --dry-run --pubkey /root/muse.pub
```

## Apply

Run the script as root with --apply, the public key file, and the auth
key file. Expected result: Tailscale installs, the daemon starts, the
node joins the tailnet, the agent user is created, the key is installed,
sshd is hardened and validated, and the summary prints a tailnet address
and an SSH host key fingerprint. Record the installed Tailscale version
and the fingerprint; both belong in the run notes.

```
sh setup-remote-access.sh --apply --pubkey /root/muse.pub --authkey-file /root/ts-authkey
```

## Check mode

Run the script with --check as root. Expected result: every control
prints PASS and the script ends with all controls PASS. Any FAIL means
access is not granted until the control passes.

```
sh setup-remote-access.sh --check
```

## Negative tests

These prove the fail-closed behavior. Each one must fail in the way
stated. A negative test that succeeds is a defect, not a pass.

Attempt a password login as the agent user and confirm it is refused.
Attempt an SSH login as root and confirm it is refused. Attempt to log
in with an unknown key and confirm it is refused. From the agent side,
run the wrapper with NETBSD_CS_HOST unset and confirm it refuses to
connect. Run the wrapper against a machine whose host key is not in the
known-hosts file and confirm it refuses rather than asking. Confirm
sudo is absent for the agent user unless the operator explicitly opted
into it, by running sudo -l as the agent user and confirming it reports
no privileges.

## Positive tests from the agent side

Set NETBSD_CS_HOST to the tailnet address from the summary and run a
trivial command. Confirm it returns the NetBSD version string. Copy a
small file to the machine and back with the scp wrapper and confirm the
bytes match. Run a build of a small program in the agent home directory
and confirm it compiles and runs. Confirm the agent user cannot write
outside its home directory and cannot read another user's home
directory.

```
NETBSD_CS_HOST=netbsd-cs netbsd-cs uname -a
NETBSD_CS_HOST=netbsd-cs netbsd-cs-scp probe.txt muse@netbsd-cs:/home/muse/probe.txt
```

## Audit review

On the machine, review the authentication log for the session and
confirm the key fingerprint recorded there matches the agent key. Confirm
the last-login record shows the session. These are the commands.

```
grep sshd /var/log/authlog | tail -20
last | head -10
```

## Revocation

Confirm each lever works, or at least confirm the operator knows the
exact steps. Remove the public key from /home/muse/.ssh/authorized_keys
and confirm the next login fails. Remove the node from the tailnet in
the admin console and confirm the address stops answering. Stop
tailscaled on the machine and confirm the same. Any one lever is enough;
all three are documented so the operator is never stuck with one.

## Untested on first run

The following have not been proven anywhere and must be confirmed on
the first real machine. That the pkgsrc binary package for Tailscale
installs cleanly on NetBSD 11.1 amd64. That tailscaled starts and joins
the tailnet from the script without interactive steps. That the sshd
configuration edits apply to the NetBSD 11.1 default sshd_config without
conflict. That the sudoers drop-in location is honored by the pkgsrc
sudo package when the opt-in is used. That the agent can connect through
the proxy tunnel and transfer files end to end. And that the
check_tailscale_ssh_off control reads the RunSSH field correctly on the
installed Tailscale version; if the field name differs, the operator
confirms Tailscale SSH is disabled in the admin console and the check
is corrected to match.
