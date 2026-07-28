# Autovacuum tuning for high-churn tables

Why the defaults fall over on busy tables, the math to reason about it, and
the per-table settings that fix it.

## The problem

Every UPDATE/DELETE leaves a dead tuple; autovacuum reclaims them. With the
defaults, vacuum triggers when:

```
dead_tuples > autovacuum_vacuum_threshold + autovacuum_vacuum_scale_factor * reltuples
            =            50              +          0.2          * reltuples
```

**The scale factor is the killer.** On a 100M-row table, vacuum starts only
after **20M dead tuples** — by then the table is bloated, indexes are bloated,
and the vacuum itself runs for hours while more churn accumulates behind it.

## The math, worked

Take a `sessions` table: 100M rows, ~2,000 updates/second.

- Dead tuples to trigger vacuum (default): `50 + 0.2 * 100M = 20M`.
- Time to accumulate: `20M / 2000/s ≈ 2.8 hours` — that's 2.8 hours of
  growth *before cleanup even begins*, repeated forever. Steady-state bloat
  settles around the trigger threshold: ~20% of the table.

Target instead: trigger at ~1% dead tuples or a fixed count, whichever fits:

```sql
ALTER TABLE sessions SET (
  autovacuum_vacuum_scale_factor = 0.01,      -- 1% of rows
  autovacuum_vacuum_threshold    = 10000,     -- plus a fixed floor
  autovacuum_analyze_scale_factor = 0.005     -- keep planner stats fresh too
);
```

New trigger point: `10k + 0.01 * 100M = 1.01M` dead tuples → vacuum every
~8 minutes at 2,000 updates/s. Small, frequent vacuums beat rare, giant ones:
they hold back bloat, finish fast, and skip most pages via the visibility map.

## Can vacuum keep up? (throughput math)

Autovacuum is throttled by cost-based delay. Defaults (v12+):

```
autovacuum_vacuum_cost_delay = 2ms
autovacuum_vacuum_cost_limit = 200        (effectively vacuum_cost_limit)
```

Cost accounting: page in shared_buffers = 1, page read = 2 (`vacuum_cost_page_miss`),
page dirtied = 20 (`vacuum_cost_page_dirty`). Worst case (every page read and
dirtied ≈ 22 cost/page):

```
pages/s ≈ cost_limit / 22 * (1000 / cost_delay_ms)
        = 200 / 22 * 500  ≈ 4,500 pages/s ≈ 35 MB/s
```

If your churn dirties pages faster than vacuum's budget cleans them, dead
tuples grow without bound no matter what the trigger says. On NVMe, raise the
budget globally:

```ini
autovacuum_vacuum_cost_limit = 2000     # ~350 MB/s worst-case budget
autovacuum_max_workers = 6              # NB: cost budget is SHARED across workers
maintenance_work_mem = 1GB              # bigger dead-tuple batches, fewer index passes
```

Note the sharing: 6 workers with cost_limit 2000 split the budget — each gets
~333. More workers ≠ more total vacuum throughput unless you raise the limit.

## Wraparound: the non-negotiable vacuum

Every table must be fully vacuumed before `autovacuum_freeze_max_age`
(default 200M transactions) or PostgreSQL will eventually shut down to
protect against XID wraparound. Watch the age:

```sql
SELECT datname, age(datfrozenxid) AS xid_age,
       round(age(datfrozenxid) / 2000000000.0 * 100, 1) AS pct_to_shutdown
FROM pg_database ORDER BY 2 DESC;
```

Alert at `xid_age > 500M`. Anti-wraparound vacuums on huge tables are the
ones that "run for a day and can't be cancelled" — schedule manual
`VACUUM (FREEZE)` during quiet windows on your biggest tables before
autovacuum is forced to do it at the worst time.

## What blocks vacuum from reclaiming

Vacuum can only remove tuples older than the oldest visible xmin. Check the
horizon-holders when `n_dead_tup` won't go down:

- **Long-running transactions**: `SELECT pid, xact_start, query FROM
  pg_stat_activity WHERE xact_start < now() - interval '1 hour';`
- **Abandoned replication slots**: `SELECT slot_name, xmin, catalog_xmin FROM
  pg_replication_slots;`
- **Prepared transactions**: `SELECT * FROM pg_prepared_xacts;` (should be
  empty unless you deliberately use 2PC)
- **hot_standby_feedback = on** on a standby running long queries.

## Monitoring

```sql
-- Dead tuple ratio and last vacuum per table (worst first):
SELECT relname, n_live_tup, n_dead_tup,
       round(n_dead_tup * 100.0 / nullif(n_live_tup + n_dead_tup, 0), 1) AS dead_pct,
       last_autovacuum, autovacuum_count
FROM pg_stat_user_tables
ORDER BY n_dead_tup DESC LIMIT 20;

-- Vacuums running right now, and their phase:
SELECT p.pid, a.query_start, p.relid::regclass, p.phase,
       p.heap_blks_scanned * 100 / nullif(p.heap_blks_total, 0) AS pct_done
FROM pg_stat_progress_vacuum p JOIN pg_stat_activity a USING (pid);
```

Also set `log_autovacuum_min_duration = 10s` — the log line per table is the
best historical record of what vacuum actually did (pages removed, index
passes, I/O timings).

## Rules of thumb

- Per-table `scale_factor` overrides for anything > 10M rows; defaults are
  fine for small tables.
- Frequent small vacuums > rare big ones, always.
- If `n_dead_tup` climbs while autovacuum runs constantly → raise the cost
  limit (throughput problem, not trigger problem).
- If `n_dead_tup` climbs and vacuum runs but reclaims nothing → find the xmin
  horizon holder (visibility problem).
- Bloat that already happened is not fixed by vacuum — use `pg_repack` (online)
  or `VACUUM FULL` (exclusive lock) to get the space back.
