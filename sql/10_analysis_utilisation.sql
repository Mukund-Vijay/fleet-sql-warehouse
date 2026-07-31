-- =====================================================================
-- 10_analysis_utilisation.sql   Q1-Q5   "Is the fleet actually being used?"
-- =====================================================================

-- ---------------------------------------------------------------------
-- Q1. What share of vehicle-days have NO RECORDED trips?
--
-- The whole point of the date spine. Group trips by date alone and days
-- with zero trips have no rows to group - they vanish, and utilisation
-- looks far better than it is. fact_vehicle_day carries explicit zeros.
--
-- *** READ THIS BEFORE QUOTING THE NUMBER ***
-- This measures days with no LOGGED trip, which is NOT the same as days
-- the vehicle sat unused. The fleet averages 0.31 recorded trips per
-- vehicle-day; a typical personal car makes 3-4. VED's OBD loggers
-- therefore captured a SAMPLE of driving, not all of it, so "unused" and
-- "unlogged" are not separable here.
--
-- The correct reading is: "77% of vehicle-days have no telematics
-- coverage" - a data-collection finding, not a utilisation finding. On a
-- real always-on fleet feed the same query WOULD measure utilisation,
-- which is why the query stays. See docs/LIMITATIONS.md.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q01_idle_days AS
SELECT
    count(*)                                                    AS vehicle_days_observed,
    sum(CASE WHEN is_idle_day THEN 1 ELSE 0 END)                AS idle_vehicle_days,
    round(100.0 * sum(CASE WHEN is_idle_day THEN 1 ELSE 0 END) / count(*), 1)
                                                                AS pct_days_unused,
    -- the naive number a beginner would report, for contrast
    round(avg(trips), 2)                                        AS avg_trips_per_day_correct,
    round(avg(CASE WHEN NOT is_idle_day THEN trips END), 2)      AS avg_trips_per_day_naive
FROM fact_vehicle_day;


-- ---------------------------------------------------------------------
-- Q2. How is usage distributed across the fleet? (Pareto check)
-- NTILE splits vehicles into quartiles by distance driven.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q02_usage_concentration AS
WITH per_vehicle AS (
    SELECT vehicle_id,
           sum(distance_km) AS total_km,
           count(*)         AS trips
    FROM fact_trip GROUP BY vehicle_id
),
quartiled AS (
    SELECT *, ntile(4) OVER (ORDER BY total_km DESC) AS usage_quartile
    FROM per_vehicle
)
SELECT
    usage_quartile,
    count(*)                     AS vehicles,
    round(sum(total_km))         AS total_km,
    round(100.0 * sum(total_km) / sum(sum(total_km)) OVER (), 1) AS pct_of_fleet_km,
    round(avg(total_km))         AS avg_km_per_vehicle
FROM quartiled
GROUP BY usage_quartile
ORDER BY usage_quartile;


-- ---------------------------------------------------------------------
-- Q3. Weekday vs weekend - is this a commuter fleet?
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q03_weekday_pattern AS
SELECT
    d.day_name,
    d.day_of_week,
    count(t.trip_key)                                   AS trips,
    round(avg(t.distance_km), 2)                        AS avg_trip_km,
    round(sum(t.distance_km))                           AS total_km
FROM dim_date d
LEFT JOIN fact_trip t ON t.date_key = d.date_key
GROUP BY d.day_name, d.day_of_week
ORDER BY d.day_of_week;


-- ---------------------------------------------------------------------
-- Q4. When do trips start? (commute peak detection)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q04_hourly_starts AS
SELECT
    extract(hour FROM start_ts)                         AS hour_of_day,
    count(*)                                            AS trips,
    round(100.0 * count(*) / sum(count(*)) OVER (), 2)  AS pct_of_trips,
    round(avg(distance_km), 2)                          AS avg_km
FROM fact_trip
GROUP BY hour_of_day
ORDER BY hour_of_day;


-- ---------------------------------------------------------------------
-- Q5. Longest streak of consecutive days each vehicle was driven.
--
-- GAPS AND ISLANDS, SECOND APPLICATION - same pattern as sessionization
-- but on calendar dates instead of timestamps. The trick: subtract a
-- row number from the date. Consecutive dates all collapse to the SAME
-- anchor value, so grouping by that anchor finds the runs.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q05_usage_streaks AS
WITH active_days AS (
    SELECT DISTINCT vehicle_id, date_key
    FROM fact_vehicle_day WHERE NOT is_idle_day
),
anchored AS (
    SELECT
        vehicle_id,
        date_key,
        date_key - (row_number() OVER (PARTITION BY vehicle_id ORDER BY date_key)
                    * INTERVAL 1 DAY) AS streak_anchor
    FROM active_days
),
streaks AS (
    SELECT vehicle_id, streak_anchor,
           count(*)      AS streak_days,
           min(date_key) AS streak_start,
           max(date_key) AS streak_end
    FROM anchored
    GROUP BY vehicle_id, streak_anchor
)
SELECT vehicle_id, streak_days, streak_start, streak_end
FROM streaks
ORDER BY streak_days DESC
LIMIT 15;
