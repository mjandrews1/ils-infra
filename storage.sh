#!/usr/bin/env bash
# The other half of 60-backup.sh: 60 runs on container; THIS prepares the
# target the sftp: URL names. Implements gap-audit item 3. The one manual
# step, like all secrets: container's SSH public key goes into
# /srv/ils-restic/.ssh/authorized_keys by hand (below, marked MANUAL).
source "$(dirname "$0")/common.sh"; require_root
# Host guard (found live Nov 29 2026): a buffered-paste session executed
# this script on the CONTAINER - it created a phantom ils user, installed
# restic, and made /srv/ils-restic there before the loud FAIL stopped it
# (pre-trap it would have sailed on into the sshd Match block and a ufw
# enable on the wrong host). Node-specific scripts refuse wrong hosts.
[[ "$(hostname -s)" == "storage" ]] || { log "storage.sh is for storage only (this host: $(hostname -s)); refusing"; exit 3; }
TGT=/srv/ils-restic
# --- user: dedicated, no shell, no password login ever ---
[[ "$MODE" == "apply" ]] && { id ils >/dev/null 2>&1 || useradd -r -m -d "$TGT" -s /usr/sbin/nologin ils; }
do_ "ils user exists" id ils
[[ "$MODE" == "apply" ]] && apt-get install -y restic
do_ "restic installed" command -v restic
# --- target dir: owned by ils, mode 700 (backups are ciphertext; access still least-privilege) ---
[[ "$MODE" == "apply" ]] && { mkdir -p "$TGT/.ssh"; chown -R ils:ils "$TGT"; chmod 700 "$TGT" "$TGT/.ssh"; }
do_ "target dir exists" test -d "$TGT"
# --- key auth: MANUAL step (identity of the key is a secret-adjacent decision) ---
# on container, inside the guest: ssh-keygen -t ed25519 -f /etc/ils/storage_key -N ''
# pull to container host: sudo lxc file pull ils/etc/ils/storage_key.pub /tmp/
#   NB: lxc file pull preserves the guest file mode (root 600 under umask 077),
#   so chown it to yourself before scp. NB2: snap-confined lxc file pull
#   cannot write to host /tmp (found live Nov 29 2026) - pull into a home dir.
# copy over: scp /home/mark/storage_key.pub storage:~   (as mark@storage; root
#   ssh is disabled on storage, found live Nov 29 2026)
# then on storage:
#   sudo install -m 600 -o ils -g ils /home/mark/storage_key.pub $TGT/.ssh/authorized_keys
do_ "authorized_keys present with mode 600" \
    bash -c 'test -f "$0"/.ssh/authorized_keys && stat -c "%a" "$0"/.ssh/authorized_keys | grep -qx 600' "$TGT"
# End-to-end sftp from container is verified ON container (60-backup.sh first
# run); this script cannot test it from storage itself.
log "MANUAL follow-up: verify end-to-end from container once the key is staged (sftp -o BatchMode=yes -i /etc/ils/storage_key ils@storage)"
# --- sshd: sftp-only service for the ils account. Its shell is nologin,
# which breaks the stock EXTERNAL sftp-server subsystem (sshd launches it
# through the user's shell, and nologin exits before the sftp version
# packet: "error receiving version packet from server: packet too long",
# found live Nov 29 2026). internal-sftp is served in-process and is the
# standard sftp-only-account mechanism. Match blocks must stay at the END
# of sshd_config; append-only with idempotent guard + sshd -t before reload.
if [[ "$MODE" == "apply" ]] && ! grep -q "^Match User ils" /etc/ssh/sshd_config; then
    printf '%s\n' 'Match User ils' '    ForceCommand internal-sftp' >> /etc/ssh/sshd_config
    /usr/sbin/sshd -t && systemctl reload ssh
fi
do_ "sshd internal-sftp for ils user" \
    bash -c 'grep -A1 "^Match User ils" /etc/ssh/sshd_config | grep -q "ForceCommand internal-sftp"'
# --- firewall: ssh only from the tailnet, never WAN (storage has no public face) ---
# ufw is absent from the minimized storage image ("ufw: command not found"
# at this line, found live Nov 29 2026) - install before configuring.
[[ "$MODE" == "apply" ]] && apt-get install -y ufw
[[ "$MODE" == "apply" ]] && { ufw allow in on tailscale0 to any port 22 proto tcp comment 'restic/ssh from fleet only'; ufw --force enable; }
do_ "ufw active on storage" ufw status | grep -q "Status: active"
# --- restic repo init: deliberate non-action ---
# No repo init from the storage side; the repository is born on container
# (first 60-backup.sh run), since the password file (and ownership of the
# repo) lives there.
do_ "restic repo initialized (by container, not here)" test -d "$TGT/keys" || drift "repo not yet initialized (expected until first backup run from container)"
finish
