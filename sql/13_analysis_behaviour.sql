-- =====================================================================
-- 13_analysis_behaviour.sql   Q16-Q20   "How is the fleet being driven?"
-- =====================================================================

-- ---------------------------------------------------------------------
-- Q16. Harsh acceleration and braking events per 100 km.
--
-- Derived entirely from consecutive speed readings:
--     a = (v2 - v1) / dt   [km/h per second]
-- Thresholds: +/- 10 km/h per second. That is roughly 2.8 m/s^2, the
-- band commercial telematics providers commonly treat as harsh.
--
-- dt is restricted to <= 3s because a "speed change" measured across a
-- 40-second gap is not an acceleration event - it is missing data.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q16_harsh_events AS
WITH accel AS (
    SELECT
        vehicle_id,
        session_seq,
        (lead(speed_kmh) OVER w - speed_kmh)
            / nullif(date_diff('second', ts, lead(ts) OVER w), 0) AS accel_kmh_s,
        date_diff('second', ts, lead(ts) OVER w)                  AS dt_s
    FROM stg_ping_sessionized
    WINDOW w AS (PARTITION BY vehicle_id, session_seq ORDER BY ts)
),
events AS (
    SELECT
        vehicle_id,
        sum(CASE WHEN accel_kmh_s >  10 THEN 1 ELSE 0 END) AS harsh_accel,
        sum(CASE WHEN accel_kmh_s < -10 THEN 1 ELSE 0 END) AS harsh_brake
    FROM accel
    WHERE dt_s BETWEEN 1 AND 3
    GROUP BY vehicle_id
),
distance AS (
    SELECT vehicle_id, sum(distance_km) AS total_km, count(*) AS trips
    FROM fact_trip GROUP BY vehicle_id
)
SELECT
    e.vehicle_id,
    v.vehicle_class,
    d.trips,
    round(d.total_km)                                            AS total_km,
    e.harsh_accel,
    e.harsh_brake,
    round(100.0 * (e.harsh_accel + e.harsh_brake) / nullif(d.total_km, 0), 2)
                                                                 AS events_per_100km
FROM events e
JOIN distance d USING (vehicle_id)
JOIN dim_vehicle v USING (vehicle_id)
WHERE d.total_km > 200
ORDER BY events_per_100km DESC
LIMIT 20;


-- ---------------------------------------------------------------------
-- Q17. Speeding exposure: share of moving time above 105 km/h
-- (Michigan's rural motorway limit is 70 mph / 113 km/h; 105 is a
-- deliberately conservative flag.)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q17_speeding_exposure AS
SELECT
    v.vehicle_class,
    count(DISTINCT p.vehicle_id)                                    AS vehicles,
    round(sum(CASE WHEN p.speed_kmh > 105 THEN p.dt_s ELSE 0 END) / 3600.0, 1)
                                                                    AS hours_over_105,
    round(100.0 * sum(CASE WHEN p.speed_kmh > 105 THEN p.dt_s ELSE 0 END)
          / nullif(sum(CASE WHEN p.speed_kmh >= 1 THEN p.dt_s ELSE 0 END), 0), 3)
                                                                    AS pct_moving_time_speeding
FROM stg_ping_dt p
JOIN dim_vehicle v USING (vehicle_id)
GROUP BY v.vehicle_class
ORDER BY pct_moving_time_speeding DESC;


-- ---------------------------------------------------------------------
-- Q18. Night driving (22:00-05:00) - an elevated-risk window used by
-- insurance telematics scoring.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q18_night_driving AS
WITH classified AS (
    SELECT
        vehicle_id,
        CASE WHEN extract(hour FROM start_ts) >= 22
               OR extract(hour FROM start_ts) < 5
             THEN 'night' ELSE 'day' END AS period,
        distance_km
    FROM fact_trip
)
SELECT
    period,
    count(*)                                                    AS trips,
    round(100.0 * count(*) / sum(count(*)) OVER (), 1)          AS pct_of_trips,
    round(sum(distance_km))                                     AS total_km,
    round(avg(distance_km), 2)                                  AS avg_trip_km
FROM classified
GROUP BY period;


-- ---------------------------------------------------------------------
-- Q19. The short-trip problem.
--
-- An engine needs roughly 5-8 km to reach operating temperature. Trips
-- shorter than that run cold the whole way: worse fuel economy, more
-- engine wear, more emissions. This sizes the problem.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q19_short_trip_problem AS
WITH banded AS (
    SELECT
        CASE
            WHEN distance_km <  1 THEN 'a. under 1 km'
            WHEN distance_km <  3 THEN 'b. 1-3 km'
            WHEN distance_km <  8 THEN 'c. 3-8 km'
            WHEN distance_km < 20 THEN 'd. 8-20 km'
            ELSE                       'e. over 20 km'
        END AS trip_band,
        distance_km, fuel_l, duration_s, maf_ping_count
    FROM fact_trip
)
SELECT
    trip_band,
    count(*)                                                    AS trips,
    round(100.0 * count(*) / sum(count(*)) OVER (), 1)          AS pct_of_trips,
    round(sum(distance_km))                                     AS total_km,
    round(100.0 * sum(distance_km) / sum(sum(distance_km)) OVER (), 1) AS pct_of_km,
    round(sum(CASE WHEN maf_ping_count > 0 THEN distance_km END)
          / nullif(sum(CASE WHEN maf_ping_count > 0 THEN fuel_l END), 0), 2) AS km_per_litre
FROM banded
GROUP BY trip_band
ORDER BY trip_band;


-- ---------------------------------------------------------------------
-- Q20. Trip chaining: how often does a vehicle start a new trip within
-- 30 minutes of finishing the last one? (errand-running behaviour, and
-- a check that our 5-minute threshold did not over-split)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q20_trip_chaining AS
WITH gaps AS (
    SELECT
        vehicle_id,
        date_diff('minute', lag(end_ts) OVER (PARTITION BY vehicle_id ORDER BY start_ts),
                  start_ts) AS gap_min
    FROM fact_trip
)
SELECT
    CASE
        WHEN gap_min <    5 THEN 'a. under 5 min'
        WHEN gap_min <   15 THEN 'b. 5-15 min'
        WHEN gap_min <   30 THEN 'c. 15-30 min'
        WHEN gap_min <  120 THEN 'd. 30-120 min'
        WHEN gap_min < 1440 THEN 'e. 2-24 hours'
        ELSE                     'f. over a day'
    END AS gap_band,
    count(*)                                            AS transitions,
    round(100.0 * count(*) / sum(count(*)) OVER (), 1)  AS pct
FROM gaps
WHERE gap_min IS NOT NULL
GROUP BY gap_band
ORDER BY gap_band;
