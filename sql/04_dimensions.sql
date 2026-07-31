-- =====================================================================
-- 04_dimensions.sql  -  the "who" and "when" of the star schema
-- =====================================================================
-- A dimension describes things. A fact records events. Storing
-- "2.0L 4-cylinder automatic SUV" on all 22 million ping rows would be
-- both wasteful and impossible to keep consistent, so it lives here once
-- and the fact tables point at it.
--
-- dim_vehicle also fixes a real schema defect: VED ships vehicle metadata
-- in TWO Excel files whose columns disagree. The ICE/HEV file calls the
-- engine column "Vehicle Type"; the PHEV/EV file calls the same concept
-- "EngineType". A naive UNION would either fail or silently null one out.
-- We normalise both into `powertrain`.
-- =====================================================================

CREATE OR REPLACE TABLE dim_vehicle AS
WITH ice AS (
    SELECT
        CAST("VehId" AS INTEGER)                       AS vehicle_id,
        CAST("Vehicle Type" AS VARCHAR)                AS powertrain,
        CAST("Vehicle Class" AS VARCHAR)               AS vehicle_class,
        CAST("Engine Configuration & Displacement" AS VARCHAR) AS engine_desc,
        CAST("Transmission" AS VARCHAR)                AS transmission,
        CAST("Drive Wheels" AS VARCHAR)                AS drive_wheels,
        CAST("Generalized_Weight" AS VARCHAR)          AS weight_raw
    FROM st_ice
),
ev AS (
    SELECT
        CAST("VehId" AS INTEGER)                       AS vehicle_id,
        CAST("EngineType" AS VARCHAR)                  AS powertrain,   -- <- differently named column
        CAST("Vehicle Class" AS VARCHAR)               AS vehicle_class,
        CAST("Engine Configuration & Displacement" AS VARCHAR) AS engine_desc,
        CAST("Transmission" AS VARCHAR)                AS transmission,
        CAST("Drive Wheels" AS VARCHAR)                AS drive_wheels,
        CAST("Generalized_Weight" AS VARCHAR)          AS weight_raw
    FROM st_ev
),
unioned AS (
    SELECT * FROM ice
    UNION ALL
    SELECT * FROM ev
)
SELECT
    vehicle_id,
    powertrain,
    vehicle_class,
    engine_desc,
    -- "NO DATA" is a string masquerading as a value. Make it an honest NULL.
    nullif(transmission, 'NO DATA')                     AS transmission,
    nullif(drive_wheels, 'NO DATA')                     AS drive_wheels,
    TRY_CAST(nullif(weight_raw, 'NO DATA') AS INTEGER)  AS weight_lb,
    -- engine displacement lives inside a free-text blob like "4-FI 2.0L T/C";
    -- pull the number out so it can be grouped and compared
    TRY_CAST(regexp_extract(engine_desc, '([0-9]+\.[0-9]+)L', 1) AS DOUBLE) AS displacement_l,
    -- one clean analysis grouping instead of five raw powertrain strings
    CASE
        WHEN powertrain IN ('EV')            THEN 'Electric'
        WHEN powertrain IN ('PHEV')          THEN 'Plug-in Hybrid'
        WHEN powertrain IN ('HEV')           THEN 'Hybrid'
        WHEN powertrain IN ('ICE')           THEN 'Petrol'
        ELSE 'Unknown'
    END AS powertrain_group
FROM unioned;


-- ---------------------------------------------------------------------
-- dim_date - a row for EVERY calendar day in the study window.
--
-- This is the single most important table for honest reporting, and the
-- one beginners leave out. If a vehicle made no trips on a Tuesday, there
-- are simply NO ROWS for that Tuesday. Group by date and the day vanishes
-- - so "average trips per day" silently averages over active days only
-- and every utilisation number comes out too high.
--
-- The date spine gives us something to LEFT JOIN against, so zero-days
-- appear as actual zeros instead of disappearing.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE dim_date AS
SELECT
    d::DATE                                            AS date_key,
    extract(year    FROM d)                            AS year,
    extract(month   FROM d)                            AS month,
    extract(day     FROM d)                            AS day,
    extract(dayofweek FROM d)                          AS day_of_week,   -- 0 = Sunday
    strftime(d, '%A')                                  AS day_name,
    strftime(d, '%Y-%m')                               AS year_month,
    extract(dayofweek FROM d) IN (0, 6)                AS is_weekend,
    -- Ann Arbor, Michigan: meteorological seasons drive HVAC load, which
    -- drives fuel consumption. This makes seasonal analysis one GROUP BY.
    CASE
        WHEN extract(month FROM d) IN (12, 1, 2)  THEN 'Winter'
        WHEN extract(month FROM d) IN (3, 4, 5)   THEN 'Spring'
        WHEN extract(month FROM d) IN (6, 7, 8)   THEN 'Summer'
        ELSE 'Autumn'
    END                                                AS season
FROM generate_series(DATE '2017-11-01', DATE '2018-11-30', INTERVAL 1 DAY) AS t(d);
