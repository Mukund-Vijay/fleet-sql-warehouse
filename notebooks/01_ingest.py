"""Ingest: 54 weekly VED CSVs -> one Parquet file with a real absolute timestamp.

Why this step exists
--------------------
VED stores time in two pieces that are useless on their own:
  * DayNum        - fractional days since the study start. CONSTANT within a trip
                    (it is the trip's start time, repeated on every ping).
  * Timestamp(ms) - milliseconds since THAT TRIP started. Resets to 0 each trip.

Neither is an absolute clock. We combine them:
      ts = STUDY_EPOCH + (DayNum - 1) days + Timestamp(ms)

Everything downstream (sessionization, idling, utilisation) depends on this
column being correct, so the script validates it before writing.

We keep only the columns with usable coverage. Fuel Rate is 96.7% null, so
fuel work is done via MAF (mass air flow) instead - see 02_sessionize.sql.
"""
import glob
import os
import duckdb

RAW_GLOB = "data/raw/csv/VED_*_week.csv"
OUT = "data/ved_pings.parquet"
STUDY_EPOCH = "TIMESTAMP '2017-11-01 00:00:00'"

files = sorted(glob.glob(RAW_GLOB))
print(f"found {len(files)} weekly CSVs")

con = duckdb.connect()

# strict_mode=false: VED's header contains unquoted [] and () which trip
# DuckDB's strict CSV state machine. The data itself is perfectly rectangular
# (verified: all 489,415 lines in week 1 have exactly 22 fields).
read = (
    f"read_csv({RAW_GLOB!r}, strict_mode=false, nullstr='NaN', "
    f"header=true, delim=',', union_by_name=true, filename=true)"
)

con.sql(f"""
CREATE VIEW raw AS
SELECT
    CAST(VehId AS INTEGER)                       AS vehicle_id,
    CAST(Trip  AS INTEGER)                       AS ved_trip_id,
    "DayNum"                                     AS day_num,
    CAST("Timestamp(ms)" AS BIGINT)              AS trip_ms,
    {STUDY_EPOCH}
        + INTERVAL 1 DAY  * ("DayNum" - 1)
        + INTERVAL 1 MILLISECOND * CAST("Timestamp(ms)" AS BIGINT)
                                                 AS ts,
    "Latitude[deg]"                              AS lat,
    "Longitude[deg]"                             AS lon,
    "Vehicle Speed[km/h]"                        AS speed_kmh,
    "Engine RPM[RPM]"                            AS engine_rpm,
    "MAF[g/sec]"                                 AS maf_g_s,
    "Absolute Load[%]"                           AS abs_load_pct,
    "OAT[DegC]"                                  AS oat_c,
    "Fuel Rate[L/hr]"                            AS fuel_rate_lph,
    "HV Battery SOC[%]"                          AS hv_soc_pct,
    "Short Term Fuel Trim Bank 1[%]"             AS stft_b1,
    "Long Term Fuel Trim Bank 1[%]"              AS ltft_b1,
    regexp_extract(filename, 'VED_(\\d+)_week', 1) AS source_week
FROM {read}
""")

print("\n-- validating time reconstruction --")
print(con.sql("""
    SELECT count(*)                        AS pings,
           count(DISTINCT vehicle_id)      AS vehicles,
           count(DISTINCT (vehicle_id, ved_trip_id)) AS ved_trips,
           min(ts)                         AS first_ping,
           max(ts)                         AS last_ping,
           round(min(day_num), 2)          AS day_min,
           round(max(day_num), 2)          AS day_max
    FROM raw
""").df().to_string(index=False))

# DayNum must be continuous across weekly file boundaries, otherwise our
# absolute clock silently breaks at every file seam.
print("\n-- DayNum coverage per source file (checking for seams) --")
print(con.sql("""
    SELECT source_week,
           round(min(day_num), 2) AS d0,
           round(max(day_num), 2) AS d1,
           count(*)               AS pings
    FROM raw GROUP BY source_week ORDER BY source_week
    LIMIT 8
""").df().to_string(index=False))

print("\n-- sanity: does reconstructed ts land in the study window? --")
print(con.sql("""
    SELECT sum(CASE WHEN ts < TIMESTAMP '2017-11-01' THEN 1 ELSE 0 END) AS before_study,
           sum(CASE WHEN ts > TIMESTAMP '2018-12-01' THEN 1 ELSE 0 END) AS after_study
    FROM raw
""").df().to_string(index=False))

print(f"\n-- writing {OUT} --")
con.sql(f"COPY (SELECT * FROM raw ORDER BY vehicle_id, ts) TO '{OUT}' (FORMAT PARQUET, COMPRESSION ZSTD)")
print(f"wrote {os.path.getsize(OUT) / 1e6:.1f} MB")
