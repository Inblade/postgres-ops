# Streaming replication: primary + hot standby

Setup and monitoring for physical streaming replication on PostgreSQL 14+.
Commands assume Linux, systemd, and data directory `/var/lib/postgresql/16/main`
— adjust for your distribution.

## 1. Primary configuration

`postgresql.conf`:

```ini
wal_level = replica            # default since v10; 'logical' also works
max_wal_senders = 10           # >= number of standbys + basebackup jobs + headroom
max_replication_slots = 10
wal_keep_size = 2GB            # safety net if a slot is not used (v13+)
hot_standby = on               # takes effect on the standby, harmless on primary
synchronous_commit = on        # see "sync vs async" below
```

Create a dedicated replication role:

```sql
CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '...';
```

`pg_hba.conf` (restrict to the standby's address):

```
host  replication  replicator  10.0.1.20/32  scram-sha-256
```

Create a **physical replication slot** — the primary will retain WAL until the
standby consumes it, so a standby can be down briefly without losing the
stream:

```sql
SELECT pg_create_physical_replication_slot('standby_1');
```

> Slots are a double-edged sword: a dead standby with a forgotten slot makes
> the primary retain WAL until the disk fills. Monitor slot lag (below) and
> set `max_slot_wal_keep_size` (v13+) as a hard cap:
> `max_slot_wal_keep_size = 100GB`.

Reload/restart: `systemctl reload postgresql` (restart needed for
`max_wal_senders` changes).

## 2. Standby bootstrap

Take a base backup directly into the standby's empty data directory:

```bash
systemctl stop postgresql
rm -rf /var/lib/postgresql/16/main/*   # standby only — double-check the host!

sudo -u postgres pg_basebackup \
  --host=10.0.1.10 --username=replicator \
  --pgdata=/var/lib/postgresql/16/main \
  --wal-method=stream \
  --slot=standby_1 \
  --checkpoint=fast \
  --write-recovery-conf \
  --progress
```

`--write-recovery-conf` creates `standby.signal` and appends
`primary_conninfo`/`primary_slot_name` to `postgresql.auto.conf`. Verify:

```bash
cat /var/lib/postgresql/16/main/postgresql.auto.conf
# primary_conninfo = 'host=10.0.1.10 user=replicator ...'
# primary_slot_name = 'standby_1'
ls /var/lib/postgresql/16/main/standby.signal
```

Start and confirm it is streaming:

```bash
systemctl start postgresql
sudo -u postgres psql -c "SELECT pg_is_in_recovery();"   # t
```

## 3. Sync vs async

- **Async (default):** commits do not wait for the standby. Failover can lose
  the last moments of transactions (bounded by lag). Right choice for most
  workloads.
- **Sync:** `synchronous_standby_names = 'FIRST 1 (standby_1)'` on the
  primary. Zero data loss on failover, but a dead/slow standby **stalls every
  commit** — only use with ≥2 standbys (`ANY 1 (s1, s2)`) or automation that
  demotes sync quickly.

## 4. Monitoring lag

On the **primary** — one row per standby:

```sql
SELECT application_name,
       client_addr,
       state,
       sync_state,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), sent_lsn))   AS send_lag,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS replay_lag,
       write_lag, flush_lag, replay_lag AS replay_lag_time
FROM pg_stat_replication;
```

Slot health (catch the disk-filling scenario early):

```sql
SELECT slot_name, active,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal
FROM pg_replication_slots;
```

On the **standby** — seconds behind, as seen from replay:

```sql
SELECT CASE WHEN pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn()
            THEN 0
            ELSE EXTRACT(EPOCH FROM now() - pg_last_xact_replay_timestamp())
       END AS replay_lag_seconds;
```

Alert thresholds I use as a starting point: warn at 30 s / 512 MB replay lag,
page at 5 min / 5 GB, page immediately on `active = f` for any slot that
should be active.

## 5. Failover (manual)

```bash
# On the standby to promote:
sudo -u postgres pg_ctl promote -D /var/lib/postgresql/16/main
# or: SELECT pg_promote();
```

After promotion:

1. Repoint applications (VIP/DNS/pgbouncer config) at the new primary.
2. **Fence the old primary** — never let two nodes accept writes.
3. Rebuild the old primary as a standby with `pg_rewind` (fast, requires
   `wal_log_hints=on` or data checksums) or a fresh `pg_basebackup`.
4. Recreate/verify replication slots on the new primary.

For automated failover use Patroni — hand-rolled failover scripts are how
split-brain happens; this document covers the mechanics so you can operate
and debug whatever automation sits on top.
