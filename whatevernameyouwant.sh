#!/usr/bin/env bash
# ============================================================================
# Finds AWS Backup plans whose name starts with a prefix and that are UNUSED,
# shows them in a table, asks for confirmation, then removes each plan's
# resource assignments and deletes the plan.
#
# This script NEVER deletes backups (recovery points). They stay in their
# vaults until their retention ends.
#
# Runs as the identity CloudShell is signed in with (one account per run).
#
# Columns:
#   LAST_RUN    last time the plan's schedule fired (NEVER if it never fired)
#   JOBS_30D    backup jobs the plan created in the last 30 days
#   RP_30D      recovery points the plan created in the last 30 days
#   RP_ALL      recovery points the plan created, any age (kept either way)
#
# Default mode - a plan is UNUSED when:
#   LAST_RUN is NEVER, JOBS_30D = 0 and RP_ALL = 0
#
# --ignore-last-run - a plan is UNUSED when:
#   JOBS_30D = 0 and RP_30D = 0
#   (the last run date and recovery points older than 30 days are ignored;
#    those older recovery points are NOT deleted)
#
# In both modes the plan must also be older than MIN_AGE_DAYS (else TOO-NEW).
# IN-USE and TOO-NEW plans, and their resource assignments, are never touched.
#
# Usage (in CloudShell, after Actions > Upload file):
#   chmod +x "scriptname".sh
#   ./"scriptname".sh                       # all enabled regions, prefix BKP
#   ./"scriptname".sh --ignore-last-run     # judge by last-30-day activity only
#   ./"scriptname".sh --prefix BACKUP-      # different prefix
#   ./"scriptname".sh --regions "eu-west-1 eu-west-3"
#   ./"scriptname".sh --list-only           # table only, never asks to delete
#   ./"scriptname".sh --min-age-days 7      # 0 turns the age check off
#
# Permissions: backup:ListBackupPlans, backup:ListBackupSelections,
#   backup:ListBackupJobs, backup:ListBackupVaults, backup:ListRecoveryPointsByBackupVault,
#   backup:DeleteBackupSelection, backup:DeleteBackupPlan,
#   ec2:DescribeRegions, sts:GetCallerIdentity
# =============================================================================
set -uo pipefail

PREFIX="${PREFIX:-NONE}"; REGIONS="${REGIONS:-all}"; MIN_AGE_DAYS=30; LIST_ONLY=false; IGNORE_LAST=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix)          PREFIX="$2"; shift 2 ;;
    --regions)         REGIONS="$2"; shift 2 ;;
    --min-age-days)    MIN_AGE_DAYS="$2"; shift 2 ;;
    --list-only)       LIST_ONLY=true; shift ;;
    --ignore-last-run) IGNORE_LAST=true; shift ;;
    -h|--help)         sed -n '2,45p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (use --help)" >&2; exit 2 ;;
  esac
done
[[ "$MIN_AGE_DAYS" =~ ^[0-9]+$ ]] || { echo "--min-age-days must be a whole number >= 0" >&2; exit 2; }

ACCT=$(aws sts get-caller-identity --query Account --output text) || { echo "Cannot read credentials." >&2; exit 1; }
[[ "$REGIONS" == "all" ]] && REGIONS=$(aws ec2 describe-regions --query 'Regions[].RegionName' --output text)
SINCE=$(date -u -d "-30 days" +%Y-%m-%dT%H:%M:%SZ)
CUTOFF=$(date -u -d "-${MIN_AGE_DAYS} days" +%s)
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
LOG="backup-plan-cleanup-${ACCT}-${STAMP}.csv"
echo "account,region,plan_id,plan_name,last_run,assignments,jobs_30d,rp_30d,rp_all,status,action,detail" > "$LOG"

FMT='%-12s %-15s %-30s %-38s %-20s %-11s %-8s %-6s %-6s %s\n'
header() { printf "$FMT" ACCOUNT REGION PLAN_NAME PLAN_ID LAST_RUN ASSIGNMENTS JOBS_30D RP_30D RP_ALL STATUS; }
CANDIDATES=()   # region<TAB>plan_id<TAB>name<TAB>last_run<TAB>assignments<TAB>jobs<TAB>rp30<TAB>rpall
N_INUSE=0; N_NEW=0; N_IDLE_INUSE=0

if $IGNORE_LAST; then MODE="last-30-day jobs and recovery points (last run ignored)"
else MODE="last run + last-30-day jobs + all recovery points"; fi
echo "Account $ACCT | prefix '$PREFIX' | min age ${MIN_AGE_DAYS}d | scanning $(wc -w <<< "$REGIONS") region(s)"
echo "Check: $MODE | recovery points are never deleted"
echo
echo "== All plans starting with '$PREFIX' =="
header
for R in $REGIONS; do
  PLANS=$(aws backup list-backup-plans --region "$R" \
    --query "BackupPlansList[?starts_with(BackupPlanName, '${PREFIX}')].[BackupPlanName,BackupPlanId,LastExecutionDate,CreationDate]" \
    --output text 2>&1) || { echo "WARNING: $R skipped: $(head -c 150 <<< "$PLANS")" >&2; continue; }
  [[ -z "$PLANS" ]] && continue
  # Plan IDs behind backup jobs (last 30 days) and recovery points (last 30 days / any age) in this region
  JOB_PLANS=$(aws backup list-backup-jobs --region "$R" --by-created-after "$SINCE" \
    --query 'BackupJobs[].CreatedBy.BackupPlanId' --output text | tr '\t' '\n')
  RP_ALL_PLANS=""; RP_30_PLANS=""
  for V in $(aws backup list-backup-vaults --region "$R" --query 'BackupVaultList[].BackupVaultName' --output text); do
    RP_ALL_PLANS+=$(aws backup list-recovery-points-by-backup-vault --region "$R" --backup-vault-name "$V" \
      --query 'RecoveryPoints[].CreatedBy.BackupPlanId' --output text 2>/dev/null | tr '\t' '\n')$'\n'
    RP_30_PLANS+=$(aws backup list-recovery-points-by-backup-vault --region "$R" --backup-vault-name "$V" \
      --by-created-after "$SINCE" \
      --query 'RecoveryPoints[].CreatedBy.BackupPlanId' --output text 2>/dev/null | tr '\t' '\n')$'\n'
  done
  while IFS=$'\t' read -r NAME ID LAST CREATED; do
    [[ -z "$ID" ]] && continue
    N=$(aws backup list-backup-selections --region "$R" --backup-plan-id "$ID" \
      --query 'length(BackupSelectionsList)' --output text)
    J=$(grep -cx "$ID" <<< "$JOB_PLANS")
    RP30=$(grep -cx "$ID" <<< "$RP_30_PLANS")
    RPALL=$(grep -cx "$ID" <<< "$RP_ALL_PLANS")
    [[ -z "$LAST" || "$LAST" == "None" ]] && LAST="NEVER"
    if $IGNORE_LAST; then
      [[ "$J" != "0" || "$RP30" != "0" ]] && USED=true || USED=false
    else
      [[ "$LAST" != "NEVER" || "$J" != "0" || "$RPALL" != "0" ]] && USED=true || USED=false
      [[ "$J" == "0" && "$RP30" == "0" ]] && $USED && N_IDLE_INUSE=$((N_IDLE_INUSE+1))
    fi
    if $USED; then S="IN-USE"; N_INUSE=$((N_INUSE+1))
    elif (( $(date -u -d "$CREATED" +%s) > CUTOFF )); then S="TOO-NEW"; N_NEW=$((N_NEW+1))
    else S="UNUSED"; CANDIDATES+=("$R"$'\t'"$ID"$'\t'"$NAME"$'\t'"${LAST:0:19}"$'\t'"$N"$'\t'"$J"$'\t'"$RP30"$'\t'"$RPALL"); fi
    printf "$FMT" "$ACCT" "$R" "$NAME" "$ID" "${LAST:0:19}" "$N" "$J" "$RP30" "$RPALL" "$S"
    echo "$ACCT,$R,$ID,$NAME,${LAST:0:19},$N,$J,$RP30,$RPALL,$S,LISTED," >> "$LOG"
  done <<< "$PLANS"
done

echo
echo "Summary: ${#CANDIDATES[@]} UNUSED | $N_INUSE IN-USE (kept) | $N_NEW TOO-NEW (kept)"
if (( N_IDLE_INUSE > 0 )); then
  echo "Note: $N_IDLE_INUSE IN-USE plan(s) had no jobs and no new recovery points in the last 30 days."
  echo "      Re-run with --ignore-last-run to include them (their existing recovery points are kept)."
fi
if (( ${#CANDIDATES[@]} == 0 )) || $LIST_ONLY; then echo "Nothing deleted. Log: $LOG"; exit 0; fi

echo
echo "== Plans that WILL BE DELETED (resource assignments removed first, recovery points kept) =="
header
TOTAL_SEL=0; TOTAL_RP=0
for C in "${CANDIDATES[@]}"; do
  IFS=$'\t' read -r R ID NAME LAST N J RP30 RPALL <<< "$C"
  printf "$FMT" "$ACCT" "$R" "$NAME" "$ID" "$LAST" "$N" "$J" "$RP30" "$RPALL" "UNUSED"
  TOTAL_SEL=$((TOTAL_SEL+N)); TOTAL_RP=$((TOTAL_RP+RPALL))
done
echo
echo "${#CANDIDATES[@]} plan(s) and $TOTAL_SEL resource assignment(s) will be removed."
echo "$TOTAL_RP existing recovery point(s) created by these plans will be KEPT in their vaults."
read -r -p "Type DELETE to continue, anything else to cancel: " ANSWER
if [[ "$ANSWER" != "DELETE" ]]; then echo "Cancelled. Nothing deleted. Log: $LOG"; exit 0; fi
echo

for C in "${CANDIDATES[@]}"; do
  IFS=$'\t' read -r R ID NAME SCAN_LAST _ _ _ _ <<< "$C"
  # Re-check just before deleting: last run unchanged since the scan, and still no recent jobs
  NOW_LAST=$(aws backup list-backup-plans --region "$R" \
    --query "BackupPlansList[?BackupPlanId=='${ID}'].LastExecutionDate | [0]" --output text)
  [[ -z "$NOW_LAST" || "$NOW_LAST" == "None" ]] && NOW_LAST="NEVER"
  NOW_J=$(aws backup list-backup-jobs --region "$R" --by-created-after "$SINCE" \
    --query "length(BackupJobs[?CreatedBy.BackupPlanId=='${ID}'])" --output text)
  if [[ "${NOW_LAST:0:19}" != "$SCAN_LAST" || "$NOW_J" != "0" ]]; then
    echo "SKIPPED  $R $NAME (plan ran or created a job since the scan)"
    echo "$ACCT,$R,$ID,$NAME,,,,,,UNUSED,SKIPPED,changed since scan" >> "$LOG"; continue
  fi
  SELS=$(aws backup list-backup-selections --region "$R" --backup-plan-id "$ID" \
    --query 'BackupSelectionsList[].SelectionId' --output text)
  FAIL=""; NSEL=0
  for SEL in $SELS; do
    if aws backup delete-backup-selection --region "$R" --backup-plan-id "$ID" --selection-id "$SEL" 2>/dev/null; then
      NSEL=$((NSEL+1)); echo "$ACCT,$R,$ID,$NAME,,,,,,UNUSED,ASSIGNMENT-REMOVED,$SEL" >> "$LOG"
    else FAIL="could not remove assignment $SEL"; fi
  done
  if [[ -z "$FAIL" ]] && ERR=$(aws backup delete-backup-plan --region "$R" --backup-plan-id "$ID" 2>&1 >/dev/null); then
    echo "DELETED  $R $NAME (removed $NSEL resource assignment(s); recovery points kept)"
    echo "$ACCT,$R,$ID,$NAME,,$NSEL,,,,UNUSED,DELETED," >> "$LOG"
  else
    D="${FAIL:-$(tr ',\n' '; ' <<< "$ERR")}"
    echo "FAILED   $R $NAME ($D)"
    echo "$ACCT,$R,$ID,$NAME,,,,,,UNUSED,FAILED,$D" >> "$LOG"
  fi
done
echo
echo "Done. Log: $LOG"
