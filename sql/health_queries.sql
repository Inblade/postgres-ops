-- health_queries.sql — PostgreSQL health check queries.
-- All read-only. Tested on PostgreSQL 14+; run as a superuser or a role with
-- pg_monitor. Each section is independent — copy what you need into your
-- monitoring tooling.

-- ===========================================================================
-- 1. Cache hit ratio
-- Should be > 0.99 for OLTP working sets that fit in RAM. A falling ratio
-- means the working set outgrew shared_buffers + page cache, or a new query
-- is churning through cold data.
-- ===========================================================================
SELECT datname,
       round(blks_hit * 100.0 / nullif(blks_hit + blks_read, 0), 2) AS cache_hit_pct,
       blks_read,
       blks_hit
FROM pg_stat_database
WHERE datname NOT IN ('template0', 'template1')
ORDER BY blks_read DESC;

-- Per-table variant — finds the specific tables doing cold reads:
SELECT schemaname || '.' || relname AS table,
       round(heap_blks_hit * 100.0 / nullif(heap_blks_hit + heap_blks_read, 0), 2) AS hit_pct,
       heap_blks_read
FROM pg_statio_user_tables
WHERE heap_blks_read + heap_blks_hit > 0
ORDER BY heap_blks_read DESC
LIMIT 20;

-- ===========================================================================
-- 2. Replication lag (run on the PRIMARY)
-- send/replay lag in bytes plus the time-based lag columns. sync_state
-- 'async' is normal unless you configured synchronous replication.
-- ===========================================================================
SELECT application_name,
       client_addr,
       state,
       sync_state,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), sent_lsn))   AS send_lag,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS replay_lag_bytes,
       write_lag,
       flush_lag,
       replay_lag
FROM pg_stat_replication;

-- Replication slots — an inactive slot retains WAL until the disk fills.
-- Alert when retained_wal grows or active = false unexpectedly.
SELECT slot_name,
       slot_type,
       active,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal
FROM pg_replication_slots;

-- On a STANDBY — seconds behind primary (0 when fully caught up):
SELECT CASE WHEN pg_last_wal_receive_lsn() = pg_last_wal_replay_lsn()
            THEN 0
            ELSE EXTRACT(EPOCH FROM now() - pg_last_xact_replay_timestamp())::int
       END AS replay_lag_seconds;

-- ===========================================================================
-- 3. Lock waits — who is blocked and who is blocking them
-- Any row here means a session is stuck waiting on a lock right now.
-- The blocking_query is the one to investigate (or terminate).
-- ===========================================================================
SELECT waiting.pid                    AS waiting_pid,
       waiting.usename                AS waiting_user,
       now() - waiting.query_start    AS waiting_for,
       left(waiting.query, 60)        AS waiting_query,
       blocking.pid                   AS blocking_pid,
       blocking.usename               AS blocking_user,
       blocking.state                 AS blocking_state,
       now() - blocking.xact_start    AS blocking_xact_age,
       left(blocking.query, 60)       AS blocking_query
FROM pg_stat_activity waiting
JOIN LATERAL unnest(pg_blocking_pids(waiting.pid)) AS blocked_by(pid) ON true
JOIN pg_stat_activity blocking ON blocking.pid = blocked_by.pid
WHERE waiting.wait_event_type = 'Lock'
ORDER BY waiting_for DESC;

-- Long-running / idle-in-transaction sessions — these hold back vacuum's
-- xmin horizon and often hold locks. 'idle in transaction' > minutes = bug.
SELECT pid,
       usename,
       state,
       now() - xact_start AS xact_age,
       now() - state_change AS in_state_for,
       left(query, 80) AS query
FROM pg_stat_activity
WHERE state <> 'idle'
  AND xact_start < now() - interval '5 minutes'
ORDER BY xact_start;

-- ===========================================================================
-- 4. Table bloat (estimate)
-- Statistical estimate from pg_stats — good enough to rank offenders without
-- installing pgstattuple. dead_pct is exact (from the stats collector);
-- bloat beyond dead tuples needs pgstattuple for precision.
-- ===========================================================================
SELECT schemaname || '.' || relname AS table,
       pg_size_pretty(pg_total_relation_size(relid)) AS total_size,
       n_live_tup,
       n_dead_tup,
       round(n_dead_tup * 100.0 / nullif(n_live_tup + n_dead_tup, 0), 1) AS dead_pct,
       last_autovacuum,
       last_autoanalyze
FROM pg_stat_user_tables
WHERE n_live_tup + n_dead_tup > 10000
ORDER BY n_dead_tup DESC
LIMIT 20;

-- Index bloat candidates: big indexes that are rarely used — drop candidates
-- (verify against ALL replicas and periodic jobs before dropping!).
SELECT schemaname || '.' || indexrelname AS index,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size,
       idx_scan,
       idx_tup_read
FROM pg_stat_user_indexes
WHERE idx_scan < 100
  AND pg_relation_size(indexrelid) > 64 * 1024 * 1024   -- > 64 MB
ORDER BY pg_relation_size(indexrelid) DESC
LIMIT 20;

-- ===========================================================================
-- 5. Transaction ID wraparound headroom
-- Postgres shuts down around age 2.1B to prevent wraparound. Alert > 500M.
-- ===========================================================================
SELECT datname,
       age(datfrozenxid) AS xid_age,
       round(age(datfrozenxid) / 2000000000.0 * 100, 1) AS pct_towards_shutdown
FROM pg_database
ORDER BY xid_age DESC;

-- ===========================================================================
-- 6. Connections and checkpoint pressure
-- ===========================================================================
-- Connection usage vs limit — alert at > 80%:
SELECT count(*)                                                   AS connections,
       current_setting('max_connections')::int                    AS max_connections,
       round(count(*) * 100.0 /
             current_setting('max_connections')::int, 1)          AS used_pct
FROM pg_stat_activity;

-- Checkpoints: requested ("forced" by WAL volume) should be rare relative to
-- timed ones. Many requested checkpoints => raise max_wal_size.
SELECT checkpoints_timed,
       checkpoints_req,
       round(checkpoints_req * 100.0 /
             nullif(checkpoints_timed + checkpoints_req, 0), 1) AS req_pct,
       buffers_checkpoint,
       buffers_backend            -- backends writing their own buffers = pressure
FROM pg_stat_bgwriter;
