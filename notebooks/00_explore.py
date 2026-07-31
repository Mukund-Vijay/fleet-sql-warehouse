"""Exploration: understand VED's time structure before designing the warehouse.

Key questions:
  1. Is DayNum constant within a trip, or does it advance?
  2. Does Timestamp(ms) reset per trip?
  3. How do we build a single absolute timestamp per ping?
  4. Are the dataset's own `Trip` labels usable as ground truth?
"""
import duckdb

CSV = "data/raw/csv/VED_171101_week.csv"
READ = f"read_csv('{CSV}', strict_mode=false, nullstr='NaN', header=true, delim=',')"

con = duckdb.connect()
con.sql(f"CREATE VIEW w AS SELECT * FROM {READ}")

print("=" * 70)
print("1. DayNum vs Timestamp within a single trip")
print("=" * 70)
print(con.sql("""
    SELECT "DayNum", "Timestamp(ms)"
    FROM w WHERE VehId = 8 AND Trip = 706
    ORDER BY "Timestamp(ms)"
    LIMIT 4
""").df().to_string(index=False))
print("   ...")
print(con.sql("""
    SELECT "DayNum", "Timestamp(ms)"
    FROM w WHERE VehId = 8 AND Trip = 706
    ORDER BY "Timestamp(ms)" DESC
    LIMIT 4
""").df().to_string(index=False))

print()
print("=" * 70)
print("2. Does DayNum advance within a trip? (spread per trip)")
print("=" * 70)
print(con.sql("""
    SELECT
        count(*)                                      AS n_trips,
        round(avg(day_span * 24 * 60), 3)             AS avg_span_mins,
        round(max(day_span * 24 * 60), 3)             AS max_span_mins,
        round(avg(ts_span / 60000.0), 3)              AS avg_ts_mins,
        round(max(ts_span / 60000.0), 3)              AS max_ts_mins
    FROM (
        SELECT VehId, Trip,
               max("DayNum") - min("DayNum")            AS day_span,
               max("Timestamp(ms)") - min("Timestamp(ms)") AS ts_span
        FROM w GROUP BY VehId, Trip
    )
""").df().to_string(index=False))

print()
print("=" * 70)
print("3. Does Timestamp(ms) restart at ~0 for each trip?")
print("=" * 70)
print(con.sql("""
    SELECT
        count(*) AS n_trips,
        sum(CASE WHEN min_ts < 1000 THEN 1 ELSE 0 END) AS starts_near_zero,
        round(median(min_ts), 1) AS median_min_ts
    FROM (SELECT VehId, Trip, min("Timestamp(ms)") AS min_ts FROM w GROUP BY VehId, Trip)
""").df().to_string(index=False))

print()
print("=" * 70)
print("4. Gap between consecutive trips of the same vehicle (in DayNum)")
print("=" * 70)
print(con.sql("""
    WITH trip_bounds AS (
        SELECT VehId, Trip, min("DayNum") AS d0, max("DayNum") AS d1
        FROM w GROUP BY VehId, Trip
    ), gaps AS (
        SELECT VehId, Trip,
               (d0 - lag(d1) OVER (PARTITION BY VehId ORDER BY d0)) * 24 * 60 AS gap_mins
        FROM trip_bounds
    )
    SELECT
        count(*)                       AS n_gaps,
        round(min(gap_mins), 2)        AS min_gap_mins,
        round(quantile_cont(gap_mins, 0.05), 2) AS p05,
        round(median(gap_mins), 2)     AS median_gap,
        round(quantile_cont(gap_mins, 0.95), 2) AS p95,
        round(max(gap_mins), 2)        AS max_gap_mins
    FROM gaps WHERE gap_mins IS NOT NULL
""").df().to_string(index=False))

print()
print("=" * 70)
print("5. Ping interval WITHIN a trip (this sets the sessionization threshold)")
print("=" * 70)
print(con.sql("""
    WITH d AS (
        SELECT VehId, Trip,
               ("Timestamp(ms)" - lag("Timestamp(ms)") OVER
                   (PARTITION BY VehId, Trip ORDER BY "Timestamp(ms)")) / 1000.0 AS dt_s
        FROM w
    )
    SELECT
        round(median(dt_s), 2)                 AS median_s,
        round(quantile_cont(dt_s, 0.95), 2)    AS p95_s,
        round(quantile_cont(dt_s, 0.99), 2)    AS p99_s,
        round(max(dt_s), 2)                    AS max_s
    FROM d WHERE dt_s IS NOT NULL
""").df().to_string(index=False))

print()
print("=" * 70)
print("6. Scale + coverage of this one week")
print("=" * 70)
print(con.sql("""
    SELECT count(*) AS pings,
           count(DISTINCT VehId) AS vehicles,
           count(DISTINCT (VehId, Trip)) AS trips,
           round(min("DayNum"), 3) AS day_min,
           round(max("DayNum"), 3) AS day_max
    FROM w
""").df().to_string(index=False))

print()
print("=" * 70)
print("7. Null rate per column (which sensors are actually usable?)")
print("=" * 70)
cols = [c for c in con.sql("SELECT * FROM w LIMIT 0").df().columns]
parts = [f"round(100.0 * sum(CASE WHEN \"{c}\" IS NULL THEN 1 ELSE 0 END) / count(*), 1) AS \"{c}\""
         for c in cols]
row = con.sql(f"SELECT {', '.join(parts)} FROM w").df().T
row.columns = ["pct_null"]
print(row.to_string())
