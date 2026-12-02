#!/usr/bin/env bash
# Full read-only sweep for the ils node: run after any post-provision change.
# Modeled on fleet_sweep.sh discipline (read-only, drift is the signal).
# Nov 29 2026 fix: a sub-script exiting nonzero (drift found) used to abort
# the whole sweep via set -e - but the point of a sweep is the FULL report.
# Every script now runs; drifters are counted and the sweep exits nonzero at
# the end with FINISHED set deliberately (the ABORT trap stays reserved for
# genuine mid-script aborts).
# logs-forward.sh added Nov 29 2026 (fleet loghost senders; includes the
# ils guest section because this sweep runs on the container host).
# 72-nodeexporter.sh added Nov 29 2026 (host exporter, fleet-wide; the
# container host is one of the observed nodes, so the sweep covers it
# here - the other nodes run the same script manually).
# 73-timed.sh added Nov 29 2026 (fleet time canonicalization: chrony +
# UTC + the NTP textfile emitter; same fleet-wide reasoning as 72).
# 75-opac-expose.sh added Dec 2 2026 (guest OPAC tailnet exposure: LXD
# proxy container:8080 -> guest:8080 + guest ufw allows; the bouncer's
# Caddy /opac/* upstream points here).
# 74-refresh.sh added Dec 2 2026 (item 12: per-source refresh automation,
# guest wrapper + weekly pubmed / monthly marc crons + freshness metrics).
source "$(dirname "$0")/common.sh"; require_root
FAILED=0
for script in 00-preflight.sh 10-lxd.sh 20-yottadb.sh 30-tarantool.sh 40-security.sh 45-clevis.sh 50-pforth.sh 60-backup.sh 70-monitoring.sh 72-nodeexporter.sh 73-timed.sh 74-refresh.sh 75-opac-expose.sh 85-drill.sh logs-forward.sh; do
    log "=== $script --check ==="
    if ! bash "$(dirname "$0")/$script" --check; then
        FAILED=$((FAILED+1))
    fi
done
if [[ "$FAILED" -gt 0 ]]; then
    log "node swept: $FAILED script(s) reported drift (see summaries above)"
    FINISHED=1
    exit 1
fi
log "node swept: all scripts clean (see per-script summaries above)"
finish
