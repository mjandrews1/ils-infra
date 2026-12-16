#!/usr/bin/env bash
# 98-ssh-hardening.sh - the Dec 16 2026 stink-eye fix #1 (the flip half;
# the deploy half is Mark's ssh-copy-id pass + the overnight key-proof
# window). Turns off SSH password authentication fleet-wide: every login
# today used passwords (observed live Dec 16), so one phished password =
# fleet. The fix is KEY-ONLY ssh: an ed25519 in mark's authorized_keys
# with the fleet marker, then passwords are refused at the door.
#
# LOCKOUT GUARD (the design's spine): the flip REFUSES unless
# /home/mark/.ssh/authorized_keys carries an ed25519 entry with the
# "mark-fleet" marker - apply cannot strand the console-less path.
# Recovery if ever needed: physical console on the minis (all are local).
# Existing sessions survive the restart (per-connection sshd children).
source "$(dirname "$0")/common.sh"; require_root
# No host guard: fleet-wide by design (every node, desktop included
# through the soak - one password fewer everywhere).
MARKKEYS=/home/mark/.ssh/authorized_keys
CONF=/etc/ssh/sshd_config.d/00-ils-keyonly.conf
# --- lockout guard: a fleet-marker ed25519 key must ALREADY be installed ---
if ! grep -q "ssh-ed25519" "$MARKKEYS" 2>/dev/null || ! grep -q "mark-fleet" "$MARKKEYS" 2>/dev/null; then
    log "REFUSING: no ed25519 fleet-marker key in $MARKKEYS - deploy first (ssh-copy-id), prove key login (ssh -o PasswordAuthentication=no), then re-run"
    exit 3
fi
do_ "mark's authorized_keys carries the fleet ed25519" bash -c 'grep -q ssh-ed25519 "$0" && grep -q mark-fleet "$0"' "$MARKKEYS"
# --- the flip: sshd_config.d drop-in (no conffile surgery; sshd reads .d) ---
if [[ "$MODE" == "apply" ]] && ! file_contains "$CONF" "PasswordAuthentication no"; then
    mkdir -p /etc/ssh/sshd_config.d
    # LEXICAL-ORDER HONESTY (found live on container, Dec 16 2026):
    # first-match-wins applies ACROSS the snippets too, in lexical
    # order - the old 60- name lost to Ubuntu's cloud-image
    # 60-cloudimg-settings.conf (PasswordAuthentication yes; 'c'
    # sorts before 'i'). The 00- name wins over every shipped
    # snippet. Remove the stale 60- file so one truth remains.
    rm -f /etc/ssh/sshd_config.d/60-ils-keyonly.conf
    printf '%s\n' '# 98-ssh-hardening.sh (Dec 16 2026): key-only SSH, fleet convention' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' > "$CONF"
fi
# Competitor census (for the record): every drop-in directive on the field
log "sshd_config.d password directives: $(grep -H '^PasswordAuthentication' /etc/ssh/sshd_config.d/*.conf 2>/dev/null | tr '\n' '; ')"
do_ "key-only drop-in present" file_contains "$CONF" "PasswordAuthentication no"
# --- config sanity BEFORE restart (sshd -t = the abort-on-broken guard) ---
do_ "sshd config valid (sshd -t)" sshd -t
# --- activate (per-connection daemons: existing sessions survive) ---
[[ "$MODE" == "apply" ]] && { systemctl restart ssh 2>/dev/null || systemctl restart sshd; }
do_ "password authentication OFF" bash -c 'sshd -T 2>/dev/null | grep -q "^passwordauthentication no"'
do_ "keyboard-interactive OFF" bash -c 'sshd -T 2>/dev/null | grep -q "^kbdinteractiveauthentication no"'
[[ "$MODE" == "apply" ]] && log "flip complete: ssh is key-only here; the overnight proof window (one key login per node per day) keeps the evidence coming"
[[ "$MODE" == "check" ]] && log "check complete: apply when ready (drift lines above are what the flip will change)"
finish
