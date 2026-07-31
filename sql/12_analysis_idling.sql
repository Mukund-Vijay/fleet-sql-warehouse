-- =====================================================================
-- 12_analysis_idling.sql   Q11-Q15   "Where is money being burned?"
-- =====================================================================
-- Idling is the purest waste in any fleet: fuel consumed to move nobody.
-- It appears NOWHERE in the raw data. We derived it from a two-condition
-- test on consecutive pings - engine turning, wheels not.
--
-- Fuel price: USD 0.75/litre (US regular petrol, 2018 average - the study
-- ran in Michigan in 2017-18). Kept as a named constant so the assumption
-- is visible and swappable rather than buried in arithmetic.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Q11. Fleet-wide: how much engine-on time is spent going nowhere?
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q11_fleet_idle_summary AS
SELECT
    round(sum(idle_s)   / 3600.0)                               AS idle_hours,
    round(sum(moving_s) / 3600.0)                               AS moving_hours,
    round(100.0 * sum(idle_s) / nullif(sum(idle_s + moving_s), 0), 1)
                                                                AS pct_time_idling,
    count(*)                                                    AS trips,
    round(avg(idle_s), 1)                                       AS avg_idle_s_per_trip
FROM fact_trip;


-- ---------------------------------------------------------------------
-- Q12. Worst idlers, with the waste priced.
--
-- A petrol engine at idle burns roughly 0.6-0.8 L/hour. We use 0.7.
-- This converts a sensor artefact into a number a manager can act on.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q12_worst_idlers AS
WITH per_vehicle AS (
    SELECT
        v.vehicle_id,
        v.vehicle_class,
        v.powertrain_group,
        count(*)                                                    AS trips,
        round(sum(t.idle_s) / 3600.0, 1)                            AS idle_hours,
        round(100.0 * sum(t.idle_s) / nullif(sum(t.idle_s + t.moving_s), 0), 1)
                                                                    AS pct_idle,
        round(sum(t.distance_km))                                   AS total_km
    FROM fact_trip t
    JOIN dim_vehicle v USING (vehicle_id)
    WHERE v.powertrain_group = 'Petrol'     -- hybrids legitimately cut the engine
    GROUP BY v.vehicle_id, v.vehicle_class, v.powertrain_group
    HAVING count(*) >= 30
)
SELECT
    vehicle_id, vehicle_class, trips, total_km, idle_hours, pct_idle,
    round(idle_hours * 0.7, 1)                  AS wasted_litres,
    round(idle_hours * 0.7 * 0.75, 2)           AS wasted_usd
FROM per_vehicle
ORDER BY idle_hours DESC
LIMIT 15;


-- ---------------------------------------------------------------------
-- Q13. Does idling spike in winter? (warm-up behaviour)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q13_idling_by_season AS
SELECT
    d.season,
    count(*)                                                        AS trips,
    round(100.0 * sum(t.idle_s) / nullif(sum(t.idle_s + t.moving_s), 0), 1)
                                                                    AS pct_idle,
    round(avg(t.idle_s), 1)                                         AS avg_idle_s,
    round(avg(t.avg_outside_temp_c), 1)                             AS avg_temp_c
FROM fact_trip t
JOIN dim_date d ON d.date_key = t.date_key
JOIN dim_vehicle v ON v.vehicle_id = t.vehicle_id
WHERE v.powertrain_group = 'Petrol'
GROUP BY d.season
ORDER BY pct_idle DESC;


-- ---------------------------------------------------------------------
-- Q14. The single longest idle EVENTS in the fleet.
--
-- GAPS AND ISLANDS, THIRD APPLICATION. Sessionization grouped pings by
-- time gaps; this groups CONSECUTIVE pings that share a condition
-- (engine on + stationary) into continuous runs. Same three moves:
-- flag the state change, running-sum it into a group id, aggregate.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q14_longest_idle_events AS
WITH flagged AS (
    SELECT
        vehicle_id, session_seq, ts, dt_s,
        CASE WHEN engine_rpm > 300 AND coalesce(speed_kmh, 0) < 1
             THEN 1 ELSE 0 END AS is_idling
    FROM stg_ping_dt
),
state_change AS (
    SELECT *,
        CASE WHEN is_idling <> coalesce(
                 lag(is_idling) OVER (PARTITION BY vehicle_id, session_seq ORDER BY ts), -1)
             THEN 1 ELSE 0 END AS changed
    FROM flagged
),
grouped AS (
    SELECT *,
        sum(changed) OVER (PARTITION BY vehicle_id, session_seq ORDER BY ts
                           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS run_id
    FROM state_change
)
SELECT
    vehicle_id,
    min(ts)                             AS idle_start,
    round(sum(dt_s) / 60.0, 1)          AS idle_minutes,
    count(*)                            AS pings
FROM grouped
WHERE is_idling = 1
GROUP BY vehicle_id, session_seq, run_id
HAVING sum(dt_s) > 60
ORDER BY sum(dt_s) DESC
LIMIT 15;


-- ---------------------------------------------------------------------
-- Q15. The bottom line: what would eliminating excess idling save?
-- Benchmark: best-quartile vehicles idle ~5% of engine-on time. Anything
-- above that is addressable through driver coaching.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q15_idle_savings_opportunity AS
WITH per_vehicle AS (
    SELECT
        t.vehicle_id,
        sum(t.idle_s) / 3600.0                                          AS idle_hours,
        100.0 * sum(t.idle_s) / nullif(sum(t.idle_s + t.moving_s), 0)   AS pct_idle,
        sum(t.idle_s + t.moving_s) / 3600.0                             AS engine_hours
    FROM fact_trip t
    JOIN dim_vehicle v USING (vehicle_id)
    WHERE v.powertrain_group = 'Petrol'
    GROUP BY t.vehicle_id
    HAVING sum(t.idle_s + t.moving_s) > 3600
),
target AS (SELECT 5.0 AS target_pct)
SELECT
    count(*)                                                        AS vehicles,
    round(sum(idle_hours), 1)                                       AS current_idle_hours,
    round(sum(engine_hours * (SELECT target_pct FROM target) / 100.0), 1)
                                                                    AS target_idle_hours,
    round(greatest(sum(idle_hours) - sum(engine_hours * (SELECT target_pct FROM target) / 100.0), 0), 1)
                                                                    AS excess_idle_hours,
    round(greatest(sum(idle_hours) - sum(engine_hours * (SELECT target_pct FROM target) / 100.0), 0)
          * 0.7 * 0.75, 2)                                          AS annual_usd_savings
FROM per_vehicle;
