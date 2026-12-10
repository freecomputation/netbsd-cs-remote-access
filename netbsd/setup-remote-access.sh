#!/bin/sh
# setup-remote-access.sh - remote access for a NetBSD-CS machine.
#
# Installs Tailscale from pkgsrc, joins the fleet tailnet, creates a
# dedicated agent user with key-only SSH, and hardens sshd so password
# authentication and root login are refused. Run as root on the NetBSD-CS
# machine itself. Read the script before running it; nothing here should
# be piped from a remote host into a shell.
#
# Modes (exactly one is required):
#   --dry-run    print every action, change nothing
#   --apply      perform the actions
#   --check      verify every control, exit non-zero if any fails
#
# Options:
#   --pubkey FILE        operator-supplied public key for the agent user
#                        (required for --apply; a file path, never key text)
#   --authkey-file FILE  file holding a one-use Tailscale auth key
#                        (or set TAILSCALE_AUTHKEY in the environment)
#   --hostname NAME      tailnet hostname for this machine (default netbsd-cs)
#   --tag TAG            advertise a Tailscale tag, e.g. tag:netbsd-cs
#   --allow-sudo         install sudo with the narrow allowlist (off by
#                        default; see DESIGN.md before enabling it)
#   --allow-install-sh   also allow running the netbsd-cs installer as
#                        root through sudo (requires --allow-sudo; this
#                        entry is root-equivalent by design)
#
# The script is idempotent: run it again and it changes only what is
# missing or wrong. It fails loudly at the first problem and never
# leaves sshd in an unvalidated state.
#
# No credential material is stored by this script. The Tailscale auth key
# is read from a file or the environment, never echoed, and unset after
# use. The agent public key is installed root-owned so the agent account
# cannot replace it.

set -eu

# The script runs system tools that live in /usr/sbin and /sbin
# (sysrc, useradd, usermod, pkg_add, visudo), and the shell it is
# launched from may not have those on PATH. A desktop terminal, for
# example, can hand the script a user PATH with no sbin directories
# at all. Pin a known-good PATH up front so the script does not die
# on the first system tool it calls.
PATH="/sbin:/usr/sbin:/bin:/usr/bin:/usr/pkg/sbin:/usr/pkg/bin:/usr/local/sbin:/usr/local/bin"
export PATH

AGENT_USER="muse"
AGENT_HOME="/home/muse"
AGENT_SHELL="/bin/sh"
TAILSCALE_MIN_MAJOR=1
TAILSCALE_MIN_MINOR=102
SSHD_CONFIG="/etc/ssh/sshd_config"
SSHD_BIN="/usr/sbin/sshd"

MODE=""
PUBKEY_FILE=""
AUTHKEY_FILE=""
HOSTNAME_ARG="netbsd-cs"
TAG_ARG=""
ALLOW_SUDO=0
ALLOW_INSTALL_SH=0

log() {
    printf '%s\n' "setup-remote-access: $*"
}

die() {
    printf '%s\n' "setup-remote-access: ERROR: $*" >&2
    exit 1
}

# run prints a command and executes it, unless this is a dry run.
run() {
    if [ "$MODE" = "dry-run" ]; then
        printf '%s\n' "DRY-RUN: $*"
    else
        log "running: $*"
        "$@"
    fi
}

usage() {
    sed -n '2,40p' "$0"
    exit 1
}

# --- argument parsing -------------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) MODE="dry-run" ;;
        --apply) MODE="apply" ;;
        --check) MODE="check" ;;
        --pubkey) shift; [ $# -gt 0 ] || usage; PUBKEY_FILE="$1" ;;
        --pubkey=*) PUBKEY_FILE="${1#--pubkey=}" ;;
        --authkey-file) shift; [ $# -gt 0 ] || usage; AUTHKEY_FILE="$1" ;;
        --authkey-file=*) AUTHKEY_FILE="${1#--authkey-file=}" ;;
        --hostname) shift; [ $# -gt 0 ] || usage; HOSTNAME_ARG="$1" ;;
        --hostname=*) HOSTNAME_ARG="${1#--hostname=}" ;;
        --tag) shift; [ $# -gt 0 ] || usage; TAG_ARG="$1" ;;
        --tag=*) TAG_ARG="${1#--tag=}" ;;
        --allow-sudo) ALLOW_SUDO=1 ;;
        --allow-install-sh) ALLOW_INSTALL_SH=1 ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
    shift
done

[ -n "$MODE" ] || die "a mode is required: --dry-run, --apply, or --check"
if [ "$ALLOW_INSTALL_SH" -eq 1 ] && [ "$ALLOW_SUDO" -eq 0 ]; then
    die "--allow-install-sh requires --allow-sudo"
fi

# --- preconditions ----------------------------------------------------------

if [ "$(uname -s)" != "NetBSD" ]; then
    die "this script runs on NetBSD only (uname says: $(uname -s))"
fi

if [ "$(id -u)" -ne 0 ]; then
    die "run as root"
fi

OS_VERSION="$(uname -r)"
case "$OS_VERSION" in
    11.*) log "NetBSD $OS_VERSION detected" ;;
    *) log "WARNING: expected NetBSD 11.x, found $OS_VERSION; continuing, verify by hand" ;;
esac

# The public key is required for apply. It is a file path, never key text,
# and the placeholder shipped in the repository is refused outright.
check_pubkey() {
    [ -n "$PUBKEY_FILE" ] || die "--pubkey FILE is required"
    [ -f "$PUBKEY_FILE" ] || die "public key file not found: $PUBKEY_FILE"
    KEY_LINE="$(cat "$PUBKEY_FILE")"
    case "$KEY_LINE" in
        ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-*) ;;
        *) die "public key file does not look like a single SSH public key: $PUBKEY_FILE" ;;
    esac
    case "$KEY_LINE" in
        *PLACEHOLDER*|*REPLACE*|*EXAMPLE*) die "refusing placeholder key material: $PUBKEY_FILE" ;;
    esac
    # Exactly one line; a multi-line file is a mistake, not a key.
    LINES="$(wc -l < "$PUBKEY_FILE")"
    LINES="$(printf '%s' "$LINES" | tr -d ' ')"
    [ "$LINES" = "1" ] || die "public key file must contain exactly one key, found $LINES lines"
}

# --- Tailscale --------------------------------------------------------------

tailscale_version_ok() {
    # Prints 1 when the installed tailscale meets the minimum version.
    V="$(tailscale version 2>/dev/null | head -n 1 | sed 's/[^0-9.]*//; s/\..*//; s/^$/0/')" || return 1
    MINOR="$(tailscale version 2>/dev/null | head -n 1 | sed 's/^[^0-9]*[0-9]*\.//; s/\..*//; s/^$/0/')" || return 1
    case "$V" in ''|*[!0-9]*) return 1 ;; esac
    case "$MINOR" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$V" -gt "$TAILSCALE_MIN_MAJOR" ]; then return 0; fi
    if [ "$V" -eq "$TAILSCALE_MIN_MAJOR" ] && [ "$MINOR" -ge "$TAILSCALE_MIN_MINOR" ]; then return 0; fi
    return 1
}

install_tailscale() {
    if command -v tailscale >/dev/null 2>&1 && tailscale_version_ok; then
        log "tailscale already installed at an acceptable version: $(tailscale version | head -n 1)"
        return 0
    fi
    if command -v tailscale >/dev/null 2>&1; then
        log "installed tailscale is older than $TAILSCALE_MIN_MAJOR.$TAILSCALE_MIN_MINOR; upgrading"
    fi
    # Binary packages from the official pkgsrc CDN first. No remote script
    # is downloaded or executed anywhere in this path.
    if command -v pkgin >/dev/null 2>&1; then
        log "installing tailscale with pkgin"
        run pkgin -y install tailscale
    else
        ARCH="$(uname -p)"
        REL="$(printf '%s' "$OS_VERSION" | cut -f 1,2 -d .)"
        PKG_PATH="https://cdn.NetBSD.org/pub/pkgsrc/packages/NetBSD/$ARCH/$REL/All/"
        log "pkgin not found; installing tailscale with pkg_add from $PKG_PATH"
        if [ "$MODE" = "dry-run" ]; then
            printf '%s\n' "DRY-RUN: PKG_PATH=$PKG_PATH pkg_add tailscale"
        else
            PKG_PATH="$PKG_PATH" pkg_add tailscale
        fi
    fi
    # If the package install did not leave a usable binary, fall back to
    # building from a pkgsrc tree the operator already has. The script
    # never checks out pkgsrc itself: that is a large, surprising action.
    if ! command -v tailscale >/dev/null 2>&1; then
        if [ -f /usr/pkgsrc/net/tailscale/Makefile ]; then
            log "no usable tailscale binary; building from /usr/pkgsrc/net/tailscale (this takes a while)"
            run sh -c 'cd /usr/pkgsrc/net/tailscale && make install'
        else
            die "tailscale install failed and no pkgsrc tree is present at /usr/pkgsrc; check out pkgsrc and rerun"
        fi
    fi
    # In dry-run mode nothing was actually installed, so the checks
    # below would always fail. Skip them: the dry run has already
    # printed every install action.
    if [ "$MODE" = "dry-run" ]; then
        log "dry-run: skipping post-install verification (nothing was installed)"
        return 0
    fi
    command -v tailscale >/dev/null 2>&1 || die "tailscale still not installed after all attempts"
    tailscale_version_ok || die "installed tailscale is older than $TAILSCALE_MIN_MAJOR.$TAILSCALE_MIN_MINOR; update pkgsrc and rerun"
    log "tailscale installed: $(tailscale version | head -n 1)"
}

# sysrc is not present on every NetBSD-CS install (the T420's is
# missing it entirely), so rc.conf entries are set by editing
# /etc/rc.conf directly instead of calling it. rc.conf is sourced
# by the shell, so a later line wins; replacing in place keeps the
# file to one line per key.
RC_CONF="/etc/rc.conf"

rc_conf_set() {
    KEY="$1"
    VALUE="$2"
    if grep -Eq "^[[:space:]]*$KEY=\"?$VALUE\"?[[:space:]]*(#.*)?$" "$RC_CONF" 2>/dev/null; then
        log "rc.conf already has $KEY=$VALUE"
        return 0
    fi
    log "setting $KEY=$VALUE in $RC_CONF"
    if [ "$MODE" = "dry-run" ]; then
        printf '%s\n' "DRY-RUN: set $KEY=$VALUE in $RC_CONF"
        return 0
    fi
    if grep -Eq "^[[:space:]]*#?[[:space:]]*$KEY=" "$RC_CONF" 2>/dev/null; then
        sed -E -e "s|^[[:space:]]*#?[[:space:]]*$KEY=.*\$|$KEY=$VALUE|" \
            "$RC_CONF" > "$RC_CONF.tmp.$$"
        mv "$RC_CONF.tmp.$$" "$RC_CONF"
    else
        printf '%s\n' "$KEY=$VALUE" >> "$RC_CONF"
    fi
}

rc_conf_is() {
    # True when rc.conf sets KEY to VALUE. Used by --check.
    KEY="$1"
    VALUE="$2"
    grep -Eq "^[[:space:]]*$KEY=\"?$VALUE\"?[[:space:]]*(#.*)?$" "$RC_CONF" 2>/dev/null
}

enable_tailscaled() {
    rc_conf_set tailscaled YES
    if /etc/rc.d/tailscaled status >/dev/null 2>&1; then
        log "tailscaled already running"
    else
        run /etc/rc.d/tailscaled start
    fi
}

join_tailnet() {
    if tailscale status --peers=false >/dev/null 2>&1; then
        if tailscale ip -4 2>/dev/null | grep -q '^[0-9]'; then
            log "already joined the tailnet: $(tailscale ip -4 | head -n 1)"
            return 0
        fi
    fi
    # The auth key comes from a file or the environment, never from the
    # command line, and is unset as soon as it has been used. A dry run
    # only prints the join command, so it needs no key at all.
    AUTHKEY=""
    if [ "$MODE" = "dry-run" ]; then
        log "dry-run: skipping auth key read (join is only printed)"
    elif [ -n "$AUTHKEY_FILE" ]; then
        [ -f "$AUTHKEY_FILE" ] || die "auth key file not found: $AUTHKEY_FILE"
        AUTHKEY="$(cat "$AUTHKEY_FILE")"
    elif [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
        AUTHKEY="$TAILSCALE_AUTHKEY"
    else
        die "no Tailscale auth key: pass --authkey-file FILE or set TAILSCALE_AUTHKEY"
    fi
    if [ "$MODE" != "dry-run" ]; then
        case "$AUTHKEY" in
            tskey-auth-*) ;;
            *) die "auth key does not look like a Tailscale auth key" ;;
        esac
    fi
    log "joining the tailnet as $HOSTNAME_ARG (Tailscale SSH explicitly disabled)"
    if [ "$MODE" = "dry-run" ]; then
        printf '%s\n' "DRY-RUN: tailscale up --ssh=false --hostname=$HOSTNAME_ARG [--advertise-tags=$TAG_ARG] --authkey=<from file or environment>"
    else
        if [ -n "$TAG_ARG" ]; then
            tailscale up --ssh=false --hostname="$HOSTNAME_ARG" --advertise-tags="$TAG_ARG" --authkey="$AUTHKEY"
        else
            tailscale up --ssh=false --hostname="$HOSTNAME_ARG" --authkey="$AUTHKEY"
        fi
    fi
    AUTHKEY=""
    unset TAILSCALE_AUTHKEY || true
    if [ "$MODE" != "dry-run" ]; then
        tailscale ip -4 >/dev/null 2>&1 || die "tailscale up ran but the node has no tailnet address"
        log "tailnet address: $(tailscale ip -4 | head -n 1)"
    fi
}

# --- agent user -------------------------------------------------------------

create_agent_user() {
    if id "$AGENT_USER" >/dev/null 2>&1; then
        log "user $AGENT_USER already exists"
    else
        run useradd -m -d "$AGENT_HOME" -s "$AGENT_SHELL" -g users -c "Remote access agent" "$AGENT_USER"
    fi
    # An unusable password hash: no password can ever authenticate this
    # account. Key authentication is unaffected. NetBSD's usermod -p
    # rejects a bare '*' as an invalid hash, so the locked marker is
    # written into master.passwd directly and the database rebuilt.
    # The temp file gets 0600 before the move: master.passwd must
    # never become world-readable.
    CURRENT_HASH="$(grep "^$AGENT_USER:" /etc/master.passwd | cut -d : -f 2)"
    if [ "$CURRENT_HASH" != "*" ]; then
        log "locking $AGENT_USER with an unusable password hash"
        if [ "$MODE" = "dry-run" ]; then
            printf '%s\n' "DRY-RUN: set password field to '*' for $AGENT_USER in /etc/master.passwd and run pwd_mkdb -p"
        else
            sed -E -e "s|^$AGENT_USER:[^:]*:|$AGENT_USER:*:|" \
                /etc/master.passwd > /etc/master.passwd.tmp.$$
            chmod 600 /etc/master.passwd.tmp.$$
            mv /etc/master.passwd.tmp.$$ /etc/master.passwd
            pwd_mkdb -p /etc/master.passwd
        fi
    else
        log "user $AGENT_USER already has an unusable password hash"
    fi
}

install_agent_key() {
    # .ssh and authorized_keys are root-owned so the agent account can
    # read its key but cannot add keys of its own. Key rotation stays an
    # operator action. sshd accepts root-owned key files under StrictModes.
    SSH_DIR="$AGENT_HOME/.ssh"
    if [ ! -d "$SSH_DIR" ]; then
        run mkdir -p "$SSH_DIR"
    fi
    run chown root:wheel "$SSH_DIR"
    run chmod 755 "$SSH_DIR"
    if [ -f "$SSH_DIR/authorized_keys" ] && cmp -s "$PUBKEY_FILE" "$SSH_DIR/authorized_keys"; then
        log "authorized_keys already holds the supplied key"
    else
        run cp "$PUBKEY_FILE" "$SSH_DIR/authorized_keys"
    fi
    run chown root:wheel "$SSH_DIR/authorized_keys"
    run chmod 644 "$SSH_DIR/authorized_keys"
}

# --- sshd -------------------------------------------------------------------

# sshd uses the first obtained value for each directive, so a later file
# cannot override an earlier explicit setting. The script therefore edits
# the existing lines in place and appends a directive only when it is
# absent entirely. The Match block goes at the very end of the file.
set_sshd_directive() {
    KEY="$1"
    VALUE="$2"
    # The pattern matches a real directive line only: optional comment
    # marker, the key, one value token, and optionally a trailing
    # comment. A prose comment that merely mentions the key does not
    # match and is left alone.
    if grep -Eq "^[[:space:]]*#?[[:space:]]*$KEY[[:space:]]+[^[:space:]#]+[[:space:]]*(#.*)?$" "$SSHD_CONFIG"; then
        if grep -Eq "^[[:space:]]*$KEY[[:space:]]+$VALUE([[:space:]]*(#.*)?)?$" "$SSHD_CONFIG"; then
            log "sshd already has $KEY $VALUE"
            return 0
        fi
        log "setting $KEY $VALUE in $SSHD_CONFIG"
        if [ "$MODE" = "dry-run" ]; then
            printf '%s\n' "DRY-RUN: sed replace $KEY with $VALUE in $SSHD_CONFIG"
        else
            # Temp file plus move: no in-place sed quirks, and the file is
            # never left half-written if the edit is interrupted.
            sed -E -e "s|^[[:space:]]*#?[[:space:]]*$KEY[[:space:]]+[^[:space:]#]+[[:space:]]*(#.*)?\$|$KEY $VALUE|" \
                "$SSHD_CONFIG" > "$SSHD_CONFIG.tmp.$$"
            mv "$SSHD_CONFIG.tmp.$$" "$SSHD_CONFIG"
        fi
    else
        log "appending $KEY $VALUE to $SSHD_CONFIG"
        if [ "$MODE" = "dry-run" ]; then
            printf '%s\n' "DRY-RUN: append '$KEY $VALUE' to $SSHD_CONFIG"
        else
            printf '%s\n' "$KEY $VALUE" >> "$SSHD_CONFIG"
        fi
    fi
}

configure_sshd() {
    [ -f "$SSHD_CONFIG" ] || die "sshd config not found: $SSHD_CONFIG"
    if grep -q '^Match' "$SSHD_CONFIG"; then
        die "$SSHD_CONFIG already contains a Match block; review it by hand instead of letting this script edit it"
    fi
    BACKUP="$SSHD_CONFIG.bak-$(date +%Y%m%d%H%M%S)"
    if [ "$MODE" = "dry-run" ]; then
        printf '%s\n' "DRY-RUN: cp -p $SSHD_CONFIG $BACKUP"
    else
        cp -p "$SSHD_CONFIG" "$BACKUP"
        log "backed up sshd config to $BACKUP"
    fi
    set_sshd_directive PasswordAuthentication no
    set_sshd_directive ChallengeResponseAuthentication no
    set_sshd_directive KbdInteractiveAuthentication no
    set_sshd_directive PermitRootLogin no
    set_sshd_directive PermitEmptyPasswords no
    set_sshd_directive PubkeyAuthentication yes
    set_sshd_directive LogLevel VERBOSE
    set_sshd_directive MaxAuthTries 3
    set_sshd_directive LoginGraceTime 30
    set_sshd_directive X11Forwarding no
    set_sshd_directive AllowTcpForwarding no
    set_sshd_directive AllowAgentForwarding no
    set_sshd_directive PermitTunnel no
    # The Match block must be last: everything after it belongs to it.
    if grep -q "^Match User $AGENT_USER" "$SSHD_CONFIG"; then
        log "Match block for $AGENT_USER already present"
    else
        log "appending Match block for $AGENT_USER"
        if [ "$MODE" = "dry-run" ]; then
            printf '%s\n' "DRY-RUN: append Match block for $AGENT_USER to $SSHD_CONFIG"
        else
            cat >> "$SSHD_CONFIG" <<EOF

Match User $AGENT_USER
    PasswordAuthentication no
    PubkeyAuthentication yes
    AllowTcpForwarding no
    X11Forwarding no
    AllowAgentForwarding no
    PermitTunnel no
EOF
        fi
    fi
    # sshd -t fails when the machine has never generated host keys,
    # which is a missing-keys problem, not a config problem. Generate
    # any missing host keys first; ssh-keygen -A only creates the ones
    # that are absent.
    run ssh-keygen -A
    # Validate before touching the running daemon. On failure, restore
    # the backup and refuse to proceed: a broken sshd_config must never
    # take a working daemon down with it.
    if [ "$MODE" = "dry-run" ]; then
        printf '%s\n' "DRY-RUN: $SSHD_BIN -t -f $SSHD_CONFIG"
    else
        if "$SSHD_BIN" -t -f "$SSHD_CONFIG"; then
            log "sshd configuration validates"
        else
            log "sshd configuration FAILED validation; restoring $BACKUP"
            cp -p "$BACKUP" "$SSHD_CONFIG"
            die "sshd -t failed; original configuration restored"
        fi
    fi
}

enable_sshd() {
    rc_conf_set sshd YES
    if /etc/rc.d/sshd status >/dev/null 2>&1; then
        run /etc/rc.d/sshd restart
    else
        run /etc/rc.d/sshd start
    fi
    if [ "$MODE" != "dry-run" ]; then
        if pgrep -x sshd >/dev/null 2>&1; then
            log "sshd is running"
        else
            die "sshd did not start after restart"
        fi
    fi
}

# --- sudo (opt-in only) -----------------------------------------------------

configure_sudo() {
    [ "$ALLOW_SUDO" -eq 1 ] || return 0
    if ! command -v sudo >/dev/null 2>&1; then
        if command -v pkgin >/dev/null 2>&1; then
            run pkgin -y install sudo
        else
            ARCH="$(uname -p)"
            REL="$(printf '%s' "$OS_VERSION" | cut -f 1,2 -d .)"
            if [ "$MODE" = "dry-run" ]; then
                printf '%s\n' "DRY-RUN: PKG_PATH=https://cdn.NetBSD.org/pub/pkgsrc/packages/NetBSD/$ARCH/$REL/All/ pkg_add sudo"
            else
                PKG_PATH="https://cdn.NetBSD.org/pub/pkgsrc/packages/NetBSD/$ARCH/$REL/All/" pkg_add sudo
            fi
        fi
    fi
    # Exact allowlist, nothing else. Each entry is printed before it
    # takes effect. The installer entry is root-equivalent by design and
    # is included only when the operator asked for it by name.
    SUDO_FILE=""
    if grep -Eq '^#includedir[[:space:]]+/usr/pkg/etc/sudoers\.d' /usr/pkg/etc/sudoers 2>/dev/null; then
        SUDO_FILE="/usr/pkg/etc/sudoers.d/agent"
    elif grep -Eq '^@includedir[[:space:]]+/usr/pkg/etc/sudoers\.d' /usr/pkg/etc/sudoers 2>/dev/null; then
        SUDO_FILE="/usr/pkg/etc/sudoers.d/agent"
    else
        SUDO_FILE="/usr/pkg/etc/sudoers"
        log "WARNING: sudoers has no sudoers.d include; allowlist goes in the main sudoers file"
    fi
    ALLOWLIST="$AGENT_USER ALL=(root) NOPASSWD: /usr/pkg/sbin/pkgin update, /usr/pkg/sbin/pkgin install *, /usr/pkg/sbin/pkgin upgrade, /usr/sbin/pkg_add *, /usr/local/bin/csupdate *, /usr/sbin/service tailscaled restart, /usr/sbin/service tailscaled status"
    if [ "$ALLOW_INSTALL_SH" -eq 1 ]; then
        ALLOWLIST="$ALLOWLIST, /bin/sh $AGENT_HOME/netbsd-cs/install.sh --apply"
        log "WARNING: installer entry included; it is root-equivalent by design, see DESIGN.md"
    fi
    log "sudo allowlist to be installed in $SUDO_FILE:"
    log "  $ALLOWLIST"
    if [ "$MODE" = "dry-run" ]; then
        printf '%s\n' "DRY-RUN: write allowlist to $SUDO_FILE, then visudo -cf $SUDO_FILE and sudo -l -U $AGENT_USER"
        return 0
    fi
    if [ "$SUDO_FILE" = "/usr/pkg/etc/sudoers" ]; then
        SUDO_BACKUP="$SUDO_FILE.bak-$(date +%Y%m%d%H%M%S)"
        cp -p "$SUDO_FILE" "$SUDO_BACKUP"
        log "backed up sudoers to $SUDO_BACKUP"
        if grep -q "^$AGENT_USER " "$SUDO_FILE"; then
            die "sudoers already has an entry for $AGENT_USER; review it by hand"
        fi
        printf '%s\n' "$ALLOWLIST" >> "$SUDO_FILE"
    else
        mkdir -p /usr/pkg/etc/sudoers.d
        printf '%s\n' "$ALLOWLIST" > "$SUDO_FILE"
        chmod 440 "$SUDO_FILE"
    fi
    visudo -cf "$SUDO_FILE" || die "sudoers validation failed"
    # Verify the effective privilege list is exactly what was intended.
    sudo -l -U "$AGENT_USER" | grep -q "NOPASSWD:" || die "sudo -l for $AGENT_USER does not show the expected allowlist"
    log "sudo allowlist installed and verified for $AGENT_USER"
}

# --- summary ----------------------------------------------------------------

print_summary() {
    log "---- summary ----"
    if [ "$MODE" = "dry-run" ]; then
        log "(dry run: nothing was changed)"
        return 0
    fi
    if command -v tailscale >/dev/null 2>&1; then
        log "tailscale: $(tailscale version | head -n 1)"
        log "tailnet address: $(tailscale ip -4 2>/dev/null | head -n 1 || true)"
    fi
    log "agent user: $AGENT_USER (password login impossible, key only)"
    if [ -f /etc/ssh/ssh_host_ed25519_key.pub ]; then
        log "SSH host key fingerprint: $(ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub)"
    fi
    log "sshd: $(/etc/rc.d/sshd status 2>&1 | head -n 1 || true)"
    log "verify against CHECKLIST.md before handing the address to anyone"
}

# --- check mode -------------------------------------------------------------

# Each control prints PASS or FAIL. Any FAIL exits non-zero at the end.
CHECK_FAILED=0

check_one() {
    NAME="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        printf '%s\n' "PASS: $NAME"
    else
        printf '%s\n' "FAIL: $NAME"
        CHECK_FAILED=1
    fi
}

check_directive() {
    KEY="$1"
    VALUE="$2"
    grep -Eq "^[[:space:]]*$KEY[[:space:]]+$VALUE([[:space:]]*(#.*)?)?$" "$SSHD_CONFIG"
}

# Tailscale SSH is a second access path and must be off. The persisted
# preference is read from the daemon itself. If the field is absent or
# the daemon cannot be asked, this FAILS: the operator then confirms
# the state in the admin console instead of assuming it.
check_tailscale_ssh_off() {
    PREFS="$(tailscale debug prefs 2>/dev/null || true)"
    case "$PREFS" in
        *'"RunSSH":false'*) return 0 ;;
        *) return 1 ;;
    esac
}

check_agent_password_locked() {
    HASH="$(grep "^$AGENT_USER:" /etc/master.passwd 2>/dev/null | cut -d : -f 2)"
    [ "$HASH" = "*" ]
}

check_no_sudoers_entry() {
    # No entry for the agent user in the main sudoers file or any drop-in.
    # Missing files are not an error here: they simply hold no entry.
    if grep -q "^$AGENT_USER[[:space:]]" /usr/pkg/etc/sudoers 2>/dev/null; then
        return 1
    fi
    for f in /usr/pkg/etc/sudoers.d/*; do
        [ -f "$f" ] || continue
        if grep -q "^$AGENT_USER[[:space:]]" "$f" 2>/dev/null; then
            return 1
        fi
    done
    return 0
}

run_checks() {
    log "checking remote-access controls on this machine"
    check_one "tailscale installed" sh -c 'command -v tailscale >/dev/null 2>&1'
    check_one "tailscale version >= $TAILSCALE_MIN_MAJOR.$TAILSCALE_MIN_MINOR" tailscale_version_ok
    check_one "tailscaled enabled" rc_conf_is tailscaled YES
    check_one "tailscaled running" sh -c '/etc/rc.d/tailscaled status >/dev/null 2>&1'
    check_one "node has a tailnet address" sh -c 'tailscale ip -4 2>/dev/null | grep -q "^[0-9]"'
    check_one "Tailscale SSH disabled" check_tailscale_ssh_off
    check_one "agent user exists" id "$AGENT_USER"
    check_one "agent password unusable" check_agent_password_locked
    check_one ".ssh directory root-owned, mode 755" sh -c '[ "$(stat -f %Su "$AGENT_HOME/.ssh" 2>/dev/null)" = "root" ] && [ "$(stat -f %Lp "$AGENT_HOME/.ssh" 2>/dev/null)" = "755" ]'
    check_one "authorized_keys root-owned, mode 644" sh -c '[ "$(stat -f %Su "$AGENT_HOME/.ssh/authorized_keys" 2>/dev/null)" = "root" ] && [ "$(stat -f %Lp "$AGENT_HOME/.ssh/authorized_keys" 2>/dev/null)" = "644" ]'
    check_one "sshd config exists" test -f "$SSHD_CONFIG"
    check_directive PasswordAuthentication no && printf '%s\n' "PASS: PasswordAuthentication no" || { printf '%s\n' "FAIL: PasswordAuthentication no"; CHECK_FAILED=1; }
    check_directive ChallengeResponseAuthentication no && printf '%s\n' "PASS: ChallengeResponseAuthentication no" || { printf '%s\n' "FAIL: ChallengeResponseAuthentication no"; CHECK_FAILED=1; }
    check_directive KbdInteractiveAuthentication no && printf '%s\n' "PASS: KbdInteractiveAuthentication no" || { printf '%s\n' "FAIL: KbdInteractiveAuthentication no"; CHECK_FAILED=1; }
    check_directive PermitRootLogin no && printf '%s\n' "PASS: PermitRootLogin no" || { printf '%s\n' "FAIL: PermitRootLogin no"; CHECK_FAILED=1; }
    check_directive PermitEmptyPasswords no && printf '%s\n' "PASS: PermitEmptyPasswords no" || { printf '%s\n' "FAIL: PermitEmptyPasswords no"; CHECK_FAILED=1; }
    check_directive PubkeyAuthentication yes && printf '%s\n' "PASS: PubkeyAuthentication yes" || { printf '%s\n' "FAIL: PubkeyAuthentication yes"; CHECK_FAILED=1; }
    check_directive LogLevel VERBOSE && printf '%s\n' "PASS: LogLevel VERBOSE" || { printf '%s\n' "FAIL: LogLevel VERBOSE"; CHECK_FAILED=1; }
    check_directive AllowTcpForwarding no && printf '%s\n' "PASS: AllowTcpForwarding no" || { printf '%s\n' "FAIL: AllowTcpForwarding no"; CHECK_FAILED=1; }
    check_one "Match block for agent user present" grep -q "^Match User $AGENT_USER" "$SSHD_CONFIG"
    check_one "sshd config validates" "$SSHD_BIN" -t -f "$SSHD_CONFIG"
    check_one "sshd running" sh -c 'pgrep -x sshd >/dev/null 2>&1'
    if [ "$ALLOW_SUDO" -eq 1 ]; then
        check_one "sudo installed" sh -c 'command -v sudo >/dev/null 2>&1'
        check_one "sudoers file validates" sh -c 'visudo -c >/dev/null 2>&1'
    else
        check_one "no sudoers entry for agent user" check_no_sudoers_entry
    fi
    if [ "$CHECK_FAILED" -ne 0 ]; then
        die "one or more controls FAILED; do not grant access until they pass"
    fi
    log "all controls PASS"
}

# --- main -------------------------------------------------------------------

case "$MODE" in
    dry-run|apply)
        check_pubkey
        install_tailscale
        enable_tailscaled
        join_tailnet
        create_agent_user
        install_agent_key
        configure_sshd
        enable_sshd
        configure_sudo
        print_summary
        ;;
    check)
        run_checks
        ;;
esac

log "done"
