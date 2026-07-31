-- =====================================================================
-- 14_analysis_quality.sql   Q21-Q25   "Should anyone believe these numbers?"
-- =====================================================================
-- Analysis nobody asked for is the analysis that earns trust. Every
-- derived metric in this warehouse is an estimate; this file states how
-- good each estimate is and where it breaks.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Q21. Do our two INDEPENDENT distance methods agree?
--
-- Method A integrates speed over time. Method B is haversine over GPS.
-- They share no inputs, so agreement is real evidence. Systematic
-- disagreement would mean one of them is broken.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q21_distance_agreement AS
WITH cmp AS (
    SELECT
        distance_km,
        distance_km_gps,
        100.0 * (distance_km - distance_km_gps) / nullif(distance_km_gps, 0) AS pct_diff
    FROM fact_trip
    WHERE distance_km > 1 AND distance_km_gps > 1
)
SELECT
    count(*)                                        AS trips_compared,
    round(avg(pct_diff), 2)                         AS mean_pct_diff,
    round(median(pct_diff), 2)                      AS median_pct_diff,
    round(quantile_cont(abs(pct_diff), 0.90), 2)    AS p90_abs_pct_diff,
    round(100.0 * sum(CASE WHEN abs(pct_diff) < 5  THEN 1 ELSE 0 END) / count(*), 1)
                                                    AS pct_within_5pct,
    round(100.0 * sum(CASE WHEN abs(pct_diff) < 10 THEN 1 ELSE 0 END) / count(*), 1)
                                                    AS pct_within_10pct
FROM cmp;


-- ---------------------------------------------------------------------
-- Q22. Sensor coverage - which metrics can we actually compute, and for
-- how much of the fleet? The honest denominator behind every average.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q22_sensor_coverage AS
SELECT
    'speed'        AS sensor,
    round(100.0 * count(speed_kmh)   / count(*), 2) AS pct_populated,
    count(DISTINCT CASE WHEN speed_kmh IS NOT NULL THEN vehicle_id END) AS vehicles_with_data
FROM stg_ping
UNION ALL SELECT 'engine_rpm', round(100.0 * count(engine_rpm) / count(*), 2),
    count(DISTINCT CASE WHEN engine_rpm IS NOT NULL THEN vehicle_id END) FROM stg_ping
UNION ALL SELECT 'maf_airflow', round(100.0 * count(maf_g_s) / count(*), 2),
    count(DISTINCT CASE WHEN maf_g_s IS NOT NULL THEN vehicle_id END) FROM stg_ping
UNION ALL SELECT 'outside_temp', round(100.0 * count(oat_c) / count(*), 2),
    count(DISTINCT CASE WHEN oat_c IS NOT NULL THEN vehicle_id END) FROM stg_ping
UNION ALL SELECT 'hv_battery_soc', round(100.0 * count(hv_soc_pct) / count(*), 2),
    count(DISTINCT CASE WHEN hv_soc_pct IS NOT NULL THEN vehicle_id END) FROM stg_ping
ORDER BY pct_populated DESC;


-- ---------------------------------------------------------------------
-- Q23. Vehicles that went dark - the longest reporting gaps.
--
-- A telematics unit that stops transmitting looks identical to a vehicle
-- that stopped moving. Distinguishing them matters: one is a fleet
-- utilisation problem, the other is a hardware fault.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q23_reporting_gaps AS
WITH bounds AS (
    SELECT vehicle_id, min(date_key) AS first_seen, max(date_key) AS last_seen,
           count(DISTINCT date_key) AS active_days
    FROM fact_trip GROUP BY vehicle_id
),
gaps AS (
    SELECT
        vehicle_id,
        date_key,
        date_diff('day',
                  lag(date_key) OVER (PARTITION BY vehicle_id ORDER BY date_key),
                  date_key) AS gap_days
    FROM (SELECT DISTINCT vehicle_id, date_key FROM fact_trip)
)
SELECT
    g.vehicle_id,
    b.first_seen,
    b.last_seen,
    b.active_days,
    date_diff('day', b.first_seen, b.last_seen) + 1 AS window_days,
    max(g.gap_days)                                 AS longest_silence_days
FROM gaps g
JOIN bounds b USING (vehicle_id)
GROUP BY g.vehicle_id, b.first_seen, b.last_seen, b.active_days
HAVING max(g.gap_days) > 30
ORDER BY longest_silence_days DESC
LIMIT 15;


-- ---------------------------------------------------------------------
-- Q24. Where did our sessionization disagree with VED's labels, and why?
--
-- 5 minutes scored F1 = 0.9942, but that leaves ~0.6% wrong. This
-- inspects the failures instead of hiding them.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q24_sessionization_errors AS
WITH derived AS (
    SELECT vehicle_id, session_seq,
           count(DISTINCT ved_trip_id) AS ved_trips_inside,
           min(ts) AS session_start,
           date_diff('second', min(ts), max(ts)) AS session_s
    FROM stg_ping_sessionized
    GROUP BY vehicle_id, session_seq
),
truth AS (
    SELECT vehicle_id, ved_trip_id,
           count(DISTINCT session_seq) AS sessions_inside
    FROM stg_ping_sessionized
    GROUP BY vehicle_id, ved_trip_id
)
SELECT 'merged: 2+ real trips became one session' AS error_type,
       count(*)::BIGINT AS n,
       round(avg(session_s) / 60.0, 1) AS avg_session_min
FROM derived WHERE ved_trips_inside > 1
UNION ALL
SELECT 'split: 1 real trip became 2+ sessions',
       count(*)::BIGINT,
       NULL
FROM truth WHERE sessions_inside > 1
UNION ALL
SELECT 'correct: 1 session = 1 real trip',
       count(*)::BIGINT,
       round(avg(session_s) / 60.0, 1)
FROM derived WHERE ved_trips_inside = 1;


-- ---------------------------------------------------------------------
-- Q25. The fleet scorecard - one row, the numbers a manager wants.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q25_fleet_scorecard AS
SELECT
    (SELECT count(*) FROM dim_vehicle)                              AS vehicles,
    (SELECT count(*) FROM fact_trip)                                AS trips,
    (SELECT round(sum(distance_km)) FROM fact_trip)                 AS total_km,
    (SELECT round(sum(duration_s) / 3600.0) FROM fact_trip)         AS engine_hours,
    (SELECT round(100.0 * sum(idle_s) / nullif(sum(idle_s + moving_s), 0), 1)
       FROM fact_trip)                                              AS pct_time_idling,
    (SELECT round(sum(distance_km) / nullif(sum(fuel_l), 0), 2)
       FROM fact_trip t JOIN dim_vehicle v USING (vehicle_id)
      WHERE v.powertrain_group = 'Petrol' AND t.maf_ping_count > 0) AS petrol_km_per_litre,
    (SELECT round(100.0 * sum(CASE WHEN is_idle_day THEN 1 ELSE 0 END) / count(*), 1)
       FROM fact_vehicle_day)                                       AS pct_vehicle_days_unused,
    (SELECT round(avg(distance_km), 2) FROM fact_trip)              AS avg_trip_km;
