-- =====================================================================
-- 03_sessionize.sql  -  turn 22.4M pings into trips (gaps and islands)
-- =====================================================================
-- THRESHOLD = 5 minutes. Not folklore - chosen by 02_threshold_study.sql,
-- which scored 12 candidates against VED's own trip labels:
--     5 min  -> F1 0.9942  (precision 0.9901, recall 0.9984)
--    30 min  -> F1 0.9794  (precision 0.9981, recall 0.9613)
-- The conventional 30-minute default would silently merge 1,244 real trips
-- into their neighbours - about 3.9% of the fleet's trips, gone.
--
-- THE PATTERN (gaps and islands), in three moves:
--   1. LAG  ......... how long since this vehicle's previous ping?
--   2. FLAG ......... 1 if that gap exceeds the threshold, else 0
--   3. RUNNING SUM .. that cumulative total IS the session id, because it
--                     ticks up by exactly one at every break and stays
--                     flat everywhere else.
--
-- That is the whole trick. Three window functions, no procedural code,
-- no loops - and it scales to 22 million rows in a few seconds.
-- =====================================================================

CREATE OR REPLACE TABLE stg_ping_sessionized AS
WITH with_gap AS (
    -- MOVE 1: look back one ping, per vehicle, in time order
    SELECT
        vehicle_id,
        ved_trip_id,
        ts,
        lat, lon, speed_kmh, engine_rpm, maf_g_s, abs_load_pct, oat_c, hv_soc_pct,
        date_diff('second',
                  lag(ts) OVER (PARTITION BY vehicle_id ORDER BY ts),
                  ts) AS gap_s
    FROM stg_ping
),
with_flag AS (
    -- MOVE 2: mark the breaks. The first ping of a vehicle has no previous
    -- ping (gap_s IS NULL) and is by definition the start of a session.
    SELECT
        *,
        CASE WHEN gap_s IS NULL OR gap_s > 5 * 60 THEN 1 ELSE 0 END AS is_new_session
    FROM with_gap
)
-- MOVE 3: the running sum of those flags is the session number
SELECT
    *,
    sum(is_new_session) OVER (
        PARTITION BY vehicle_id ORDER BY ts
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS session_seq
FROM with_flag;


-- ---------------------------------------------------------------------
-- Validate the derived sessions against VED's ground-truth trip labels.
-- Two independent checks:
--   (a) counts   - did we produce roughly the right NUMBER of trips?
--   (b) purity   - does each derived session map to exactly one real trip?
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE qa_sessionization AS
WITH derived AS (
    SELECT vehicle_id, session_seq, count(DISTINCT ved_trip_id) AS ved_trips_inside
    FROM stg_ping_sessionized
    GROUP BY vehicle_id, session_seq
),
truth AS (
    SELECT vehicle_id, ved_trip_id, count(DISTINCT session_seq) AS sessions_inside
    FROM stg_ping_sessionized
    GROUP BY vehicle_id, ved_trip_id
)
SELECT 'derived_sessions'            AS metric, count(*)::BIGINT AS value FROM derived
UNION ALL
SELECT 'ved_labelled_trips',         count(*)::BIGINT FROM truth
UNION ALL
SELECT 'pure_sessions_1_trip_each',  count(*)::BIGINT FROM derived WHERE ved_trips_inside = 1
UNION ALL
SELECT 'impure_sessions_merged',     count(*)::BIGINT FROM derived WHERE ved_trips_inside > 1
UNION ALL
SELECT 'ved_trips_split_apart',      count(*)::BIGINT FROM truth   WHERE sessions_inside > 1;
