#!/bin/bash
# GCP Ubuntu lab startup script. Run as root (or with sudo).
# LAB ONLY: known password and passwordless sudo are not production-safe.
set -Eeuo pipefail
umask 077

ADMIN_USER=gcpadmin
ADMIN_PASSWORD=${GCPADMIN_PASSWORD:-lab-password}
SUDO_FILE=/etc/sudoers.d/99-gcpadmin
SSH_FILE=/etc/ssh/sshd_config.d/00-00-local-password-auth.conf
SSHD=/usr/sbin/sshd
tmpdir=
sudo_changed=0
ssh_changed=0
committed=0

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
cleanup() {
    local rc=$?
    trap - EXIT
    if (( ! committed )); then
        if (( ssh_changed )); then
            if [[ -f "$tmpdir/ssh.old" ]]; then
                cp -p -- "$tmpdir/ssh.old" "$SSH_FILE"
            else
                rm -f -- "$SSH_FILE"
            fi
            if "$SSHD" -t; then
                systemctl reload-or-restart ssh.service || true
            fi
        fi
        if (( sudo_changed )); then
            if [[ -f "$tmpdir/sudo.old" ]]; then
                cp -p -- "$tmpdir/sudo.old" "$SUDO_FILE"
            else
                rm -f -- "$SUDO_FILE"
            fi
        fi
    fi
    [[ -z "$tmpdir" ]] || rm -rf -- "$tmpdir"
    exit "$rc"
}
trap cleanup EXIT
trap 'printf "ERROR: Script failed at line %s\n" "$LINENO" >&2' ERR

[[ "$EUID" -eq 0 ]] || die "Run using sudo bash or as a GCP startup script."
[[ -n "$ADMIN_PASSWORD" && "$ADMIN_PASSWORD" != *$'\n'* && "$ADMIN_PASSWORD" != *$'\r'* ]] || die "Password must be nonempty and single-line."
for cmd in useradd usermod chpasswd getent visudo sudo runuser systemctl install grep mktemp; do
    command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
done
[[ -x "$SSHD" ]] || die "OpenSSH server is not installed."

# Do not disable OS Login or override cloud IAM policy automatically.
if command -v curl >/dev/null; then
    metadata=http://metadata.google.internal/computeMetadata/v1
    oslogin=$(curl -fsS --connect-timeout 2 --max-time 3 -H 'Metadata-Flavor: Google' "$metadata/instance/attributes/enable-oslogin" 2>/dev/null || true)
    if [[ -z "$oslogin" ]]; then
        oslogin=$(curl -fsS --connect-timeout 2 --max-time 3 -H 'Metadata-Flavor: Google' "$metadata/project/attributes/enable-oslogin" 2>/dev/null || true)
    fi
    [[ "${oslogin,,}" != true ]] || die "OS Login is enabled. Use IAM-managed SSH instead."
fi

mkdir -p /etc/sudoers.d /etc/ssh/sshd_config.d /run/sshd
"$SSHD" -t
visudo -c

# Create the designated local administrator if absent.
if ! getent passwd "$ADMIN_USER" >/dev/null; then
    useradd -m -s /bin/bash "$ADMIN_USER"
fi
# Refuse to modify an account that exists only in an external identity provider.
grep -q "^$ADMIN_USER:" /etc/passwd || die "$ADMIN_USER is not a local account."
usermod -aG sudo "$ADMIN_USER"

tmpdir=$(mktemp -d)
[[ ! -e "$SUDO_FILE" ]] || cp -p -- "$SUDO_FILE" "$tmpdir/sudo.old"
[[ ! -e "$SSH_FILE" ]] || cp -p -- "$SSH_FILE" "$tmpdir/ssh.old"

# Install and validate the passwordless sudo rule.
printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$ADMIN_USER" > "$tmpdir/sudo.new"
chmod 440 "$tmpdir/sudo.new"
visudo -cf "$tmpdir/sudo.new"
sudo_changed=1
install -o root -g root -m 440 "$tmpdir/sudo.new" "$SUDO_FILE"
visudo -c

# Preserve public-key SSH; disable password login except for the lab account.
cat > "$tmpdir/ssh.new" <<'SSHCONF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin no
UsePAM yes

Match User gcpadmin
    PasswordAuthentication yes
Match all
SSHCONF
ssh_changed=1
install -o root -g root -m 644 "$tmpdir/ssh.new" "$SSH_FILE"
"$SSHD" -t

# Check effective values, not merely the contents of the drop-in.
admin_settings=$("$SSHD" -T -C user=gcpadmin,host=localhost,addr=127.0.0.1)
root_settings=$("$SSHD" -T -C user=root,host=localhost,addr=127.0.0.1)
for setting in 'passwordauthentication yes' 'pubkeyauthentication yes' 'kbdinteractiveauthentication no' 'permitrootlogin no' 'usepam yes' 'authenticationmethods any'; do
    grep -Fxq "$setting" <<< "$admin_settings" || die "Unexpected effective SSH setting: $setting"
done
grep -Fxq 'passwordauthentication no' <<< "$root_settings" || die "Password access is not limited to the lab user."
grep -Fxq 'permitrootlogin no' <<< "$root_settings" || die "Root SSH is not disabled."

# Reset the password on each run, as in the supplied lab script.
printf '%s:%s\n' "$ADMIN_USER" "$ADMIN_PASSWORD" | chpasswd
unset ADMIN_PASSWORD GCPADMIN_PASSWORD

systemctl reload-or-restart ssh.service
systemctl is-active --quiet ssh.service
[[ "$(runuser -u "$ADMIN_USER" -- sudo -n whoami)" == root ]] || die "Passwordless sudo verification failed."

committed=1
printf '\nHostname: '; hostname
printf '\nAdministrator account:\n'; id "$ADMIN_USER"
printf '\nPasswordless sudo: verified (root)\n'
printf '\nEffective SSH settings for %s:\n' "$ADMIN_USER"
grep -E '^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|permitrootlogin|usepam|authenticationmethods) ' <<< "$admin_settings"
printf '\nSTARTUP SCRIPT COMPLETED SUCCESSFULLY\n'
