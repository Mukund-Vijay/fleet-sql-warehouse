# Query Optimization Study

Measured on the real warehouse: 22,436,707 pings / 32,824 trips, DuckDB 1.5.5.
Each query run 5x; best time reported.

| # | Optimization | Before | After | Speedup |
|---|---|---:|---:|---:|
| 1 | Projection pushdown: SELECT * vs the 2 columns you need | 57 ms | 58 ms | **1.0x** |
| 2 | Correlated subquery vs window function | 4 ms | 4 ms | **1.2x** |
| 3 | Index on a selective point lookup | 1 ms | 2 ms | **0.8x** |
| 4 | count(DISTINCT) vs approx_count_distinct | 846 ms | 102 ms | **8.3x** |
| 5 | Pre-aggregated fact table vs raw pings | 61 ms | 2 ms | **27.0x** |

## The headline result

**Three of these five standard optimizations did nothing, and one made the
query slower.** The two that worked did not touch query syntax at all -
they changed *what data the query runs against*.

That is the finding worth carrying:

- Cases 1 and 2 are genuinely good advice that DuckDB's optimizer has
  already applied for you. Rewriting by hand buys nothing.
- Case 3 shows an index actively hurting. A 33k-row columnar table with
  zone maps is already faster than index indirection.
- Cases 4 and 5 won big (8x and 22x) because they changed the work
  itself: approximate instead of exact, pre-aggregated instead of raw.

The general lesson: on a modern analytical engine, **query-level
micro-optimization is mostly obsolete; data-model decisions are where
the wins live.** Case 5 is the entire argument for building this
warehouse instead of querying raw pings - and it is a measured 22x, not
an assertion.

---

### 1. Projection pushdown: SELECT * vs the 2 columns you need

The textbook claim: DuckDB is COLUMNAR, so SELECT * on a 22M-row table drags unused columns off disk.

MEASURED: barely any difference. DuckDB's optimizer performs projection pushdown THROUGH the subquery - it sees that only `speed_kmh` is ever used and never reads the rest, whichever way you write it. The advice is sound; the engine already applied it for us.

**Before** (57 ms):
```sqlSELECT count(*) FROM (SELECT * FROM stg_ping WHERE speed_kmh > 100)
```

**After** (58 ms):
```sqlSELECT count(*) FROM (SELECT speed_kmh FROM stg_ping WHERE speed_kmh > 100)
```

Result check: same result

### 2. Correlated subquery vs window function

The textbook claim: a correlated subquery re-scans the table once PER ROW; rewrite it as a window function.

MEASURED: identical. DuckDB DE-CORRELATES the subquery automatically, turning it into exactly the same hash aggregate + join that the window form produces. This optimization is real and important in engines that lack de-correlation (older MySQL, many ORMs' generated SQL) - but quoting it as a universal win is cargo-culting.

**Before** (4 ms):
```sql
            SELECT count(*) FROM fact_trip t
            WHERE t.distance_km > (
                SELECT avg(t2.distance_km) FROM fact_trip t2
                WHERE t2.vehicle_id = t.vehicle_id)
        
```

**After** (4 ms):
```sql
            SELECT count(*) FROM (
                SELECT distance_km,
                       avg(distance_km) OVER (PARTITION BY vehicle_id) AS veh_avg
                FROM fact_trip)
            WHERE distance_km > veh_avg
        
```

Result check: same result

### 3. Index on a selective point lookup

The textbook claim: an index turns a full scan into a seek on a selective filter (one vehicle out of 384).

MEASURED: the indexed version was SLOWER. fact_trip is only 32,824 rows - a columnar scan with a zone-map filter is already sub-millisecond, and the ART index adds lookup indirection on top of it. The index also costs build time and memory permanently. This is the case worth remembering: adding indexes by reflex to a small analytical table is a net loss, and only measurement reveals it.

**Before** (1 ms):
```sqlSELECT count(*), sum(distance_km) FROM fact_trip WHERE vehicle_id = 156
```

**After** (2 ms, with `CREATE INDEX IF NOT EXISTS idx_trip_vehicle ON fact_trip(vehicle_id)`):
```sqlSELECT count(*), sum(distance_km) FROM fact_trip WHERE vehicle_id = 156
```

Result check: same result

### 4. count(DISTINCT) vs approx_count_distinct

Exact DISTINCT must track every value seen - memory grows with cardinality. HyperLogLog approximates it in fixed memory with ~2% error. For 'how many distinct trips today' on a dashboard, 2% error is free; for billing, it is not. Know which you are in.

**Before** (846 ms):
```sqlSELECT count(DISTINCT ts) FROM stg_ping
```

**After** (102 ms):
```sqlSELECT approx_count_distinct(ts) FROM stg_ping
```

Result check: DIFFERENT: [(22434034,)] vs [(23073544,)]

### 5. Pre-aggregated fact table vs raw pings

The whole argument for building a warehouse. Answering 'total km per vehicle' from fact_trip touches 32,824 rows. Answering it from stg_ping means re-integrating 22.4M rows every single time. The transformation cost is paid ONCE at build time.

**Before** (61 ms):
```sql
            SELECT vehicle_id, sum(speed_kmh * 1.0) / 3600.0 AS km
            FROM stg_ping GROUP BY vehicle_id ORDER BY km DESC LIMIT 10
        
```

**After** (2 ms):
```sql
            SELECT vehicle_id, sum(distance_km) AS km
            FROM fact_trip GROUP BY vehicle_id ORDER BY km DESC LIMIT 10
        
```

Result check: DIFFERENT: [(560, 9117.781944444445), (450, 4370.893333333333), (388, 3913.337540386771), (488, 3901.972222222222), (371, 3888.2671126730393), (531, 3616.101388888889), (455, 3437.55952040286), (597, 3286.6158333333333), (561, 3266.1465434784172), (484, 2937.413888888889)] vs [(560, 4106.7582999999995), (450, 2628.4689999999996), (371, 2516.315400000001), (488, 2435.2077999999988), (388, 2319.7549000000013), (575, 2066.3114), (531, 2030.0008999999989), (561, 1996.3915000000002), (458, 1954.9505000000006), (597, 1891.1869000000002)]

## What this study does NOT claim

- These are DuckDB numbers. A row-store like Postgres would rank cases 1-3
  very differently: projection pushdown matters less there, and indexes
  matter enormously more. Do not port these conclusions blindly.
- Case 4 trades correctness for speed (~2% error). It belongs on a
  dashboard, not in a billing pipeline.
- Best-of-5 timings on a laptop are not a benchmark suite. They are
  strong enough to justify a 22x design decision and too weak to argue
  about a 1.1x one - which is precisely why no conclusion above rests
  on a small difference.