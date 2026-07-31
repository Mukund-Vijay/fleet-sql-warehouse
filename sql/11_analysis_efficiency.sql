-- =====================================================================
-- 11_analysis_efficiency.sql   Q6-Q10   "What does it cost to run?"
-- =====================================================================
-- Every fuel figure here is DERIVED from mass air flow (see 05_facts.sql).
-- Trips with no MAF coverage are excluded rather than counted as zero
-- fuel - an EV burning 0 litres is real, a petrol car with a dead MAF
-- sensor reading 0 litres is a lie that would drag the fleet average down.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Q6. Fuel efficiency by powertrain. The headline comparison.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q06_efficiency_by_powertrain AS
SELECT
    v.powertrain_group,
    count(DISTINCT v.vehicle_id)                    AS vehicles,
    count(*)                                        AS trips,
    round(sum(t.distance_km))                       AS total_km,
    round(sum(t.fuel_l), 1)                         AS total_fuel_l,
    round(sum(t.distance_km) / nullif(sum(t.fuel_l), 0), 2) AS km_per_litre,
    -- litres/100km is how fleets actually quote consumption
    round(100.0 * sum(t.fuel_l) / nullif(sum(t.distance_km), 0), 2) AS l_per_100km
FROM fact_trip t
JOIN dim_vehicle v USING (vehicle_id)
WHERE t.distance_km > 0.5          -- ignore trivial manoeuvres
  AND t.maf_ping_count > 0         -- require real airflow data
GROUP BY v.powertrain_group
ORDER BY km_per_litre DESC;


-- ---------------------------------------------------------------------
-- Q7. The cold-weather penalty.
--
-- Ann Arbor winters hit -20C. Cold engines run rich, cabin heating draws
-- load, and winter fuel blends carry less energy. This quantifies it.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q07_temperature_penalty AS
WITH binned AS (
    SELECT
        CASE
            WHEN t.avg_outside_temp_c <  -10 THEN 'a. below -10C'
            WHEN t.avg_outside_temp_c <    0 THEN 'b. -10 to 0C'
            WHEN t.avg_outside_temp_c <   10 THEN 'c. 0 to 10C'
            WHEN t.avg_outside_temp_c <   20 THEN 'd. 10 to 20C'
            WHEN t.avg_outside_temp_c <   30 THEN 'e. 20 to 30C'
            ELSE                                  'f. above 30C'
        END AS temp_band,
        t.distance_km, t.fuel_l
    FROM fact_trip t
    JOIN dim_vehicle v USING (vehicle_id)
    WHERE t.avg_outside_temp_c IS NOT NULL
      AND t.distance_km > 1
      AND t.maf_ping_count > 0
      AND v.powertrain_group = 'Petrol'   -- hold powertrain constant
),
agg AS (
    SELECT temp_band,
           count(*) AS trips,
           round(sum(distance_km) / nullif(sum(fuel_l), 0), 2) AS km_per_litre
    FROM binned GROUP BY temp_band
)
SELECT
    temp_band, trips, km_per_litre,
    -- compare every band against the warmest one
    round(100.0 * (km_per_litre - last_value(km_per_litre) OVER (ORDER BY temp_band
          ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING))
          / last_value(km_per_litre) OVER (ORDER BY temp_band
          ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING), 1) AS pct_vs_warmest
FROM agg
ORDER BY temp_band;


-- ---------------------------------------------------------------------
-- Q8. Efficiency vs average speed - the classic U-curve.
-- Crawling wastes fuel (engine on, no distance); so does motorway speed
-- (drag rises with the square of velocity). The sweet spot sits between.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q08_speed_efficiency_curve AS
SELECT
    10 * CAST(floor(t.avg_moving_speed_kmh / 10) AS INTEGER) AS speed_band_kmh,
    count(*)                                                 AS trips,
    round(sum(t.distance_km) / nullif(sum(t.fuel_l), 0), 2)  AS km_per_litre,
    round(avg(t.distance_km), 2)                             AS avg_trip_km
FROM fact_trip t
JOIN dim_vehicle v USING (vehicle_id)
WHERE t.avg_moving_speed_kmh IS NOT NULL
  AND t.distance_km > 1
  AND t.maf_ping_count > 0
  AND v.powertrain_group = 'Petrol'
GROUP BY speed_band_kmh
HAVING count(*) >= 50            -- suppress noisy tail bands
ORDER BY speed_band_kmh;


-- ---------------------------------------------------------------------
-- Q9. Does engine size predict consumption? (it should - a sanity check
-- on our derived fuel figures, using physics we already trust)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q09_efficiency_by_displacement AS
SELECT
    v.displacement_l,
    v.vehicle_class,
    count(DISTINCT v.vehicle_id)                            AS vehicles,
    count(*)                                                AS trips,
    round(sum(t.distance_km) / nullif(sum(t.fuel_l), 0), 2) AS km_per_litre
FROM fact_trip t
JOIN dim_vehicle v USING (vehicle_id)
WHERE v.powertrain_group = 'Petrol'
  AND v.displacement_l IS NOT NULL
  AND t.distance_km > 1
  AND t.maf_ping_count > 0
GROUP BY v.displacement_l, v.vehicle_class
HAVING count(*) >= 100
ORDER BY v.displacement_l;


-- ---------------------------------------------------------------------
-- Q10. Best and worst vehicles, ranked WITHIN their own class so a
-- hatchback is never scored against an SUV.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW q10_vehicle_efficiency_ranked AS
WITH per_vehicle AS (
    SELECT
        v.vehicle_id, v.vehicle_class, v.displacement_l,
        count(*)                                                AS trips,
        round(sum(t.distance_km))                               AS total_km,
        round(sum(t.distance_km) / nullif(sum(t.fuel_l), 0), 2) AS km_per_litre
    FROM fact_trip t
    JOIN dim_vehicle v USING (vehicle_id)
    WHERE v.powertrain_group = 'Petrol'
      AND t.distance_km > 1
      AND t.maf_ping_count > 0
    GROUP BY v.vehicle_id, v.vehicle_class, v.displacement_l
    HAVING count(*) >= 30 AND sum(t.fuel_l) > 0
),
ranked AS (
    SELECT *,
        rank() OVER (PARTITION BY vehicle_class ORDER BY km_per_litre DESC) AS rank_in_class,
        round(avg(km_per_litre) OVER (PARTITION BY vehicle_class), 2)       AS class_avg,
        round(100.0 * (km_per_litre - avg(km_per_litre) OVER (PARTITION BY vehicle_class))
              / avg(km_per_litre) OVER (PARTITION BY vehicle_class), 1)     AS pct_vs_class_avg
    FROM per_vehicle
)
SELECT * FROM ranked
WHERE rank_in_class <= 3 OR pct_vs_class_avg < -25
ORDER BY vehicle_class, rank_in_class;
