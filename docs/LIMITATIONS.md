# Limitations

What the numbers in this project can and cannot support. Written because a
result without its caveats is worth less than no result.

---

## 1. The dataset is a SAMPLE of driving, not a complete record

**This is the most important limitation on the page.**

The fleet averages **0.31 recorded trips per vehicle-day**. A typical personal
car makes 3–4 trips a day. Across 384 vehicles and a full year, VED contains
4,751 engine-hours — roughly **12 hours per vehicle per year**, where real
personal cars run 200–400.

VED's OBD-II loggers therefore captured a *subset* of each vehicle's driving,
not all of it.

**What breaks because of this:**

- **Q1 (77% of vehicle-days unused) does not measure utilisation.** It measures
  days with no *logged* trip. "Unused" and "unlogged" are not separable in this
  data. The query is correct and would measure utilisation on a real always-on
  fleet feed — which is why it stays — but the number must not be quoted as a
  utilisation finding.
- **Q15's fuel-saving figure (~$258/yr across 220 vehicles) is a lower bound**
  on observed driving only, not an annual fleet saving. Scaling it up would
  require an assumption about logger coverage that this data cannot support.
- **Any absolute total** — total km, total fuel, total idle hours — is "total
  *observed*", never "total actual".

**What survives:** every **ratio** and **comparison**. km/L by powertrain,
idle share of engine-on time, cold-weather penalty, short-trip penalty, usage
concentration. These compare like with like inside the sample, so partial
coverage cancels out. All the headline findings in the README are ratios for
exactly this reason.

---

## 2. Fuel is reconstructed, not measured

The `Fuel Rate` column is 96.7% NULL, so consumption is derived from mass air
flow:

```
litres/sec = MAF (g/s) ÷ 14.7 ÷ 745
```

**Where this is wrong:**

- **14.7:1 is the stoichiometric ratio.** Engines deliberately run *rich*
  (more fuel per unit air) under hard acceleration and during cold start, so
  fuel is **under-estimated** exactly when consumption is highest. The
  cold-weather penalty in Q7 is therefore probably a *conservative* estimate.
- **745 g/L is a nominal petrol density.** Real density varies with blend and
  temperature by a few percent.
- **MAF covers 81% of pings and 299 of 384 vehicles.** Trips with no MAF data
  are excluded from fuel analysis rather than counted as zero — an EV burning
  0 L is real, a petrol car with a dead sensor reading 0 L is a lie that would
  drag the fleet average down.

**Confidence check:** the recovered figures land at 10.1 km/L (petrol) and
17.9 (hybrid), which is where vehicles of this class and era actually sit.
The method is validated by plausibility, not by a reference measurement — no
ground-truth fuel data exists in VED to check against.

---

## 3. Distance is estimated twice, and both estimates are imperfect

- **Speed integration** assumes speed is constant between pings. At ~0.6s
  sampling this is a small error, but it is not zero.
- **Δt is capped at 10 seconds.** Gaps up to 124 minutes exist inside a single
  trip; integrating 60 km/h across a two-hour hole would invent 120 phantom
  kilometres. The cap means distance is **under-counted** rather than
  fabricated — a deliberate choice to fail in the safe direction.
- **GPS haversine** is sensitive to positional jitter and cuts corners on
  curved roads, biasing *downward* on winding routes.

The two methods agree to a median 0.7% with 93.4% of trips within 5%. That is
strong evidence neither is badly broken. It is **not** proof either is exact —
two methods sharing a common upstream error (e.g. missing pings) would agree
while both being wrong.

---

## 4. Idling is inferred from two conditions

`engine_rpm > 300 AND speed < 1 km/h`. There is no ignition flag in VED.

- **Hybrids are excluded** from idle rankings — they legitimately shut the
  engine off at rest, so scoring them against petrol cars is meaningless.
- **RPM is missing for 2.2% of pings** and for 3 vehicles entirely; those
  contribute no idle time and are therefore under-counted.
- **Stop-start systems** on newer petrol cars will read as low idle for reasons
  that have nothing to do with driver behaviour.

---

## 5. Sessionization is 99.4% right, which means it is 0.6% wrong

At the chosen 5-minute threshold, against VED's own labels:

- 32,775 sessions map to exactly one real trip
- **49 sessions merged** two or more real trips together
- **316 real trips were split** across multiple sessions

These errors propagate into every per-trip statistic. A split trip inflates the
trip count and deflates average trip distance. The effect is small at this
error rate but it is not nil, and `avg_trip_km = 5.12` carries it.

No threshold can do better here, because the gap distributions genuinely
overlap — see Q24 and the threshold study.

---

## 6. Findings that did NOT replicate

Reported because negative results are results:

- **Idling does not spike in winter.** The hypothesis was cold-start warm-up
  behaviour. Measured idle share: Winter 23.5%, Spring 23.6%, Summer 23.4%,
  Autumn 23.5%. Flat. Rejected.
- **The efficiency/speed U-curve did not appear.** Theory predicts efficiency
  falling at motorway speed as aerodynamic drag rises with velocity squared.
  Observed efficiency rises monotonically to the 80–90 km/h band. The likely
  reason is that these are *trip-average* speeds, and only 150 trips average
  above 90 km/h — the high-speed arm of the curve is barely sampled rather
  than absent. Stated as unresolved, not explained away.

---

## 7. Scope

- **384 personal vehicles in one American college town, 2017–18.** Not a
  commercial fleet, not multi-depot, not recent, not Indian road conditions.
  Driving patterns, fuel prices and duty cycles all differ.
- **Fuel priced at USD 0.75/L** (US regular petrol, 2018 average), chosen to
  match where and when the data was collected. Every currency figure scales
  linearly with this constant, which is why it is named rather than inlined.
- **No maintenance, cost, or fault data exists in VED**, so no failure
  prediction or total-cost-of-ownership analysis is possible from this source.
