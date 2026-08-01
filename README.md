# Fleet Telematics SQL Warehouse

Turning 22.4 million raw vehicle sensor pings into answerable business questions — in pure SQL.

**Data:** [Vehicle Energy Dataset (VED)](https://github.com/gsoh/VED) — 384 real vehicles, Ann Arbor MI, Nov 2017 – Nov 2018, logged over OBD-II.
**Engine:** DuckDB. **Code:** SQL (Python only to load two Excel files and run the scripts).

---

## The problem

A connected vehicle emits a sensor reading roughly every 0.6 seconds: timestamp, GPS, speed, RPM, airflow. That is all. There is **no trip column, no odometer, no idle flag, and no usable fuel reading.**

But nobody asks *"what was vehicle 156's RPM at 09:01:00?"* They ask:

- Which vehicles waste the most fuel sitting still?
- What does cold weather actually cost us?
- Is the fleet being used, or is half of it parked?

None of those can be answered from the raw table. Every one of them has to be **derived**. That is what this project is.

---

## Headline results

| | |
|---|---|
| Raw pings processed | **22,436,707** |
| Trips derived (none were labelled) | **32,824** |
| Distance reconstructed | **168,102 km** |
| Sessionization accuracy vs ground truth | **F1 = 0.9942** |
| Engine time spent idling | **15.8%** |
| Fuel efficiency, petrol fleet | **10.1 km/L** |

**Fleet findings:**
- **Usage is extremely concentrated.** The top quartile of vehicles drives **63.6%** of all kilometres; the bottom quartile drives 2.0%.
- **Short trips dominate and they are expensive.** 36% of trips are under 3 km, and they run at **8.2 km/L** versus **13.6 km/L** for 8–20 km trips — engines never reach operating temperature.
- **Cold weather costs ~12%.** Efficiency peaks at 10–20 °C (10.83 km/L) and falls to 9.56 km/L below −10 °C.
- **Hybrids deliver.** 17.9 km/L versus 10.1 for petrol; plug-in hybrids 33.1 km/L.
- **Idling does *not* spike in winter.** Tested and rejected — idle share is flat at 23.4–23.6% across all four seasons. A negative result, reported as one.

Full output: [`docs/FINDINGS.md`](docs/FINDINGS.md) · Honest caveats: [`docs/LIMITATIONS.md`](docs/LIMITATIONS.md)

---

## The three things worth reading

### 1. The dataset has no clock

VED stores time in two columns and **neither one is a timestamp**:

- `DayNum` — fractional days since the study began, but **frozen for the whole trip**. It is the trip's start time stamped onto every ping.
- `Timestamp(ms)` — milliseconds since *that trip* started. **Resets to 0 at every trip.**

Sort by `Timestamp(ms)` and all 32,824 trips pile up on top of each other, all starting at zero. Nothing warns you. The reconstruction:

```
ts = 2017-11-01 + (DayNum − 1) days + Timestamp(ms)
```

Validated three ways before anything was built on it: all 22.4M rows land inside the study window, `DayNum` runs continuously across weekly file seams (8.00 → 8.01, no jumps), and the reconstructed range matches the source paper.

### 2. The sessionization threshold was measured, not guessed

Every tutorial picks 30 minutes. VED ships its own `Trip` labels, which gives something rare — **ground truth for a sessionization task** — so the threshold became an experiment. Twelve candidates scored on boundary-detection F1 ([`sql/02_threshold_study.sql`](sql/02_threshold_study.sql)):

| Threshold | Precision | Recall | F1 |
|---|---|---|---|
| **5 min** | 0.9901 | 0.9984 | **0.9942** |
| 15 min | 0.9957 | 0.9808 | 0.9882 |
| 30 min *(the usual default)* | 0.9981 | 0.9613 | 0.9794 |

**The conventional 30-minute default would have silently merged 1,244 real trips into their neighbours — 3.9% of the fleet's journeys, gone without an error message.**

No threshold can be perfect here: the shortest gap *between* two real trips is under a minute, while the longest gap *inside* one real trip is 124 minutes. Those ranges overlap. The study finds the best available trade-off and quantifies what it costs.

Result: 32,824 sessions derived, **99.85%** containing exactly one real trip.

### 3. Two independent methods, cross-checked

Distance is computed twice, from inputs that share nothing:

- **Speed integration** — `Σ speed × Δt`
- **GPS haversine** — great-circle distance between consecutive fixes

They agree to a **median 0.7%**, with **93.4%** of trips within 5%. Two independent methods landing on the same answer is evidence; one method is an assertion.

Same principle for fuel. The `Fuel Rate` column is **96.7% empty** — unusable. But `MAF` (mass air flow) is 81% populated, and an engine burns air and fuel in a near-fixed ratio, so consumption is reconstructed from airflow:

```
litres/sec = MAF (g/s) ÷ 14.7 (air-fuel ratio) ÷ 745 (g/L petrol density)
```

The recovered figures land at 10.1 km/L for petrol and 17.9 for hybrids — exactly where real vehicles of this mix sit.

---

## Gaps and islands, applied three times

The core SQL pattern of the project, reused on three different problems:

| Applied to | Groups by | Finds |
|---|---|---|
| Pings → trips | time gaps > 5 min | journeys |
| Engine-on + stationary runs | state changes | idle events |
| Calendar dates | date − row_number | usage streaks |

The pattern in three moves — `LAG` to find the gap, a flag for each break, a running `SUM` to turn flags into a group id:

```sql
SELECT *,
    sum(is_new_session) OVER (
        PARTITION BY vehicle_id ORDER BY ts
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS session_seq
FROM (
    SELECT *, CASE WHEN gap_s IS NULL OR gap_s > 5 * 60 THEN 1 ELSE 0 END AS is_new_session
    FROM (
        SELECT *, date_diff('second',
                   lag(ts) OVER (PARTITION BY vehicle_id ORDER BY ts), ts) AS gap_s
        FROM stg_ping
    )
)
```

Three window functions, no procedural code, 22.4M rows in 28 seconds.

---

## Optimization study: mostly negative results

Five standard optimizations, measured on the real warehouse ([`docs/OPTIMIZATION.md`](docs/OPTIMIZATION.md)):

| Optimization | Speedup |
|---|---|
| Pre-aggregated fact table vs raw pings | **27.0x** |
| `approx_count_distinct` vs exact | **8.3x** |
| Correlated subquery → window function | 1.2x |
| `SELECT *` → named columns | 1.0x |
| Index on a selective lookup | **0.8x — slower** |

**Three of five did nothing, and the index made it worse.** DuckDB's optimizer already performs projection pushdown and subquery de-correlation, and a 33k-row columnar scan beats index indirection.

The two real wins changed *what data the query runs against*, not how it was written. On a modern analytical engine, query micro-optimization is largely obsolete; **data-model decisions are where the wins live** — which is the measured 27x case for building this warehouse at all.

---

## Running it

```bash
pip install duckdb pandas openpyxl py7zr tabulate
```

Download the two `VED_DynamicData_Part*.7z` files and both static `.xlsx` files from [gsoh/VED](https://github.com/gsoh/VED/tree/master/Data) into `data/raw/`, extract the archives to `data/raw/csv/`, then:

```bash
python notebooks/01_ingest.py   # 54 CSVs -> validated Parquet   (~2 min)
python build.py                 # staging -> star schema         (~90 s)
python analyze.py               # 25 business queries -> FINDINGS.md
python optimize.py              # timed optimization study
```

## Layout

```
sql/
  01_staging.sql             cleaning, with every rejection counted
  02_threshold_study.sql     choosing 5 min with evidence
  03_sessionize.sql          gaps and islands -> trips
  04_dimensions.sql          dim_vehicle (schema conflict fixed), dim_date spine
  05_facts.sql               fact_trip, fact_vehicle_day
  10-14_analysis_*.sql       the 25 business questions
docs/
  FINDINGS.md                generated results
  OPTIMIZATION.md            generated timings
  LIMITATIONS.md             what these numbers cannot support
  EXPLAINER.md               full walkthrough of every decision
```

## Star schema

```
                  dim_date                dim_vehicle
                (395 days)                (384 vehicles)
                     |                          |
                     +----- fact_trip ----------+
                     |     (32,824)             |
                     +-- fact_vehicle_day ------+
                          (104,325)
```

`fact_vehicle_day` is built on a **date spine** — a row for every vehicle-day in each vehicle's observation window, so days with no activity exist as explicit zeros instead of vanishing from a `GROUP BY`. Without it, "average trips per day" reads 1.37 instead of 0.31: a **4.4x overstatement** produced entirely by rows that were never there.

---

## Companion project

[**fleet-retirement-model**](https://github.com/Mukund-Vijay/fleet-retirement-model) — an optimal vehicle-replacement model built on 24 years of real municipal fleet accounting (818,903 vehicle-months). This project derives *operational* facts from raw sensor data; that one models *financial* decisions from cost data. Together they cover both halves of a connected-fleet analytics stack.
