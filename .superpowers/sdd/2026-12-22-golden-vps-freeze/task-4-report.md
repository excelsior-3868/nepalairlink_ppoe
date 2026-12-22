# Task 4 report: runbook uses Freeze VPS

Status: done. Changes in deploy/ha/RUNBOOK.md and frontend/src/pages/DeploymentGuide.tsx.

- T+0 row: Freeze VPS action (FREEZE VPS + 2FA), CLI fallback /opt/golden-ha/deploy/ha/freeze-vps.sh --freeze; checks kept plus Frozen on HA page and `grep -c '^#FREEZE '` = 3; T+5 RADIUS stated as separate manual step.
- Both rollbacks: hand crontab/guard/maintenance/compose-start commands replaced by Unfreeze VPS / freeze-vps.sh --unfreeze (guard starts the services; check docker ps). RADIUS/marker/DB steps kept. Checks use #FREEZE count.
- Notes: install-ha refusal / deploy DB-only while frozen; manual flag deletion recovery.
- T+35 / T+40 checks per controller ruling (backend container airlink-backend-golden, from docker-compose.local.yml).
- Phase 1 "#T0" reference updated to "#FREEZE ".
- DeploymentGuide: one line on Freeze VPS as first migration-day step.

Verify: script-existence grep|xargs ls OK; build result below.
Build: npm run build exit 0 (tracked build output restored).
