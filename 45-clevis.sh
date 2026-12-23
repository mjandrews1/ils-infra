#!/usr/bin/env bash
# Clevis client half on container (Tang server lives on desktop - see
# tang-desktop.sh). The BIND itself is part of the manual disk-setup ritual
# (passphrase + bind + header backup together); this script installs the
# tooling and verifies the binding stays healthy.
source "$(dirname "$0")/common.sh"; require_root
YDB_DEV=$(findmnt -no SOURCE /var/lib/ils/ydb 2>/dev/null || true)
# clevis binds the LUKS CONTAINER, not the open mapper; and clevis 20 on 26.04
# ships no 'luks status' subcommand (both found live, Nov 29 2026). Derive the
# container device from crypttab via the mapper name.
LUKS_DEV=$(awk -v m="${YDB_DEV##*/}" '$1==m{print $2}' /etc/crypttab 2>/dev/null || true)
[[ "$MODE" == "apply" ]] && apt-get install -y clevis-luks clevis-systemd 2>/dev/null || true # TODO-verify package split on 26.04
do_ "clevis-luks installed" dpkg -s clevis-luks >/dev/null
if [[ -z "$YDB_DEV" ]]; then
    drift "ydb device not mounted; run disk setup first"
elif [[ -z "$LUKS_DEV" ]]; then
    drift "no crypttab entry to derive the LUKS container device"
else
    do_ "clevis binding on ydb device" bash -c 'clevis luks list -d "$0" 2>/dev/null | grep -q tang' "$LUKS_DEV"
    # End-to-end health: recover the passphrase WITHOUT unlocking (dry run of
    # the Tang round-trip via clevis luks pass; 'luks unlock -o' does not exist
    # on clevis 20). If desktop is down this drifts - the signal you want
    # before any reboot, not after. Never print the recovered passphrase.
    do_ "tang round-trip reachable" bash -c 's=$(clevis luks list -d "$0" | head -1 | cut -d: -f1); [ -n "$s" ] && clevis luks pass -d "$0" -s "$s" >/dev/null 2>&1' "$LUKS_DEV"
    do_ "crypttab uses clevis (no plaintext keyfile)" grep -q "none" /etc/crypttab
    # --- THE DEADLOCK BREAK (found Dec 23 2026, four boots of
    # evidence): stock ordering puts var-lib-ils-ydb.mount in
    # local-fs.target, and local-fs gates sysinit/basic -> networkd ->
    # tailscaled -> THE TAILNET, while the askpass needs the tailnet
    # to answer the very prompt that gates the mount: a perfect
    # deadlock - the 12h helper (reboot #4) ran into a network that
    # structurally could not exist while the prompt stood, and every
    # boot Dec 22-23 unlocked only by human fingers. noauto removes
    # the mount from local-fs (the network rises at ~1-2 min
    # INDEPENDENT of the prompt); x-systemd.wanted-by=multi-user.target
    # keeps the mount pulled at boot, still ordered after cryptsetup
    # by the fstab generator, so the now-working clevis unlock
    # completes before multi-user/guest/LXD need the path. FAILURE
    # MODE UPGRADE: if clevis ever genuinely fails, the HOST stays
    # reachable (ssh, journal-upload, the digest all work) - the
    # failure becomes observable instead of a dark console.
    FSTAB=/etc/fstab
    if [[ "$MODE" == "apply" ]] && \
       grep -qsE "^[^#].*[[:space:]]/var/lib/ils/ydb[[:space:]]" "$FSTAB" && \
       ! grep -sE "^[^#].*[[:space:]]/var/lib/ils/ydb[[:space:]]" "$FSTAB" | grep -qw noauto; then
        awk -v m="/var/lib/ils/ydb" '
            $0 ~ /^[[:space:]]*#/ { print; next }
            $2 == m && $4 !~ /(^|,)noauto(,|$)/ {
                $4 = "noauto,x-systemd.wanted-by=multi-user.target," $4
                print; next
            }
            { print }
        ' "$FSTAB" > "$FSTAB.new" && mv "$FSTAB.new" "$FSTAB"
    fi
    do_ "ydb mount noauto (the deadlock break: local-fs completes with the volume locked)" \
        bash -c 'grep -sE "^[^#].*[[:space:]]/var/lib/ils/ydb[[:space:]]" /etc/fstab | grep -qw noauto'
    do_ "ydb mount pulled by multi-user (the network no longer waits on the prompt)" \
        bash -c 'grep -sE "^[^#].*[[:space:]]/var/lib/ils/ydb[[:space:]]" /etc/fstab | grep -qs "x-systemd.wanted-by=multi-user.target"'
    # --- THE THIRD CUT (reboot #5's chain, Dec 23): the fstab noauto
    # removed the mount's gate on local-fs, but stock systemd still
    # orders SYSINIT.TARGET after CRYPTSETUP.TARGET, and cryptsetup.target
    # waits for the prompt: the boot still hung on the passphrase via
    # the second edge (tailscaled started one second AFTER Mark's
    # unlock; the helper's curl only ever succeeded post-hoc).
    # crypttab noauto removes the LAST edge: the cryptsetup unit stops
    # being a boot event entirely - it is pulled only by the ydb mount
    # (multi-user time), by which point the tailnet has been up for a
    # minute, so the askpass answers the prompt the moment it appears.
    # Failure posture completes: a genuine Tang outage leaves the host
    # fully up (ssh, journal-upload, digest alive) - only the volume waits.
    CRYPTTAB=/etc/crypttab
    MAPPER="${YDB_DEV##*/}"
    if [[ "$MODE" == "apply" ]] && \
       grep -qsE "^[[:space:]]*${MAPPER}[[:space:]]" "$CRYPTTAB" && \
       ! grep -sE "^[[:space:]]*${MAPPER}[[:space:]][^#]*noauto" "$CRYPTTAB" >/dev/null; then
        awk -v m="$MAPPER" '
            $1 == m && $4 !~ /(^|,)noauto(,|$)/ {
                $4 = ($4 == "" ? "noauto" : "noauto," $4)
                print; next
            }
            { print }
        ' "$CRYPTTAB" > "$CRYPTTAB.new" && mv "$CRYPTTAB.new" "$CRYPTTAB"
    fi
    do_ "crypttab noauto (the third cut: the prompt stops gating sysinit.target)" \
        grep -qE "^[[:space:]]*${MAPPER}[[:space:]][^#]*noauto" "$CRYPTTAB"
    # --- THE FOURTH CUT (reboot #6's chain, Dec 23): the prompt kept
    # gating the tailnet through sysinit <- cryptsetup.target even
    # with crypttab noauto (the unit started at 1.4s regardless), and
    # the prompt itself starts at ~1.4s - the "2:45 prompt" of every
    # journal read was the pre-NTP clock lag (~2:44), the same phantom
    # as the "mounts finish before the unlock". STOP CHASING EDGES:
    # make tailscaled independent of the boot transaction entirely -
    # DefaultDependencies=no (no implicit After=basic.target), pulled
    # by a sysinit.target.wants symlink (starts at ~1-2s),
    # Restart=on-failure to ride out a missing /dev/net/tun in the
    # first seconds (never order on the tun DEVICE unit - a missing
    # device dependency is exactly the bug class this saga is about).
    # The tailnet then rises at ~10-20s (LAN DHCP pace), the askpass
    # (never gated) answers the prompt at ~25-30s, and the unlock
    # completes while the rest of the boot is still deciding what to
    # be. The three earlier cuts stay - each removed a real gate;
    # this one makes the question moot.
    if [[ "$MODE" == "apply" ]]; then
        mkdir -p /etc/systemd/system/tailscaled.service.d
        printf '%s\n' '[Unit]' \
            'DefaultDependencies=no' \
            'After=systemd-journald.socket systemd-udevd-control.socket' \
            '[Service]' \
            'Restart=on-failure' \
            'RestartSec=2' \
            > /etc/systemd/system/tailscaled.service.d/50-ils-early-tailnet.conf
        mkdir -p /etc/systemd/system/sysinit.target.wants
        ln -sfn /usr/lib/systemd/system/tailscaled.service \
            /etc/systemd/system/sysinit.target.wants/tailscaled.service
        systemctl daemon-reload
    fi
    do_ "tailscaled early-boot drop-in (DefaultDependencies=no + Restart=on-failure)" \
        bash -c 'grep -qF "DefaultDependencies=no" "$1" && grep -qF "Restart=on-failure" "$1"' x \
            /etc/systemd/system/tailscaled.service.d/50-ils-early-tailnet.conf
    do_ "tailscaled pulled by sysinit.target (the tailnet independent of the boot transaction)" \
        test -L /etc/systemd/system/sysinit.target.wants/tailscaled.service
    # --- BOOT-UNLOCK WAIT FIX (found live Dec 22 2026, the first host
    # reboot since provisioning: the askpass fired 2m45s into boot,
    # retried BOTH bound Tangs ~2/s for ~15s, and gave up BEFORE the
    # tailnet finished connecting - the console passphrase stayed the
    # fallback by design, but the auto-unlock must WAIT for the tailnet,
    # not race it. THE HELPER derives the bound Tang URLs LIVE from
    # `clevis luks list` at each boot (a rebinding needs no re-apply);
    # the drop-in runs it as ExecStartPre on the askpass service. It
    # NEVER fails - exit 0 on timeout = today's behavior exactly (the
    # console prompt stays intact; a failed ExecStartPre would ABORT
    # the askpass entirely, worse than waiting). It releases the moment
    # EITHER bound Tang answers /adv: both are tailnet-bound, so one
    # answering proves the tailnet path is up. Max wait 12 HOURS -
    # reboot #3's decisive read: the tailnet cannot rise until the
    # LXD snap ns mounts finish (basic.target <- local-fs <- the
    # mounts), and THOSE took 90 MINUTES that boot; the prompt stands
    # the whole time and a human can always type, so the long window
    # is free insurance. TimeoutStartSec=0 in the drop-in is the
    # OTHER half of the same lesson: systemd's default 90s start
    # timeout KILLED the ExecStartPre at 23:37:39 in reboot #3 -
    # "start-pre operation timed out... Failed with result 'timeout'"
    # - so without it no window length matters. The After=tailscaled
    # edge from the first version is
    # GONE - reboot #2 showed the askpass start time is governed by the
    # stock network-online ordering anyway, and an edge onto tailscaled
    # only adds a hang risk (tailscaled stuck activating = askpass
    # stuck queued); the helper IS the dependency.)
    if [[ "$MODE" == "apply" ]]; then
        cat > /usr/local/sbin/ils-tang-wait.sh << 'TANGWAIT_EOF'
#!/usr/bin/env bash
# Wait until at least one bound Tang answers (staged by 45-clevis.sh).
# $1 = the LUKS container device (baked at apply time). Up to 12 HOURS
# (reboot #3: the tailnet cannot rise until basic.target <- local-fs <-
# the LXD snap ns mounts, which took 90 MINUTES that boot - a 30-min
# window would have expired at 00:06 while the prompt stood until
# 01:06; the console prompt is up the whole time and a human can
# always type, so a long window is free insurance). 2s between tries,
# exit 0 ALWAYS.
set -u
urls=$(clevis luks list -d "$1" 2>/dev/null | grep -o 'http://[^"]*' | sort -u) || true
[ -n "$urls" ] || exit 0
for i in $(seq 1 21600); do
    for u in $urls; do
        curl -fs --max-time 2 "$u/adv" >/dev/null 2>&1 && exit 0
    done
    sleep 2
done
exit 0
TANGWAIT_EOF
        chmod 755 /usr/local/sbin/ils-tang-wait.sh
        mkdir -p /etc/systemd/system/clevis-luks-askpass.service.d
        printf '%s\n' '[Service]' \
            "ExecStartPre=/usr/local/sbin/ils-tang-wait.sh $LUKS_DEV" \
            'TimeoutStartSec=0' \
            > /etc/systemd/system/clevis-luks-askpass.service.d/50-ils-tailnet-wait.conf
        systemctl daemon-reload
    fi
    do_ "tang-wait helper staged, executable" test -x /usr/local/sbin/ils-tang-wait.sh
    do_ "askpass drop-in staged (tang wait + TimeoutStartSec=0 - the 90s kill found live in reboot #3)" \
        bash -c 'grep -qF "ExecStartPre=/usr/local/sbin/ils-tang-wait.sh" "$1" && grep -qF "TimeoutStartSec=0" "$1"' x \
            /etc/systemd/system/clevis-luks-askpass.service.d/50-ils-tailnet-wait.conf
fi
finish
