# Backup plan cleaner

Finds AWS Backup plans whose name starts with a chosen prefix and that show no backup activity, lists them for review, and deletes them only after you confirm. It runs in AWS CloudShell as the identity you are signed in with, one account per run.

The script never deletes backups (recovery points). They stay in their vaults.

## Features

- Scans every Region enabled for the account, or only the Regions you choose.
- Matches plans by name prefix (default `none`). The match is case-sensitive and only checks the start of the name.
- Shows a table of every matching plan with its last run, resource assignments, recent jobs, recovery points, and status.
- Shows a second table with only the plans that will be deleted, plus the number of resource assignments that will be removed and the number of existing backups that will be kept.
- Asks you to type `DELETE` before changing anything. Any other answer cancels.
- Checks each plan again just before deleting it, and skips it if it ran or created a job since the scan.
- Removes each plan's resource assignments first, then deletes the plan.
- Writes a CSV log of every run.
- If one plan fails to delete, the script logs it and moves on to the next.

## Requirements

- AWS CloudShell, or any Linux shell with AWS CLI v2 and GNU `date`.
- These permissions for the signed-in role:
  - `backup:ListBackupPlans`
  - `backup:ListBackupSelections`
  - `backup:ListBackupJobs`
  - `backup:ListBackupVaults`
  - `backup:ListRecoveryPointsByBackupVault`
  - `backup:DeleteBackupSelection`
  - `backup:DeleteBackupPlan`
  - `ec2:DescribeRegions`
  - `sts:GetCallerIdentity`

## Setup

1. Open CloudShell in the account you want to clean up.
2. Choose **Actions > Upload file** and upload `cleanup-unused-backup-plans.sh`.
3. Make it executable:

```bash
chmod +x cleanup-unused-backup-plans.sh
```

## Options

| Option | Default | Description |
|---|---|---|
| `--prefix TEXT` | `BKP` | Only plans whose name starts with this text |
| `--regions "r1 r2"` | all enabled Regions | Limit the scan to these Regions |
| `--min-age-days N` | `30` | Skip plans created less than N days ago. `0` turns this check off |
| `--ignore-last-run` | off | Judge plans by the last 30 days of activity only (see "How plans are classified") |
| `--list-only` | off | Show the table and exit without asking to delete |
| `--help` | | Show usage |

## Usage

Review first, without deleting anything:

```bash
./cleanup-unused-backup-plans.sh --list-only
```

Review and then delete after confirmation:

```bash
./cleanup-unused-backup-plans.sh
```

Plans that ran but never backed anything up:

```bash
./cleanup-unused-backup-plans.sh --ignore-last-run
```

Different prefix, specific Regions, no age check:

```bash
./cleanup-unused-backup-plans.sh --prefix BACKUP- --regions "eu-west-1 eu-west-3" --min-age-days 0
```

## Table columns

| Column | Meaning |
|---|---|
| `LAST_RUN` | Last time the plan's schedule fired, or `NEVER` |
| `ASSIGNMENTS` | Number of resource assignments on the plan |
| `JOBS_30D` | Backup jobs the plan created in the last 30 days |
| `RP_30D` | Recovery points the plan created in the last 30 days |
| `RP_ALL` | Recovery points the plan created, any age |
| `STATUS` | `UNUSED`, `IN-USE` or `TOO-NEW` |

## How plans are classified

Default mode. A plan is `UNUSED` when all of these are true:

- `LAST_RUN` is `NEVER`
- `JOBS_30D` is 0
- `RP_ALL` is 0

With `--ignore-last-run`, a plan is `UNUSED` when all of these are true:

- `JOBS_30D` is 0
- `RP_30D` is 0

In this mode the last run date and recovery points older than 30 days are ignored. Those older recovery points are not deleted.

In both modes:

- A plan that would be `UNUSED` but was created less than `--min-age-days` ago is `TOO-NEW` and is kept.
- Only `UNUSED` plans are deleted. `IN-USE` and `TOO-NEW` plans, and their resource assignments, are never changed.
- Backup job history is only available for the last 30 days, so the job check always covers 30 days.
- On-demand backups are not linked to a plan, so they don't count as activity for any plan.

## Log file

Each run writes `backup-plan-cleanup-<account>-<UTC timestamp>.csv` in the directory the script runs from. Each row has one of these actions:

| Action | Meaning |
|---|---|
| `LISTED` | One row per matching plan, with its values and status |
| `ASSIGNMENT-REMOVED` | One row per removed resource assignment, with its ID |
| `DELETED` | The plan was deleted |
| `SKIPPED` | The plan changed since the scan, so it was not deleted |
| `FAILED` | The deletion failed; the detail column has the error |

To view the latest log as a table:

```bash
column -s, -t < "$(ls -t backup-plan-cleanup-*.csv | head -1)"
```

To download it, choose **Actions > Download file** in CloudShell.

Every deletion is also recorded in AWS CloudTrail as `DeleteBackupSelection` and `DeleteBackupPlan` events in that account and Region.

## Recommended rollout

1. Run with `--list-only` in a non-production account and review the table.
2. Run without `--list-only` in that account, type `DELETE`, and check the CSV log.
3. Repeat in the remaining accounts, one CloudShell session per account.

## Limitations

- One account per run: the account CloudShell is signed into.
- Plans created by an AWS Organizations backup policy are managed from the management account and may fail to delete from a member account. Those show as `FAILED` in the log.
- A single quote (`'`) in `--prefix` is not supported.
