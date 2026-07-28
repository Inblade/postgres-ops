# Slow query triage

A repeatable workflow: find the worst queries with `pg_stat_statements`,
explain them, fix the usual suspects. Works on PostgreSQL 13+ (column names
`total_exec_time`/`mean_exec_time`).

## 0. Prerequisites

```ini
# postgresql.conf (restart required for the library):
shared_preload_libraries = 'pg_stat_statements'
pg_stat_statements.track = top
track_io_timing = on                 # gives real I/O time in EXPLAIN and pgss

# Catch outliers in the log as they happen:
log_min_duration_statement = 500ms
```

```sql
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
```

## 1. Find the offenders

Two different questions, two different sorts.

**What eats the database?** (total time — optimize these for capacity):

```sql
SELECT round(total_exec_time::numeric, 0) AS total_ms,
       calls,
       round(mean_exec_time::numeric, 2) AS mean_ms,
       round((100 * total_exec_time / sum(total_exec_time) OVER ())::numeric, 1) AS pct,
       rows / greatest(calls, 1) AS rows_per_call,
       left(query, 90) AS query
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 15;
```

**What hurts users?** (per-call latency — optimize these for UX):

```sql
SELECT round(mean_exec_time::numeric, 1) AS mean_ms,
       round(stddev_exec_time::numeric, 1) AS stddev_ms,
       calls,
       left(query, 90) AS query
FROM pg_stat_statements
WHERE calls > 50                      -- ignore one-off admin queries
ORDER BY mean_exec_time DESC
LIMIT 15;
```

Also check the cache behavior of the top queries — a fast query with a huge
`shared_blks_read` becomes slow the moment the working set outgrows RAM:

```sql
SELECT round(shared_blks_hit * 100.0 /
             nullif(shared_blks_hit + shared_blks_read, 0), 1) AS hit_pct,
       shared_blks_read, calls, left(query, 80) AS query
FROM pg_stat_statements
ORDER BY shared_blks_read DESC LIMIT 10;
```

Reset between measurement windows so numbers reflect current behavior:
`SELECT pg_stat_statements_reset();` (e.g. after each deploy).

## 2. Explain it properly

```sql
EXPLAIN (ANALYZE, BUFFERS, VERBOSE, SETTINGS)
SELECT ...;                            -- with REAL parameter values
```

- Use production-like data; a query that is fast on staging with 1k rows
  tells you nothing.
- For parameterized queries from pgss, try several parameter values — plans
  flip on skewed data (`generic plan` vs `custom plan`, check `plan_cache_mode`).
- Writes: wrap in `BEGIN; EXPLAIN ANALYZE ...; ROLLBACK;`.

## 3. EXPLAIN reading checklist

Work through this list top to bottom:

1. **Estimated vs actual rows off by >10x?** Stale or insufficient stats →
   `ANALYZE table;` first, then consider raising the column's statistics
   target (`ALTER TABLE ... ALTER COLUMN ... SET STATISTICS 1000`) or
   extended statistics (`CREATE STATISTICS`) for correlated columns.
2. **Seq Scan on a big table with a selective filter?** Missing or unusable
   index. Unusable happens with: function on the column (`lower(email)` —
   needs an expression index), type mismatch, leading-wildcard `LIKE`,
   OR-conditions.
3. **`Rows Removed by Filter` huge?** The index isn't selective enough —
   composite index matching the filter order, or a partial index for the hot
   predicate (`WHERE status = 'active'`).
4. **Index Scan but still slow, `Buffers: shared read` large?** Random I/O on
   a bloated/uncached index; check index bloat, consider `CLUSTER`/pg_repack,
   or an index-only scan (add included columns, verify visibility map via
   high `heap_fetches`).
5. **Nested Loop with thousands of loops over a non-trivial inner side?**
   Usually a row misestimate (see #1); the planner would pick Hash Join with
   correct numbers.
6. **Sort spilling?** `Sort Method: external merge Disk: ...` → raise
   `work_mem` for this query/role (`SET LOCAL work_mem = '256MB'`), or add an
   index providing the order.
7. **Hash spilling?** `Batches: > 1` in Hash node → same work_mem story.
8. **`Buffers:` dominated by temp?** Temp files also show in
   `pg_stat_database.temp_bytes` — a global work_mem symptom.
9. **Trigger time** (shown at the bottom) — FK checks on bulk writes are
   often the hidden cost; batch or defer.
10. **JIT overhead** on short queries (`JIT: ... Time`) — set `jit = off`
    for OLTP-style workloads if compilation time exceeds the win.

## 4. Not the query's fault?

If a normally-fast query is slow *sometimes*:

- **Lock waits** — `pg_stat_activity.wait_event_type = 'Lock'`; find the
  blocker with `pg_blocking_pids(pid)`. See `sql/health_queries.sql`.
- **Checkpoint spikes** — correlate slow periods with `checkpoints_req` in
  `pg_stat_bgwriter`; fix with bigger `max_wal_size`, spread with
  `checkpoint_completion_target = 0.9`.
- **Autovacuum on the hot table** — see [vacuum-tuning.md](vacuum-tuning.md).
- **Plan flip** — same query, new plan after ANALYZE or version upgrade;
  `auto_explain` with `log_min_duration` catches the bad plan in the act:

```ini
session_preload_libraries = 'auto_explain'
auto_explain.log_min_duration = 1000ms
auto_explain.log_analyze = on
auto_explain.log_buffers = on
```

## 5. Verify the fix

Reset pgss, run the workload (or wait one traffic cycle), re-run the step-1
queries, and compare `mean_exec_time` and `shared_blks_read`. Keep the
before/after numbers in the ticket — "feels faster" regresses silently;
numbers don't.
