"""Build the whole warehouse from raw Parquet, in order.

    python build.py

Loads the two static Excel files (the only non-SQL step, because DuckDB
cannot read .xlsx natively), then runs every numbered SQL file in sequence
and prints the QA tables.
"""
import glob
import os
import time

import duckdb
import pandas as pd

DB = "data/fleet.duckdb"
SQL_FILES = [
    "sql/01_staging.sql",
    "sql/02_threshold_study.sql",
    "sql/03_sessionize.sql",
    "sql/04_dimensions.sql",
    "sql/05_facts.sql",
]

if os.path.exists(DB):
    os.remove(DB)

con = duckdb.connect(DB)

# --- the one non-SQL step: static vehicle metadata lives in Excel ---
st_ice = pd.read_excel("data/raw/static_ice.xlsx")   # noqa: F841  (used by DuckDB)
st_ev = pd.read_excel("data/raw/static_ev.xlsx")     # noqa: F841
con.register("st_ice", st_ice)
con.register("st_ev", st_ev)

for f in SQL_FILES:
    t0 = time.time()
    con.execute(open(f, encoding="utf-8").read())
    print(f"  ok  {f:36} {time.time() - t0:6.1f}s")

print("\n" + "=" * 68)
print("QA - STAGING")
print("=" * 68)
print(con.sql("SELECT * FROM qa_staging").df().to_string(index=False))

print("\n" + "=" * 68)
print("THRESHOLD STUDY  (why 5 minutes, not 30)")
print("=" * 68)
print(con.sql("SELECT * FROM threshold_study").df().to_string(index=False))

print("\n" + "=" * 68)
print("QA - SESSIONIZATION vs VED ground truth")
print("=" * 68)
print(con.sql("SELECT * FROM qa_sessionization").df().to_string(index=False))

print("\n" + "=" * 68)
print("WAREHOUSE CONTENTS")
print("=" * 68)
print(con.sql("""
    SELECT 'dim_vehicle' AS tbl, count(*)::BIGINT AS rows FROM dim_vehicle
    UNION ALL SELECT 'dim_date',        count(*)::BIGINT FROM dim_date
    UNION ALL SELECT 'fact_trip',       count(*)::BIGINT FROM fact_trip
    UNION ALL SELECT 'fact_vehicle_day',count(*)::BIGINT FROM fact_vehicle_day
    UNION ALL SELECT 'stg_ping',        count(*)::BIGINT FROM stg_ping
""").df().to_string(index=False))

print("\n" + "=" * 68)
print("SAMPLE TRIPS")
print("=" * 68)
print(con.sql("""
    SELECT vehicle_id, start_ts, round(duration_s/60.0,1) AS mins,
           distance_km, distance_km_gps, idle_s, max_speed_kmh, fuel_l
    FROM fact_trip
    WHERE distance_km > 5
    ORDER BY start_ts
    LIMIT 8
""").df().to_string(index=False))

con.close()
print(f"\nbuilt {DB}  ({os.path.getsize(DB)/1e6:.0f} MB)")
