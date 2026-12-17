# Backup and Restore Drill (Depth Item 74)

**Date:** `2026-12-16`

**Environment:** PropertyLite on ECS Fargate, RDS MySQL 8.0 (`property-api-db`), single-AZ, us-east-1

**Backup settings:** automated backups with `1`-day retention; manual snapshot `pre-drill-snapshot`

## 1. Goal

Prove that the database can be recovered after data loss, and measure how long recovery really takes for this setup. The drill deletes one row, restores the database from a snapshot into a new instance, and checks that the deleted row is back.

## 2. Starting state

| Item | Value |
|---|---|
| Row count before the drill | `55212` |
| Row chosen for deletion (`L_ListingID`) | `R100001` |
| City and price of that row | `Beverly Hills`, `3950000` |
| API check before the drill | `GET /properties/R100001` returned 200 with the listing |
| Screenshot | `<screenshots/01-before.png>` |

## 3. Timeline

| # | Event | Clock time | Elapsed |
|---|---|---|---|
| 1 | Drill started | `23:38:29` | |
| 2 | Snapshot `pre-drill-snapshot` started | `23:39:26` | |
| 3 | Snapshot became `available` | `23:42:09` | `2:43` (snapshot duration) |
| 4 | Row deleted (the "disaster") | `23:43:10` | |
| 5 | API returned 404 for the deleted row | `23:43:11` | |
| 6 | Restore into `property-api-db-restored` started (attempt 1)| `23:43:38` | |
| 6.1 | Restore into `property-api-db-restored` started (attempt 2)| `23:45:57` | |
| 7 | Restored instance became `available` | `23:53:59` | `8:02` (restore duration) |
| 8 | Row verified in the restored database | `23:56:46` | |
| 9 | Row copied back into the live database | `23:57:03` | |
| 10 | API returned the row again (200) | `23:57:37` | |

## 4. Results

| Measurement | Value |
|---|---|
| Snapshot duration | `2:43` |
| Restore duration (restore started to instance available) | `8:02` |
| **Recovery time (RTO): row deleted to API serving it again** | **`14:27`** |
| Row count after the delete | `55211` |
| Row count in the restored database | `55212` (matches the starting count: `yes`) |
| Deleted row present in the restored database | `yes` |

## 5. RTO and RPO for this setup

**RTO (time to recovery):** about `14` minutes, measured above. This covers the restore and copying the data back. It does not include the time it would take a person to notice the problem and decide to restore, which would add to a real incident.

**RPO (data loss window):** Data was not written in between the time we took the snapshot and deleted the listing from the original database.

- With the manual snapshot used in this drill, any change made after the snapshot was taken is lost. In this drill that window was `3:44`.
- With automated backups and point-in-time restore, the window is about 5 minutes, because transaction logs are uploaded roughly every 5 minutes. The retention period is `1` day(s), so only the last `1` day(s) can be restored this way.

## 6. What this shows about the design

- **Single-AZ trade-off.** Restoring took `8` minutes. A Multi-AZ standby would fail over automatically in about a minute or two, but it roughly doubles the database cost, so I accepted the longer recovery as a documented risk (see the Reliability row in `well-architected-review.md`).
- **What the restore does not do.** RDS cannot restore over the running instance. It creates a new instance with a new endpoint, so a real recovery also means pointing the application at the new database (or copying the data back, as I did here).
- **Credentials.** The restored instance kept the original master credentials, so the same secret worked: `yes`.

## 7. Problems encountered

| Problem | Cause | How I fixed it |
|---|---|---|
| InvalidParameter value when calling RestoreDBInstanceFromDBSnapshot | `$sg` was undefined | Run `$sg = aws ec2 describe-security-groups --filters Name=group-name,Values=property-rds-sg --query "SecurityGroups[0].GroupId" --output text` |

## 8. Evidence

- [x] `<screenshots/01-before.png>`: row present and API returning 200
- [x] `<screenshots/02-snapshot-available.png>`: snapshot status `available`
- [x] `<screenshots/03-after-delete.png>`: lower row count and API returning 404
- [x] `<screenshots/04-restored-instance.png>`: restored instance `available`
- [x] `<screenshots/05-row-restored.png>`: deleted row found in the restored database
- [x] `<screenshots/06-api-recovered.png>`: API returning 200 again
- [x] `drill-log.txt`: raw timestamps

## 9. Cleanup (before `terraform destroy`)

- [x] Restored instance deleted: `aws rds delete-db-instance --db-instance-identifier property-api-db-restored --skip-final-snapshot`
- [x] `pre-drill-snapshot` deleted
- [x] `aws rds describe-db-instances` lists only the original database
- [x] `property-api-seed` kept on purpose, because rebuilds restore from it

## 10. What I would improve

- If budget allows, ideally I would raise the backup retention to 7 days since 1 day is short, and it is possible for a failure to happen the day after the 1 day retntion period is over.
- I would also consider adding an alarm on database health to monitor storage availability and CPU bottlenecks.