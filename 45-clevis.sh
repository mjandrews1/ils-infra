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
fi
finish
