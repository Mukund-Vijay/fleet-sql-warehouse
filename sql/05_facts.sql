-- =====================================================================
-- 05_facts.sql  -  the star schema's fact tables
-- =====================================================================
-- fact_trip       : one row per derived trip     (the grain: a journey)
-- fact_vehicle_day: one row per vehicle per DAY  (the grain: a day)
--
-- Everything in here is DERIVED. None of these columns exist in the raw
-- data. There is no odometer, no trip-distance field, no idle flag and
-- no usable fuel-rate column - they are all computed from the physics of
-- consecutive pings.
-- =====================================================================

-- Per-ping time deltas, needed to integrate anything over time.
CREATE OR REPLACE TABLE stg_ping_dt AS
SELECT
    vehicle_id,
    session_seq,
    ts,
    lat, lon, speed_kmh, engine_rpm, maf_g_s, oat_c,
    lead(lat) OVER w AS next_lat,
    lead(lon) OVER w AS next_lon,
    -- Seconds until the NEXT ping, computed in MILLISECONDS then divided.
    --
    -- This is not pedantry. VED samples faster than 1 Hz - the measured
    -- median interval is 0.6s and the mean is 0.763s. Using
    -- date_diff('second', ...) collapses 39.5% of all intervals to zero
    -- and rounds the rest to whole seconds, which distorts every
    -- per-ping quantity we integrate. Milliseconds keep the real spacing.
    coalesce(date_diff('millisecond', ts, lead(ts) OVER w), 0) / 1000.0 AS dt_s_raw,
    -- CAPPED delta. Pings normally arrive well under a second apart, but
    -- gaps up to 124 minutes exist inside a single trip. Integrating
    -- 60 km/h across a two-hour hole would invent 120 phantom kilometres.
    -- Beyond 10s we simply do not know what the vehicle did, so we refuse
    -- to guess. This UNDER-counts rather than fabricating distance.
    least(coalesce(date_diff('millisecond', ts, lead(ts) OVER w), 0) / 1000.0, 10) AS dt_s
FROM stg_ping_sessionized
WINDOW w AS (PARTITION BY vehicle_id, session_seq ORDER BY ts);


CREATE OR REPLACE TABLE fact_trip AS
SELECT
    -- surrogate key: vehicle + session number uniquely identifies a trip
    vehicle_id * 1000000 + session_seq          AS trip_key,
    vehicle_id,
    session_seq,
    min(ts)                                     AS start_ts,
    max(ts)                                     AS end_ts,
    min(ts)::DATE                               AS date_key,
    date_diff('second', min(ts), max(ts))       AS duration_s,
    count(*)                                    AS ping_count,

    -- ---- DISTANCE, method 1: integrate speed over time -----------------
    -- speed[km/h] * dt[s] / 3600 = km. Robust to GPS jitter.
    round(sum(coalesce(speed_kmh, 0) * dt_s) / 3600.0, 4) AS distance_km,

    -- ---- DISTANCE, method 2: haversine over GPS ------------------------
    -- An INDEPENDENT estimate. Two methods that agree are believable;
    -- two that disagree tell you something is wrong. Cross-checked in
    -- 20_qa_distance_agreement.sql.
    round(sum(
        CASE WHEN next_lat IS NULL OR dt_s_raw > 10 THEN 0 ELSE
            2 * 6371.0 * asin(sqrt(
                  pow(sin(radians(next_lat - lat) / 2), 2)
                + cos(radians(lat)) * cos(radians(next_lat))
                * pow(sin(radians(next_lon - lon) / 2), 2)
            ))
        END
    ), 4)                                       AS distance_km_gps,

    -- ---- TIME BREAKDOWN ------------------------------------------------
    -- Idling = engine turning but wheels not. Pure waste: fuel burned to
    -- move nobody. This is a headline fleet-cost metric and it exists
    -- nowhere in the raw data.
    sum(CASE WHEN engine_rpm > 300 AND coalesce(speed_kmh, 0) < 1
             THEN dt_s ELSE 0 END)              AS idle_s,
    sum(CASE WHEN coalesce(speed_kmh, 0) >= 1
             THEN dt_s ELSE 0 END)              AS moving_s,

    -- ---- SPEED ---------------------------------------------------------
    round(max(speed_kmh), 1)                    AS max_speed_kmh,
    round(avg(CASE WHEN speed_kmh >= 1 THEN speed_kmh END), 2) AS avg_moving_speed_kmh,

    -- ---- FUEL, derived from airflow ------------------------------------
    -- The Fuel Rate column is 96.7% NULL, so it is unusable. But MAF
    -- (mass air flow, g/s) is only 18% NULL, and an engine burns air and
    -- fuel in a near-fixed ratio:
    --     fuel_grams/s = MAF / 14.7        (stoichiometric AFR, petrol)
    --     litres/s     = grams/s / 745     (density of petrol, g/L)
    -- So we RECONSTRUCT the missing metric instead of dropping the
    -- analysis. Approximate under hard acceleration (engines run rich),
    -- which is documented as a known limitation.
    round(sum(coalesce(maf_g_s, 0) / 14.7 / 745.0 * dt_s), 5) AS fuel_l,

    round(avg(oat_c), 1)                        AS avg_outside_temp_c,
    count(maf_g_s)                              AS maf_ping_count
FROM stg_ping_dt
GROUP BY vehicle_id, session_seq;


-- ---------------------------------------------------------------------
-- fact_vehicle_day - built on the DATE SPINE so that days a vehicle did
-- not move exist as explicit zeros. Without this, utilisation and
-- "average trips per day" are computed only over active days and come
-- out systematically too high.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE fact_vehicle_day AS
WITH vehicle_window AS (
    -- only count days inside each vehicle's own observation window; a car
    -- that joined the study in March should not be scored as "idle" for
    -- November through February.
    SELECT vehicle_id, min(date_key) AS first_seen, max(date_key) AS last_seen
    FROM fact_trip GROUP BY vehicle_id
),
spine AS (
    SELECT v.vehicle_id, d.date_key
    FROM vehicle_window v
    JOIN dim_date d
      ON d.date_key BETWEEN v.first_seen AND v.last_seen
)
SELECT
    s.vehicle_id,
    s.date_key,
    count(t.trip_key)                              AS trips,
    coalesce(sum(t.distance_km), 0)                AS distance_km,
    coalesce(sum(t.duration_s), 0)                 AS engine_on_s,
    coalesce(sum(t.idle_s), 0)                     AS idle_s,
    coalesce(sum(t.moving_s), 0)                   AS moving_s,
    coalesce(sum(t.fuel_l), 0)                     AS fuel_l,
    (count(t.trip_key) = 0)                        AS is_idle_day
FROM spine s
LEFT JOIN fact_trip t
       ON t.vehicle_id = s.vehicle_id
      AND t.date_key   = s.date_key
GROUP BY s.vehicle_id, s.date_key;
