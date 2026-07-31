-- =====================================================================
-- 01_staging.sql  -  clean the raw ping stream
-- =====================================================================
-- Input : data/ved_pings.parquet   (22.4M pings, 384 vehicles, 1 year)
-- Output: stg_ping                 (cleaned, deduplicated, flagged)
--
-- Cleaning decisions, and why:
--   * GPS at exactly (0,0) is the "null island" - a GPS module reporting
--     no fix. Dropped, not kept as a real location.
--   * Speed > 200 km/h in an Ann Arbor commuter fleet is a sensor fault,
--     not a supercar. Dropped.
--   * Negative speed / RPM are physically impossible. Dropped.
--   * Duplicate (vehicle_id, ts) keeps the first row. Duplicates arise
--     where weekly CSV files overlap at their seams.
--   * Everything dropped is COUNTED (see qa_staging below), never silently
--     discarded. A pipeline that hides what it threw away cannot be trusted.
-- =====================================================================

CREATE OR REPLACE TABLE stg_ping AS
WITH raw AS (
    SELECT
        vehicle_id,
        ved_trip_id,
        ts,
        lat,
        lon,
        speed_kmh,
        engine_rpm,
        maf_g_s,
        abs_load_pct,
        -- These four are 85-99% NULL in the source. DuckDB's CSV sniffer
        -- only sees "NaN" in its sample and types them as VARCHAR, so the
        -- few real readings arrive as text. TRY_CAST recovers them and
        -- turns anything genuinely unparseable into NULL rather than
        -- exploding the build.
        TRY_CAST(oat_c      AS DOUBLE) AS oat_c,
        TRY_CAST(hv_soc_pct AS DOUBLE) AS hv_soc_pct,
        source_week
    FROM read_parquet('data/ved_pings.parquet')
),
flagged AS (
    SELECT
        *,
        -- each flag is one specific, defensible reason to reject a ping
        (lat IS NULL OR lon IS NULL)                        AS bad_gps_null,
        (lat = 0 AND lon = 0)                               AS bad_gps_nullisland,
        (lat NOT BETWEEN -90  AND 90
         OR lon NOT BETWEEN -180 AND 180)                   AS bad_gps_range,
        (speed_kmh < 0 OR speed_kmh > 200)                  AS bad_speed,
        (engine_rpm < 0 OR engine_rpm > 10000)              AS bad_rpm
    FROM raw
),
deduped AS (
    SELECT *,
           row_number() OVER (PARTITION BY vehicle_id, ts ORDER BY ved_trip_id) AS rn
    FROM flagged
)
SELECT
    vehicle_id,
    ved_trip_id,
    ts,
    lat,
    lon,
    -- speed is the backbone of distance + idling, so null it rather than
    -- letting a bad value propagate into every downstream metric
    CASE WHEN bad_speed THEN NULL ELSE speed_kmh END AS speed_kmh,
    CASE WHEN bad_rpm   THEN NULL ELSE engine_rpm END AS engine_rpm,
    maf_g_s,
    abs_load_pct,
    oat_c,
    hv_soc_pct,
    source_week
FROM deduped
WHERE rn = 1
  AND NOT bad_gps_null
  AND NOT bad_gps_nullisland
  AND NOT bad_gps_range;


-- ---------------------------------------------------------------------
-- QA: what did cleaning actually remove? This table is a deliverable.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE qa_staging AS
WITH raw AS (
    SELECT vehicle_id, ts, lat, lon, speed_kmh, engine_rpm
    FROM read_parquet('data/ved_pings.parquet')
),
f AS (
    SELECT
        (lat IS NULL OR lon IS NULL)                 AS bad_gps_null,
        (lat = 0 AND lon = 0)                        AS bad_gps_nullisland,
        (lat NOT BETWEEN -90 AND 90
         OR lon NOT BETWEEN -180 AND 180)            AS bad_gps_range,
        (speed_kmh < 0 OR speed_kmh > 200)           AS bad_speed,
        (engine_rpm < 0 OR engine_rpm > 10000)       AS bad_rpm
    FROM raw
)
SELECT 'total_raw_pings'      AS check_name, count(*)                       AS n FROM raw
UNION ALL SELECT 'gps_null',        sum(bad_gps_null)::BIGINT        FROM f
UNION ALL SELECT 'gps_null_island', sum(bad_gps_nullisland)::BIGINT  FROM f
UNION ALL SELECT 'gps_out_of_range',sum(bad_gps_range)::BIGINT       FROM f
UNION ALL SELECT 'speed_implausible',sum(bad_speed)::BIGINT          FROM f
UNION ALL SELECT 'rpm_implausible', sum(bad_rpm)::BIGINT             FROM f
UNION ALL SELECT 'duplicate_veh_ts',
       (SELECT count(*) - count(DISTINCT (vehicle_id, ts)) FROM raw)::BIGINT
UNION ALL SELECT 'kept_after_cleaning', (SELECT count(*) FROM stg_ping)::BIGINT;
