# D1: RideLoop requirements

RideLoop runs on-demand rides by **scooter** (one passenger, moped taxi) and **car** in **Barcelona** (EUR, `Europe/Madrid`) and **Singapore** (SGD, `Asia/Singapore`). A rider requests a ride, nearby drivers see it, and **one** driver accepts. The trip has a route, a price in local currency and a rating.

## 1. Users and what they do

| User | Actions |
|---|---|
| **Rider** | Sign up; request a ride (pickup, dropoff, scooter or car); cancel; watch the driver approach; pay; rate the driver 1–5 after the trip; see trip history |
| **Driver** | Go online or offline; send GPS every **5 s** while online; see and accept requests; start the trip at pickup; complete it; cancel (no-show, vehicle problem) |
| **City ops** | Pickup times per district, peak hours, low-rated drivers, cancellation reasons |
| **Finance** | Trips and revenue per city per day, in local currency and EUR |
| **System** | Expires requests nobody accepts (2 min); cancels on payment failure or when a driver goes offline |

## 2. Data we must store

- **Reference:** cities (currency, timezone), districts, currencies, daily FX rates to EUR, cancellation reasons (who cancels).
- **People:** riders, drivers (city, status, licence), vehicles (type, plate, seats).
- **Events:**
  - ride requests: pickup and dropoff, district, type, status, times;
  - trips: driver, vehicle, status, accept / pickup / complete / cancel times, distance, fare, route;
  - ratings.
- **Locations:** the latest position of every online driver (one row per driver, overwritten by each ping), and the downsampled route of each trip. Older pings are not kept.

## 3. The 8 questions

| # | Question | Exact definition |
|---|---|---|
| Q1 | Nearest available drivers to a point | Online, available, position ≤ 60 s old; 10 closest by great-circle distance |
| Q2 | A rider's trip history | All requests and trips of one rider, newest first, with driver, fare, status, rating |
| Q3 | Trips and revenue per city per day, local currency and EUR | Completed trips; day = local date of `completed_at`; EUR via that day's FX rate |
| Q4 | Average pickup time per district | `picked_up_at − accepted_at` over completed trips, by pickup district |
| Q5 | Drivers with rating < 4.2 and > 50 trips | Average score < 4.2 **and** > 50 completed trips |
| Q6 | Peak hours per city in local time | Number of requests per local hour of day, per city |
| Q7 | Cancelled-trip rate by reason | Cancelled trips with that reason ÷ all accepted trips, per city. Only cancellations **after acceptance** have a trip and a reason; a request cancelled while still open is `ride_requests.status = 'cancelled'` without a reason |
| Q8 | Repeat riders per month | Riders with ≥ 2 completed trips in the same local calendar month |

## 4. Non-functional requirements

| Area | Number | Consequence |
|---|---|---|
| Fleet | 4,000 registered drivers; **2,000 online at peak** | |
| Riders | 200,000 registered; 40,000 active per month | |
| Ride requests | **30,000 / day** (BCN 12k, SG 18k); peak hour ≈ 3× average ≈ **1 request/s** | Accept path must be fast and safe |
| Trips | ~24,000 / day (80% of requests); ~10% of trips cancelled | `trips` grows ~8.8M rows/year |
| Location pings | 2,000 × 1 / 5 s = **400 writes/s**, **34.6M / day**, ~3.5 GB/day if stored raw | Only the **latest** position per driver is kept. Raw history would be 12.6B rows/year (~5 TB). D5 ADR-1: one UNLOGGED row per driver. |
| Concurrent trips | ~400 on average, **~1,200 at peak** | |
| Reads | Nearest-driver search ~5/s; rider app polls driver position every 5 s → **~240 reads/s** at peak; trip history ~50/s | Indexes on Q1 and Q2 (D3) |
| Latency | Nearest drivers < 50 ms; accept < 100 ms; trip history < 100 ms | |
| Freshness | Live position ≤ **5 s** (a driver silent > 60 s is not matched); reports (Q3–Q8) ≤ 1 h | Analytics can read a replica or a nightly copy |
| Retention | Trips, fares, ratings **5 years** (accounting); routes 1 year; off-trip GPS pings **not kept** | Privacy and size (D5) |
| Availability | Accept and trip path 99.9%; losing live positions for ≤ 5 s is acceptable | The location table can be ephemeral (UNLOGGED) |
| **Downtime budget (database)** | **99.9%/month = max 43 min down per month**. **RTO ≤ 2 min** per incident (automatic failover to a standby). **Max tolerable single outage: 10 min.** | Managed Postgres with a hot standby. Cost of downtime: peak ≈ 60 requests/min × 80% × €14 ≈ **€670/min**; average ≈ 21 requests/min ≈ **€235/min** |
| **Data loss budget (RPO)** | Trips, fares, ratings: **0** committed transactions. Driver positions: ≤ 5 s | Synchronous standby for the main tables; UNLOGGED for positions |

### Must never happen
1. **One request accepted by two drivers.** Three drivers can press Accept in the same instant (D4).
2. A driver holding two active trips at once.
3. A trip moving backwards in its lifecycle (e.g. completed → in progress), or completed without a fare.
4. A rating outside 1–5, a rating for a trip that is not completed, or two ratings for one trip.
5. Revenue counted on the wrong day (UTC midnight instead of local midnight) or converted with the wrong day's rate.

### Seed scale
The seed data is a scaled-down copy of these numbers:
- 6 months of data;
- ~150k requests and ~120k trips;
- 400 drivers and 5k riders.

It keeps the same shapes: city split, peak hours, cancellation mix and skewed driver quality.
