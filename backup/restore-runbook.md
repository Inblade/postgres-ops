# Restore runbook (pgBackRest)

For the configuration in [pgbackrest.conf](pgbackrest.conf), stanza `main`.
A backup you have never restored is a hope, not a backup — run the drill
(section 6) quarterly.

## 0. Before touching anything

1. **Confirm what you are recovering from**: dropped table? corrupted
   cluster? lost host? The scenario picks the procedure — a dropped table
   wants PITR to *just before* the drop on a *separate* host, not an in-place
   restore.
2. Announce in the incident channel; note the timestamp of the damaging event
   as precisely as possible (application logs, `log_statement` output).
3. Check what you have to work with:

```bash
pgbackrest --stanza=main info
# Note: latest full/diff/incr, WAL archive min/max — your PITR window.
```

## 1. Full restore, latest state (host lost, disk dead)

```bash
systemctl stop postgresql

# Data directory must be empty (keep the old one if it still exists):
mv /var/lib/postgresql/16/main /var/lib/postgresql/16/main.broken.$(date +%s) 2>/dev/null || true
mkdir -p /var/lib/postgresql/16/main && chown postgres: /var/lib/postgresql/16/main

sudo -u postgres pgbackrest --stanza=main restore

systemctl start postgresql
# Recovery replays archived WAL to the end, then promotes automatically.
```

## 2. Point-in-time recovery (bad deploy, dropped table)

Restore to a moment *before* the damage:

```bash
systemctl stop postgresql
sudo -u postgres pgbackrest --stanza=main restore \
  --delta \
  --type=time \
  --target="2026-07-28 09:41:00+00" \
  --target-action=pause

systemctl start postgresql
```

`--delta` re-checksums the existing data dir and only rewrites differing
files — much faster than a full copy. With `--target-action=pause` the server
stops replay at the target and stays read-only so you can **verify before
committing**:

```sql
-- Check the data is in the expected pre-incident state:
SELECT count(*) FROM the_dropped_table;
-- Happy? Finish recovery and open for writes:
SELECT pg_wal_replay_resume();
-- Wrong spot? Stop the server, restore again with an earlier/later target.
```

> After a PITR, the timeline forks. Old standbys must be rebuilt (or use
> pg_rewind), and the next backup should be a fresh **full**.

## 3. Surgical recovery of one table

Do **not** PITR the production cluster for one table. Restore to a scratch
host/VM with `--type=time` as in section 2, then:

```bash
pg_dump --host=scratch --table=public.the_table --data-only mydb \
  | psql --host=prod mydb
```

## 4. Restore a standby

```bash
sudo -u postgres pgbackrest --stanza=main restore --type=standby
# Writes standby.signal; set primary_conninfo in postgresql.auto.conf,
# then start the service. See ../docs/streaming-replication.md.
```

## 5. Common failure modes

| Symptom | Likely cause | Action |
|---|---|---|
| `unable to find a valid repository` | repo credentials/endpoint | `pgbackrest --stanza=main check` |
| Restore ok, server won't start, log shows `requested timeline` | mixed timelines after previous PITR | restore with `--type=time --target-timeline=...` or from a newer full |
| PITR stops before target | WAL gap: archive_command was failing | check `archive-push` logs; your recoverable window ends at the gap — restore to just before it |
| `--delta` restore refuses | data dir from a different cluster | empty the directory, full restore |
| Very slow restore | single-process | raise `process-max` for the restore command |

## 6. Quarterly restore drill (checklist)

- [ ] Provision a scratch host matching the PG major version.
- [ ] Restore the latest backup with PITR to a random time yesterday.
- [ ] Record: minutes to restore, minutes of WAL replay — this is your real
      RTO; compare against the stated objective.
- [ ] Run application smoke queries against the restored copy.
- [ ] Verify backup integrity explicitly: `pgbackrest --stanza=main verify`.
- [ ] File the numbers where the team can see the trend.
