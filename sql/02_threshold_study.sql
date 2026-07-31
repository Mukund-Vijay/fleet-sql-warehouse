-- =====================================================================
-- 02_threshold_study.sql  -  choose the sessionization gap threshold
--                            with evidence instead of folklore
-- =====================================================================
-- Every sessionization tutorial picks "30 minutes" and moves on. That is a
-- guess borrowed from web analytics. This project measures it instead.
--
-- VED ships its own `Trip` labels, which gives us something rare: GROUND
-- TRUTH for a sessionization task. So we can score our derived boundaries
-- against the real ones and pick the threshold that actually wins.
--
-- Metric - boundary detection F1:
--   A "true boundary"      = a ping where VED's trip id changes.
--   A "predicted boundary" = a ping whose gap from the previous ping
--                            exceeds the threshold.
--   precision = of the breaks we called, how many were real?
--   recall    = of the real breaks, how many did we catch?
--   F1        = their harmonic mean. One number to rank thresholds by.
--
-- Why this is hard here (measured in 00_explore.py):
--   * smallest gap BETWEEN two real trips ..... 5.6 minutes
--   * largest gap INSIDE one real trip ........ 39 minutes
--   Those ranges overlap, so NO threshold can be perfect. The study finds
--   the best available trade-off and quantifies what it costs.
-- =====================================================================

CREATE OR REPLACE TABLE threshold_study AS
WITH seq AS (
    SELECT
        vehicle_id,
        ts,
        ved_trip_id,
        lag(ts)          OVER (PARTITION BY vehicle_id ORDER BY ts) AS prev_ts,
        lag(ved_trip_id) OVER (PARTITION BY vehicle_id ORDER BY ts) AS prev_trip
    FROM stg_ping
),
gaps AS (
    SELECT
        date_diff('second', prev_ts, ts)            AS gap_s,
        (ved_trip_id IS DISTINCT FROM prev_trip)    AS true_boundary
    FROM seq
    WHERE prev_ts IS NOT NULL
),
thresholds(threshold_min) AS (
    VALUES (1),(2),(3),(4),(5),(7),(10),(15),(20),(30),(45),(60)
),
scored AS (
    SELECT
        t.threshold_min,
        sum(CASE WHEN g.gap_s > t.threshold_min * 60 AND      g.true_boundary THEN 1 ELSE 0 END) AS tp,
        sum(CASE WHEN g.gap_s > t.threshold_min * 60 AND NOT  g.true_boundary THEN 1 ELSE 0 END) AS fp,
        sum(CASE WHEN g.gap_s <= t.threshold_min * 60 AND     g.true_boundary THEN 1 ELSE 0 END) AS fn
    FROM gaps g CROSS JOIN thresholds t
    GROUP BY t.threshold_min
)
SELECT
    threshold_min,
    tp, fp, fn,
    round(tp::DOUBLE / nullif(tp + fp, 0), 4) AS precision,
    round(tp::DOUBLE / nullif(tp + fn, 0), 4) AS recall,
    round(2.0 * tp / nullif(2 * tp + fp + fn, 0), 4) AS f1
FROM scored
ORDER BY threshold_min;


-- ---------------------------------------------------------------------
-- Supporting evidence: the two overlapping gap distributions.
-- This is the picture that explains WHY no threshold is perfect.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE gap_distribution AS
WITH seq AS (
    SELECT
        vehicle_id, ts, ved_trip_id,
        lag(ts)          OVER (PARTITION BY vehicle_id ORDER BY ts) AS prev_ts,
        lag(ved_trip_id) OVER (PARTITION BY vehicle_id ORDER BY ts) AS prev_trip
    FROM stg_ping
),
gaps AS (
    SELECT
        date_diff('second', prev_ts, ts) / 60.0 AS gap_min,
        CASE WHEN ved_trip_id IS DISTINCT FROM prev_trip
             THEN 'between_trips' ELSE 'within_trip' END AS gap_type
    FROM seq WHERE prev_ts IS NOT NULL
)
SELECT
    gap_type,
    count(*)                                    AS n,
    round(min(gap_min), 3)                      AS min_min,
    round(quantile_cont(gap_min, 0.50), 3)      AS p50,
    round(quantile_cont(gap_min, 0.90), 3)      AS p90,
    round(quantile_cont(gap_min, 0.99), 3)      AS p99,
    round(max(gap_min), 3)                      AS max_min
FROM gaps
GROUP BY gap_type;
