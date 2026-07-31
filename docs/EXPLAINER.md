# The Explainer

Everything in this project, explained from zero. Read top to bottom once; it is
written to be understood, not skimmed.

---

## Part 1 — What this project actually is

### The one-sentence version

> Take a firehose of raw vehicle sensor readings, clean it, reshape it into a
> structure that makes questions answerable, derive the facts that were only
> *implied* by the data, and answer real business questions with it.

### The raw material

A connected car sends a "ping" roughly every 0.6 seconds. Each ping is one row:

| vehicle | timestamp | lat | lon | speed | rpm | airflow |
|---|---|---|---|---|---|---|
| V156 | 09:00:00.0 | 42.27 | −83.69 | 0 | 780 | 2.1 |
| V156 | 09:00:00.6 | 42.27 | −83.69 | 22 | 1850 | 8.4 |
| V156 | 09:00:01.2 | 42.28 | −83.70 | 41 | 2285 | 22.1 |

22.4 million rows of that. **That is the entire dataset.** Dumb little
snapshots with no meaning attached.

### The gap between the data and the question

Nobody ever asks *"what was vehicle 156's RPM at 09:01:00?"*

They ask *"which vehicles waste the most fuel sitting still?"*

You cannot answer that from the table above. There is no "trip" column. No
"idling" column. No odometer. The fuel column exists but is **96.7% empty**.
Those concepts are not *in* the data — they are only **implied** by the pattern
of pings, and someone has to write the SQL that extracts them.

**That someone is you. That is the job. That is this project.**

### Why this matters for the interview

Most student SQL projects run `SELECT * FROM customers WHERE country = 'India'`
— filtering a clean table that someone else already prepared. Every concept was
handed to them.

This project *creates* the concepts. Trips didn't exist. Idling didn't exist.
Fuel consumption was unusable. You built all three.

---

## Part 2 — The pipeline, stage by stage

```
raw CSV (3 GB)
    ↓  01_ingest.py      reconstruct a real clock
Parquet (276 MB)
    ↓  01_staging.sql    clean, dedupe, count every rejection
stg_ping (22.4M rows)
    ↓  02_threshold_study.sql   choose the gap threshold with evidence
    ↓  03_sessionize.sql        gaps and islands → trips
32,824 trips
    ↓  04_dimensions.sql + 05_facts.sql   star schema
fact_trip · fact_vehicle_day · dim_vehicle · dim_date
    ↓  10–14_analysis_*.sql
25 answered business questions
```

---

### Stage 1 — The clock that wasn't there

**The problem.** VED stores time in two columns, and *neither is a timestamp*.

- `DayNum` = `1.586651` — fractional days since the study started. I checked
  whether it advances during a trip. **It doesn't.** It's frozen — the trip's
  start time, stamped identically onto every ping in that trip.
- `Timestamp(ms)` = `0, 200, 1100, 2100…` — milliseconds since **that trip**
  started. **Resets to 0 at every new trip.**

**Why this is dangerous.** Sort by `Timestamp(ms)` and all 32,824 trips
collapse on top of each other, every one starting at zero. Your data becomes
nonsense. **Nothing errors. Nothing warns you.** Every number downstream is
quietly wrong.

**The fix.**

```
ts = 2017-11-01 + (DayNum − 1) days + Timestamp(ms)
```

**How I knew it was right** — three independent checks:

1. All 22.4M reconstructed timestamps land inside the study window. Zero outside.
2. `DayNum` runs continuously across weekly file boundaries (8.00 → 8.01,
   14.97 → 15.01). A seam would have shown as a jump.
3. The reconstructed range (Nov 1 2017 → Nov 10 2018) matches the source paper.

> **Say this in the interview:** *"The dataset had no absolute timestamp. I
> reconstructed one from two relative fields and validated it three ways before
> building anything on top of it."*

---

### Stage 2 — Cleaning, with receipts

Standard rules: drop GPS at exactly (0,0) — the "null island", meaning the GPS
module had no fix; drop impossible speeds and RPMs; deduplicate on
`(vehicle, timestamp)`.

**What actually got removed: 101 duplicate rows out of 22,436,808.** Nothing
else. VED is a well-curated academic dataset.

**So why keep the cleaning code?** Because *"I checked and found nothing"* and
*"I didn't check"* produce identical-looking output, and only one of them is
trustworthy. The `qa_staging` table publishes the count for every rejection
rule, including the zeros.

> **Principle:** a pipeline that hides what it threw away cannot be trusted.

---

### Stage 3 — Choosing the threshold (the best part of the project)

**The task.** Group pings into trips. The rule: if enough time passed since the
vehicle's last ping, a new trip started. But **how much time?**

Every tutorial says 30 minutes. That number comes from *web analytics* — it's
about how long someone leaves a browser tab open. Nobody checks whether it fits
vehicles.

**What makes this checkable.** VED ships its own `Trip` labels. That gives
something rare: **ground truth for a sessionization task.** So the threshold
stops being a guess and becomes an experiment.

**The metric — boundary detection F1.**

- A **true boundary** = a ping where VED's trip id changes.
- A **predicted boundary** = a ping whose gap exceeds my threshold.
- **Precision** = of the breaks I called, how many were real?
- **Recall** = of the real breaks, how many did I catch?
- **F1** = their harmonic mean — one number to rank candidates by.

**The result** (12 thresholds tested):

| Threshold | Precision | Recall | F1 |
|---|---|---|---|
| 1 min | 0.9845 | 0.9999 | 0.9921 |
| **5 min** | 0.9901 | 0.9984 | **0.9942** |
| 15 min | 0.9957 | 0.9808 | 0.9882 |
| 30 min *(the default)* | 0.9981 | 0.9613 | 0.9794 |
| 60 min | 0.9997 | 0.9333 | 0.9654 |

**The 30-minute default would have merged 1,244 real trips into their
neighbours — 3.9% of the fleet's journeys, gone silently.**

**Read the shape of that table.** As the threshold rises, precision goes *up*
and recall goes *down*. That is the trade-off in physical form: a longer
threshold only calls a break when very sure (few false alarms — high precision)
but sleeps through short genuine breaks (misses real trips — low recall).

**Why no threshold can be perfect.** The shortest gap *between* two real trips
is under a minute. The longest gap *inside* one real trip is 124 minutes. Those
ranges **overlap**, so any single cutoff must get some cases wrong. The study
doesn't hide that — it finds the best available trade-off and prices it.

> **Say this in the interview:** *"I didn't pick 30 minutes because a blog said
> so. VED has ground-truth trip labels, so I scored 12 thresholds on boundary
> F1 and picked 5 minutes. The conventional default would have silently merged
> 3.9% of trips."*

---

### Stage 4 — Gaps and islands (the centrepiece pattern)

**The problem.** Raw pings are just timestamped rows. Grouping them into trips
means finding "islands" of activity separated by "gaps" of silence.

**Three moves:**

**Move 1 — `LAG`: look backwards one row.**

`LAG(ts)` gives you the *previous* ping's timestamp on the same row as the
current one. Subtract, and you have the gap. This is a **window function** — it
looks at other rows without collapsing them, which `GROUP BY` cannot do.

```sql
date_diff('second', lag(ts) OVER (PARTITION BY vehicle_id ORDER BY ts), ts) AS gap_s
```

- `PARTITION BY vehicle_id` — restart per vehicle, so V156's last ping is never
  compared against V007's.
- `ORDER BY ts` — "previous" only means something in time order.

**Move 2 — flag the breaks.**

```sql
CASE WHEN gap_s IS NULL OR gap_s > 5 * 60 THEN 1 ELSE 0 END AS is_new_session
```

`gap_s IS NULL` catches a vehicle's very first ping — no previous row, so by
definition a new trip. Miss this and the first trip of every vehicle is lost.

**Move 3 — the running sum *is* the trip id.**

```sql
sum(is_new_session) OVER (PARTITION BY vehicle_id ORDER BY ts
                          ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
```

A running total of a 0/1 flag **ticks up by exactly one at every break and
stays flat everywhere else** — which is precisely the definition of a group id.

Watch it happen:

```
timestamp     gap      flag    running sum  →  trip id
09:00:00      —          1          1              1
09:00:00.6   0.6s        0          1              1
09:00:01.2   0.6s        0          1              1
09:42:00     0.6s        0          1              1
14:20:00     278 min     1          2              2   ← new trip
14:20:00.6   0.6s        0          2              2
```

**That's the whole trick.** No loops, no procedural code. Three window functions
over 22.4 million rows in 28 seconds.

**`ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`** means "every row from the
start of this vehicle's history up to here" — a running total rather than a
grand total. Leave it off and you'd get the same number on every row.

#### The same pattern, twice more

Once you see it, you see it everywhere:

- **Idle events (Q14)** — group *consecutive pings sharing a state* (engine on
  + stationary) instead of consecutive pings separated by time. Flag the state
  *change*, running-sum it, aggregate.
- **Usage streaks (Q5)** — group consecutive calendar dates. The trick:
  `date − row_number()`. Consecutive dates all collapse to the **same anchor
  value**, so grouping by that anchor finds the runs.

  ```
  date        row_num    date − row_num
  Mar 01         1         Feb 28        ┐ same anchor
  Mar 02         2         Feb 28        ┘ = a 2-day streak
  Mar 09         3         Mar 06        ← different anchor, new streak
  ```

> **Say this in the interview:** *"Gaps and islands. I used it three times —
> for trips, idle events, and usage streaks. Once you can express 'group the
> consecutive things', a lot of time-series work becomes one query."*

---

### Stage 5 — The star schema

Two kinds of table:

- **Fact tables** = things that *happened*. `fact_trip` — one row per trip,
  32,824 rows. Numbers you add up.
- **Dimension tables** = things that *describe*. `dim_vehicle` (make, class,
  engine), `dim_date` (weekday, season). Things you filter and group by.

**Why bother?** Storing "2.0L 4-cylinder automatic SUV" on all 22.4 million ping
rows is wasteful and impossible to keep consistent. Store it **once** in
`dim_vehicle`; the fact table points at it; `JOIN` when needed.

It's called a *star* because the fact table sits in the middle with dimensions
around it.

#### The date spine — the bit beginners miss

`dim_date` has a row for **every calendar day**, whether anything happened or
not.

**Why that matters.** If a vehicle made no trips on Tuesday, there are **no
rows** for that Tuesday. Group by date and the day *doesn't exist*. So "average
trips per day" silently averages over active days only.

The numbers from this project:

- Naive (active days only): **1.37 trips/day**
- Correct (with the spine): **0.31 trips/day**

**A 4.4x overstatement, produced entirely by rows that were never there.**

The fix is a `LEFT JOIN` onto the spine so zero-days appear as explicit zeros.

> **Say this in the interview:** *"The data that isn't there is the data that
> gets you. Missing days don't show up as zeros — they don't show up at all.
> Without a date spine my utilisation number was 4.4x too high."*

#### The schema conflict

VED ships vehicle metadata in two Excel files whose columns disagree: the
ICE/HEV file calls the engine column `Vehicle Type`; the PHEV/EV file calls the
same concept `EngineType`. A naive `UNION` either fails or silently nulls one
out. `dim_vehicle` normalises both into `powertrain`. Small, boring, and exactly
the kind of thing that breaks real pipelines.

---

### Stage 6 — Deriving facts that were never recorded

**Distance** — there is no odometer. Computed **two independent ways**:

1. **Speed integration** — `Σ speed × Δt`
2. **GPS haversine** — great-circle distance between consecutive fixes

They share *no inputs*. They agree to a **median 0.7%**, 93.4% of trips within
5%. Two independent methods landing on the same answer is evidence; one method
is an assertion.

**Δt is capped at 10 seconds.** Gaps up to 124 minutes exist inside trips;
integrating 60 km/h across a two-hour hole would invent 120 phantom kilometres.
The cap makes distance **under-count rather than fabricate** — failing in the
safe direction.

**A precision trap I hit.** I first computed Δt with `date_diff('second', …)`.
But VED samples *faster than 1 Hz* — median interval **0.6 seconds**. Whole-second
arithmetic collapsed **39.5% of all intervals to zero**. Switched to milliseconds.
(The totals barely moved, because second-boundary counting averages out over
millions of rows — but per-ping values were wrong, and I could only know that
by measuring.)

**Idling** — no idle flag exists. Derived as `engine_rpm > 300 AND speed < 1`:
engine turning, wheels not. Pure waste — fuel burned to move nobody. Hybrids are
excluded because they legitimately shut the engine off at rest.

**Fuel** — the `Fuel Rate` column is **96.7% empty**. Unusable. But `MAF`
(mass air flow) is 81% populated, and an engine burns air and fuel in a
near-fixed ratio:

```
litres/sec = MAF (g/s) ÷ 14.7 (air-fuel ratio) ÷ 745 (g/L petrol density)
```

So the metric is **reconstructed** rather than abandoned. Recovered figures:
10.1 km/L petrol, 17.9 hybrid — right where real vehicles of this class sit.

**Where it's wrong:** 14.7:1 is the *stoichiometric* ratio, but engines run
*rich* under hard acceleration and cold start. So fuel is under-estimated
exactly when consumption is highest — meaning the cold-weather penalty is
probably **conservative**. Stated openly in `LIMITATIONS.md`.

---

## Part 3 — The findings

- **Usage is extremely concentrated.** Top quartile of vehicles: **63.6%** of
  all km. Bottom quartile: 2.0%.
- **Short trips dominate and cost more.** 36% of trips are under 3 km, running
  at **8.2 km/L** vs **13.6 km/L** for 8–20 km trips. Engines never reach
  operating temperature.
- **Cold costs ~12%.** Efficiency peaks at 10–20 °C (10.83 km/L), falls to
  9.56 below −10 °C.
- **Hybrids deliver.** 17.9 km/L vs 10.1 petrol; plug-in hybrids 33.1.
- **15.8% of engine time is idling.**

### Two findings that failed — report these too

- **Idling does not spike in winter.** Hypothesis: cold-start warm-up. Measured:
  Winter 23.5%, Spring 23.6%, Summer 23.4%, Autumn 23.5%. **Flat. Rejected.**
- **The efficiency/speed U-curve didn't appear.** Theory says efficiency should
  fall at motorway speed as drag rises with velocity squared. Observed: rises
  monotonically to 80–90 km/h. Likely because these are *trip-average* speeds
  and only 150 trips average above 90 km/h — the high-speed arm is barely
  sampled. **Stated as unresolved, not explained away.**

> Reporting a failed hypothesis is a *credibility signal*. Everyone's portfolio
> has findings that confirmed their guess. Almost nobody's has one that didn't.

### The limitation that constrains everything

The fleet logs **0.31 trips per vehicle-day**; real cars make 3–4. **VED's
loggers captured a sample of driving, not all of it.**

So "77% of vehicle-days unused" is really **"77% have no telematics coverage"**
— a data-collection finding, not a utilisation finding.

**What survives:** every *ratio*. km/L by powertrain, idle share, cold penalty,
short-trip penalty, usage concentration. Ratios compare like with like inside
the sample, so partial coverage cancels out. Every headline finding is a ratio
**for exactly this reason**.

> **If an interviewer catches this before you say it, you look careless. If you
> say it first, you look rigorous.** Say it first.

---

## Part 4 — The optimization study

Five standard optimizations, measured on the real warehouse:

| Optimization | Speedup |
|---|---|
| Pre-aggregated fact table vs raw pings | **27.0x** |
| `approx_count_distinct` vs exact | **8.3x** |
| Correlated subquery → window function | 1.2x |
| `SELECT *` → named columns | 1.0x |
| Index on a selective lookup | **0.8x — slower** |

**Three did nothing and one made it worse.** Why:

- **Projection pushdown & subquery de-correlation** — DuckDB's optimizer
  *already does both*. The advice is sound; the engine applied it for me.
  (Both matter enormously in engines that lack them — older MySQL, ORM-generated
  SQL.)
- **The index lost** because `fact_trip` is only 33k rows. A columnar scan with
  zone maps is already sub-millisecond; the index adds lookup indirection on
  top, plus permanent build and memory cost.
- **The two winners changed *what data the query runs against***, not how it
  was written.

> **Say this in the interview:** *"I measured five standard optimizations and
> three did nothing — the optimizer already handled them. The index actually
> made it slower. The wins came from the data model, not query syntax. On a
> modern analytical engine, micro-optimization is mostly obsolete."*

That last case is also the measured argument for the whole project: answering
"km per vehicle" from `fact_trip` is **27x faster** than re-deriving it from
22.4M raw pings, every single time.

---

## Part 5 — Interview questions, with answers

**"Walk me through this project."**
> 22 million raw sensor pings from 384 vehicles over a year. There's no trip
> column, no odometer, no idle flag, and the fuel column is 97% empty — so
> everything interesting has to be derived. I reconstructed an absolute clock
> from two relative fields, used gaps-and-islands to derive 32,824 trips,
> validated that against the dataset's own labels at F1 0.994, built a star
> schema, and answered 25 fleet questions. Pure SQL on DuckDB.

**"Why 5 minutes and not 30?"**
> Because I measured it. VED ships ground-truth trip labels, so I scored 12
> thresholds on boundary-detection F1. 5 minutes won at 0.9942; the conventional
> 30-minute default scored 0.9794 and would have silently merged 1,244 real
> trips — 3.9% of the fleet's journeys.

**"Explain gaps and islands."**
> `LAG` to get the gap from the previous row, a 0/1 flag when the gap exceeds
> the threshold, then a running `SUM` of that flag. The running total ticks up
> by one at every break and stays flat otherwise — so it *is* the group id.
> Three window functions, no procedural code.

**"How do you know your distance numbers are right?"**
> I computed distance two independent ways — integrating speed over time, and
> haversine over GPS. They share no inputs and agree to a median 0.7%, with 93%
> of trips within 5%. That's evidence. What it doesn't rule out is a shared
> upstream error, like missing pings, which would make both agree and both be
> wrong.

**"What's the weakest part of this project?"**
> The dataset is a sample of driving, not a complete record — 0.31 logged trips
> per vehicle-day where a real car makes 3–4. So every absolute total is
> "observed", never "actual", and my utilisation number is really a
> data-coverage number. That's why every headline finding is a ratio: ratios
> compare like with like inside the sample, so partial coverage cancels out.

**"Why DuckDB and not Postgres or Spark?"**
> 22 million rows fits comfortably on one machine, so Spark would be cluster
> overhead for no benefit. DuckDB is columnar and embedded — no server, and the
> whole warehouse is one file, so the project is reproducible by anyone who
> clones it. If this were 22 *billion* rows or a streaming feed, that answer
> changes.

**"Did anything not work?"**
> Two things. I expected idling to spike in winter from cold-start warm-up —
> it's completely flat across all four seasons, so I rejected it. And I expected
> a U-curve for efficiency versus speed; efficiency just rises monotonically.
> The likely reason is that only 150 trips average above 90 km/h, so the
> high-speed arm is barely sampled — but I couldn't confirm that, so I wrote it
> up as unresolved.

**"What would you do next?"**
> Two things. This data has no maintenance or cost records, so I'd want a source
> with work orders to model cost-per-km over vehicle life — the retirement
> decision is where the money actually is. And the sessionization threshold is
> currently one global constant; gap behaviour almost certainly differs by
> vehicle and by logger firmware, so I'd fit it per-vehicle and check whether
> F1 improves beyond 0.994.

---

## Part 6 — The 60-second version

> I built a SQL warehouse over 22 million connected-car sensor pings — 384
> vehicles, one year, real OBD-II data.
>
> The interesting part is that nothing useful was actually in the data. No trip
> column, no odometer, no idle flag, and the fuel column was 97% empty. Even
> the timestamp wasn't real — time was stored in two relative fields that I had
> to reconstruct into an absolute clock.
>
> So I derived it all in SQL. Gaps-and-islands to turn pings into 32,824 trips,
> and because the dataset ships its own trip labels I could *validate* that —
> I scored 12 candidate thresholds and hit F1 0.994. The usual 30-minute default
> would have silently merged 4% of trips.
>
> Then a star schema, and 25 business questions on top. Best finding: 36% of
> trips are under 3 km and they run at 8 km/L versus 13.6 for longer ones —
> engines never warm up. Biggest catch: the loggers only captured a sample of
> driving, so I can't report absolute utilisation at all, only ratios. That's
> written up in the limitations doc.

---

## Appendix — SQL concepts used

| Concept | What it does | Where |
|---|---|---|
| **Window function** | Looks at other rows without collapsing them | everywhere |
| `LAG` / `LEAD` | Previous / next row's value | gaps, Δt, acceleration |
| `PARTITION BY` | Restart the window per group | every window function |
| **Running sum** | `SUM() OVER (… ROWS UNBOUNDED PRECEDING)` | session ids |
| **Gaps and islands** | Group consecutive things | trips, idle runs, streaks |
| **CTE** (`WITH`) | Name a step so the query reads top-to-bottom | every file |
| `NTILE` | Split rows into N equal buckets | usage quartiles (Q2) |
| `RANK` + partition | Rank within a group | efficiency by class (Q10) |
| **Date spine** | A row per calendar day | `dim_date`, Q1 |
| `LEFT JOIN` | Keep rows with no match — makes zeros visible | `fact_vehicle_day` |
| **Star schema** | Facts in the middle, dimensions around | the warehouse |
| `TRY_CAST` | Cast, or NULL instead of exploding | staging |
| `nullif` | Guard against divide-by-zero | every ratio |
| `approx_count_distinct` | HyperLogLog — fixed memory, ~2% error | optimization study |
