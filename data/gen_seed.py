#!/usr/bin/env python3
"""
D3 seed generator for RideLoop. Deterministic (fixed random seed).

    python3 data/gen_seed.py            # writes data/seed.sql
    psql -v ON_ERROR_STOP=1 -d rideloop -f data/seed.sql

Loads on top of schema/schema.sql (which already holds currencies, cities and
cancel_reasons). Shapes that the 8 questions depend on:
  * 6 months of data, 15 Jun - 14 Dec 2026, Barcelona 40% / Singapore 60%
  * local-time demand peaks (morning and evening rush, BCN weekend nights)
  * pickup time depends on the district (central fast, outskirts slow)  -> Q4
  * ~10% "weak" drivers rated around 3.9, some of them new with < 50 trips -> Q5
  * weighted cancellation reasons, rider-heavy                            -> Q7
  * Pareto-like rider activity, so some riders ride often                 -> Q8
  * daily SGD->EUR rates as a random walk around 0.69                     -> Q3
Volumes are a scaled-down copy of D1 (see D1 "Seed scale").
"""
import json
import math
import random
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

random.seed(20261218)

START = date(2026, 6, 15)
END = date(2026, 12, 14)                 # inclusive; "now" for the seed is 14 Dec evening
NOW = datetime(2026, 12, 14, 20, 0, tzinfo=timezone.utc)
N_RIDERS = 5000
N_REQUESTS_PER_DAY = {1: 330, 2: 500}     # city_id -> average requests per day (~150k total)

CITIES = {
    1: dict(name="Barcelona", tz=ZoneInfo("Europe/Madrid"), cur="EUR", drivers=160,
            scooter_share=0.45, base=2.50, per_km=1.10, per_min=0.30, min_fare=5.00, phone="+34"),
    2: dict(name="Singapore", tz=ZoneInfo("Asia/Singapore"), cur="SGD", drivers=240,
            scooter_share=0.20, base=3.50, per_km=0.80, per_min=0.25, min_fare=6.00, phone="+65"),
}

# (name, lat, lng, mean pickup minutes) -- central districts are faster
DISTRICTS = {
    1: [("Ciutat Vella", 41.3826, 2.1769, 4.0), ("Eixample", 41.3888, 2.1590, 3.5),
        ("Sants-Montjuic", 41.3727, 2.1495, 5.0), ("Les Corts", 41.3850, 2.1320, 5.5),
        ("Sarria-Sant Gervasi", 41.4010, 2.1360, 6.5), ("Gracia", 41.4036, 2.1569, 4.5),
        ("Horta-Guinardo", 41.4183, 2.1650, 7.5), ("Nou Barris", 41.4410, 2.1770, 9.0),
        ("Sant Andreu", 41.4350, 2.1890, 8.0), ("Sant Marti", 41.4106, 2.2022, 5.5)],
    2: [("Downtown Core", 1.2789, 103.8536, 4.0), ("Orchard", 1.3048, 103.8318, 4.5),
        ("Rochor", 1.3006, 103.8559, 5.0), ("Queenstown", 1.2942, 103.7861, 7.0),
        ("Bedok", 1.3236, 103.9273, 8.5), ("Tampines", 1.3496, 103.9568, 9.5),
        ("Ang Mo Kio", 1.3691, 103.8454, 8.0), ("Jurong East", 1.3329, 103.7436, 10.0),
        ("Woodlands", 1.4382, 103.7890, 12.0), ("Punggol", 1.3984, 103.9072, 11.0)],
}

# share of requests per local hour 0..23 (rush hours, quiet nights)
HOUR_WEIGHTS = [1.5, 1, .6, .4, .4, .8, 2, 5, 8, 6, 4, 4, 5, 5, 4, 4, 5, 7, 9, 8, 6, 5, 4, 3]
BCN_WEEKEND_NIGHT = {0: 4, 1: 4, 2: 3, 3: 2, 23: 5}   # extra weight Fri/Sat night in Barcelona

# post-accept cancellations: (code, weight)
CANCEL_REASONS = [("rider_changed_mind", 30), ("rider_wait_too_long", 25), ("rider_no_show", 15),
                  ("driver_vehicle_issue", 8), ("driver_unsafe_area", 4),
                  ("system_payment_fail", 10), ("system_driver_offline", 8)]

FIRST = ["Ana", "Marc", "Laura", "Jordi", "Marta", "Pau", "Nuria", "David", "Wei", "Mei", "Arjun",
         "Siti", "Daniel", "Hui Min", "Ravi", "Nur", "Jun", "Clara", "Pol", "Aisha", "Kai", "Lucia"]
LAST = ["Garcia", "Puig", "Soler", "Vidal", "Ferrer", "Tan", "Lim", "Ng", "Lee", "Wong", "Kumar",
        "Rahman", "Chen", "Martinez", "Serra", "Ong", "Goh", "Lopez", "Rossi", "Singh"]


def haversine_km(lat1, lng1, lat2, lng2):
    r = 6371.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp, dl = p2 - p1, math.radians(lng2 - lng1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(math.sqrt(a))


def jitter(lat, lng, km):
    """random point within ~km of (lat, lng)"""
    d = km * math.sqrt(random.random())
    t = random.random() * 2 * math.pi
    return (lat + d / 111.0 * math.sin(t),
            lng + d / (111.0 * math.cos(math.radians(lat))) * math.cos(t))


def ts(dt):
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M:%S+00")


def copy_value(v):
    if v is None:
        return r"\N"
    s = str(v)
    return s.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n")


class Table:
    def __init__(self, name, cols):
        self.name, self.cols, self.rows = name, cols, []

    def add(self, *vals):
        self.rows.append(vals)
        return len(self.rows)            # 1-based id, matches identity order

    def sql(self):
        out = [f"COPY {self.name} ({', '.join(self.cols)}) FROM stdin;"]
        out += ["\t".join(copy_value(v) for v in r) for r in self.rows]
        out.append("\\.\n")
        return "\n".join(out)


def main():
    districts = Table("districts", ["district_id", "city_id", "name", "center_lat", "center_lng"])
    dist_info = {}                                   # district_id -> (city, lat, lng, pickup_min)
    for city, lst in DISTRICTS.items():
        for name, lat, lng, pk in lst:
            did = districts.add(len(districts.rows) + 1, city, name, lat, lng)
            dist_info[did] = (city, lat, lng, pk)
    city_districts = {c: [d for d, v in dist_info.items() if v[0] == c] for c in CITIES}
    # central districts get more demand
    dist_weight = {d: 1.0 / v[3] for d, v in dist_info.items()}

    fx = Table("fx_rates", ["rate_date", "currency", "eur_per_unit"])
    rate, day = 0.690, START
    fx_by_day = {}
    while day <= END + timedelta(days=1):          # +1: SG trips finishing after local midnight on the last day
        rate = min(0.72, max(0.66, rate + random.gauss(0, 0.0025)))
        fx.add(day.isoformat(), "SGD", f"{rate:.6f}")
        fx.add(day.isoformat(), "EUR", "1.000000")
        fx_by_day[day] = rate
        day += timedelta(days=1)

    # riders: Pareto-like activity weight
    riders = Table("riders", ["rider_id", "full_name", "email", "phone", "home_city_id", "created_at"])
    rider_city, rider_weight = {}, {}
    for i in range(1, N_RIDERS + 1):
        city = 1 if random.random() < 0.4 else 2
        created = datetime.combine(START, datetime.min.time(), timezone.utc) - timedelta(days=random.randint(0, 700))
        riders.add(i, f"{random.choice(FIRST)} {random.choice(LAST)}", f"rider{i}@example.com",
                   f"{CITIES[city]['phone']}6{i:08d}", city, ts(created))
        rider_city[i] = city
        rider_weight[i] = min(random.paretovariate(1.3), 12.0)   # capped: heavy riders ~1-2 trips/day, not 15
    city_riders = {c: [r for r in rider_city if rider_city[r] == c] for c in CITIES}
    city_rider_w = {c: [rider_weight[r] for r in city_riders[c]] for c in CITIES}

    # drivers + vehicles
    drivers = Table("drivers", ["driver_id", "full_name", "email", "phone", "license_no", "city_id", "status", "created_at"])
    vehicles = Table("vehicles", ["vehicle_id", "driver_id", "vehicle_type", "plate", "model", "seats"])
    drv = {}                                     # driver_id -> dict
    for city, c in CITIES.items():
        for _ in range(c["drivers"]):
            did = len(drivers.rows) + 1
            weak = random.random() < 0.10
            new = random.random() < 0.08          # joined recently -> few trips
            created = (datetime.combine(END, datetime.min.time(), timezone.utc) - timedelta(days=random.randint(5, 25))
                       if new else datetime.combine(START, datetime.min.time(), timezone.utc) - timedelta(days=random.randint(30, 900)))
            status = "suspended" if (weak and random.random() < 0.15) else "active"
            drivers.add(did, f"{random.choice(FIRST)} {random.choice(LAST)}", f"driver{did}@example.com",
                        f"{c['phone']}9{did:07d}", f"{c['name'][:3].upper()}-{100000 + did}", city, status, ts(created))
            vtypes = ["scooter" if random.random() < c["scooter_share"] else "car"]
            if random.random() < 0.15:
                vtypes.append("car" if vtypes[0] == "scooter" else "scooter")
            vids = {}
            for vt in vtypes:
                vid = vehicles.add(len(vehicles.rows) + 1, did, vt, f"{c['name'][:1]}{vt[0].upper()}-{len(vehicles.rows) + 1:05d}",
                                   random.choice(["Yamaha NMAX", "Honda PCX", "Vespa Primavera"]) if vt == "scooter"
                                   else random.choice(["Toyota Corolla", "Seat Leon", "Hyundai Ioniq", "Toyota Prius", "Kia Niro"]),
                                   1 if vt == "scooter" else 4)
                vids[vt] = vid
            drv[did] = dict(city=city, weak=weak, new=new, status=status, created=created, vehicles=vids,
                            rating=random.gauss(3.9, 0.25) if weak else random.gauss(4.75, 0.15),
                            weight=0.25 if new else random.uniform(0.6, 1.4), busy_until=None)
    city_drivers = {c: [d for d in drv if drv[d]["city"] == c] for c in CITIES}

    requests = Table("ride_requests", ["request_id", "rider_id", "city_id", "pickup_district_id",
                                       "pickup_lat", "pickup_lng", "dropoff_lat", "dropoff_lng",
                                       "vehicle_type", "requested_at", "status", "closed_at"])
    trips = Table("trips", ["trip_id", "request_id", "driver_id", "vehicle_id", "vehicle_type", "status",
                            "accepted_at", "picked_up_at", "completed_at", "cancelled_at",
                            "cancel_reason_code", "distance_m", "fare_local", "route"])
    ratings = Table("trip_ratings", ["trip_id", "score", "comment", "rated_at"])

    rider_busy = {}                                  # rider_id -> busy until (no rider in two rides at once)
    reason_codes = [r for r, _ in CANCEL_REASONS]
    reason_w = [w for _, w in CANCEL_REASONS]

    # generate all request timestamps first, then process in time order
    events = []
    day = START
    while day <= END:
        for city, c in CITIES.items():
            weekend_night = day.weekday() in (4, 5)
            hw = [w + (BCN_WEEKEND_NIGHT.get(h, 0) if city == 1 and weekend_night else 0)
                  for h, w in enumerate(HOUR_WEIGHTS)]
            n = int(random.gauss(N_REQUESTS_PER_DAY[city], N_REQUESTS_PER_DAY[city] * 0.08)
                    * (1.15 if day.weekday() >= 4 else 1.0))
            for _ in range(n):
                h = random.choices(range(24), weights=hw)[0]
                local = datetime(day.year, day.month, day.day, h, random.randint(0, 59), random.randint(0, 59), tzinfo=c["tz"])
                t = local.astimezone(timezone.utc)
                if t < NOW - timedelta(minutes=30):
                    events.append((t, city))
        day += timedelta(days=1)
    events.sort()

    for t, city in events:
        c = CITIES[city]
        for _ in range(10):
            rider = random.choices(city_riders[city], weights=city_rider_w[city])[0]
            if rider_busy.get(rider) is None or rider_busy[rider] < t:
                break
        else:
            continue                         # every sampled rider is mid-ride: drop this request
        d_id = random.choices(city_districts[city], weights=[dist_weight[d] for d in city_districts[city]])[0]
        _, dlat, dlng, pk_mean = dist_info[d_id]
        plat, plng = jitter(dlat, dlng, 1.2)
        trip_km = max(0.8, random.lognormvariate(math.log(4.5 if city == 1 else 7.0), 0.55))
        bearing = random.random() * 2 * math.pi
        qlat = plat + trip_km / 1.3 / 111.0 * math.sin(bearing)
        qlng = plng + trip_km / 1.3 / (111.0 * math.cos(math.radians(plat))) * math.cos(bearing)
        vtype = "scooter" if random.random() < c["scooter_share"] else "car"
        rid = len(requests.rows) + 1

        roll = random.random()
        if roll < 0.12:                      # nobody accepted within 2 min
            requests.add(rid, rider, city, d_id, f"{plat:.6f}", f"{plng:.6f}", f"{qlat:.6f}", f"{qlng:.6f}",
                         vtype, ts(t), "expired", ts(t + timedelta(minutes=2)))
            rider_busy[rider] = t + timedelta(minutes=2)
            continue
        if roll < 0.20:                      # rider cancelled before anyone accepted
            requests.add(rid, rider, city, d_id, f"{plat:.6f}", f"{plng:.6f}", f"{qlat:.6f}", f"{qlng:.6f}",
                         vtype, ts(t), "cancelled", ts(t + timedelta(seconds=random.randint(10, 110))))
            rider_busy[rider] = t + timedelta(minutes=2)
            continue

        # find a free, active driver of this city with this vehicle type
        accepted = t + timedelta(seconds=random.randint(8, 90))
        cands = [d for d in city_drivers[city]
                 if vtype in drv[d]["vehicles"] and drv[d]["status"] == "active"
                 and drv[d]["created"] < t
                 and (drv[d]["busy_until"] is None or drv[d]["busy_until"] < accepted)]
        if not cands:
            requests.add(rid, rider, city, d_id, f"{plat:.6f}", f"{plng:.6f}", f"{qlat:.6f}", f"{qlng:.6f}",
                         vtype, ts(t), "expired", ts(t + timedelta(minutes=2)))
            rider_busy[rider] = t + timedelta(minutes=2)
            continue
        d = random.choices(cands, weights=[drv[x]["weight"] for x in cands])[0]
        requests.add(rid, rider, city, d_id, f"{plat:.6f}", f"{plng:.6f}", f"{qlat:.6f}", f"{qlng:.6f}",
                     vtype, ts(t), "accepted", None)

        pickup_min = max(1.0, random.gauss(pk_mean, pk_mean * 0.3))
        speed_kmh = (22 if vtype == "scooter" else 25) * (0.75 if 7 <= t.astimezone(c["tz"]).hour <= 9 or 17 <= t.astimezone(c["tz"]).hour <= 19 else 1.0)
        ride_min = trip_km / speed_kmh * 60 + random.uniform(1, 4)
        tid = len(trips.rows) + 1
        vid = drv[d]["vehicles"][vtype]

        if random.random() < 0.10:           # cancelled after acceptance
            reason = random.choices(reason_codes, weights=reason_w)[0]
            if reason == "rider_no_show":
                cancel_at = accepted + timedelta(minutes=pickup_min + 5)
            else:
                cancel_at = accepted + timedelta(minutes=random.uniform(0.5, pickup_min))
            trips.add(tid, rid, d, vid, vtype, "cancelled", ts(accepted), None, None, ts(cancel_at),
                      reason, None, None, None)
            drv[d]["busy_until"] = cancel_at
            rider_busy[rider] = cancel_at
            continue

        picked = accepted + timedelta(minutes=pickup_min)
        done = picked + timedelta(minutes=ride_min)
        hour = t.astimezone(c["tz"]).hour
        surge = 1.3 if hour in (8, 9, 18, 19) else 1.0
        fare = (c["base"] + c["per_km"] * trip_km + c["per_min"] * ride_min) * surge
        if vtype == "scooter":
            fare *= 0.7
        fare = max(c["min_fare"], fare)
        # coarse route: pickup, 3 points on the way, dropoff  [lng, lat, unix_ts]
        route = []
        for k in range(5):
            f = k / 4
            pt = picked + (done - picked) * f
            route.append([round(plng + (qlng - plng) * f, 5), round(plat + (qlat - plat) * f, 5), int(pt.timestamp())])
        trips.add(tid, rid, d, vid, vtype, "completed", ts(accepted), ts(picked), ts(done), None, None,
                  int(trip_km * 1000), f"{fare:.2f}", json.dumps(route, separators=(",", ":")))
        drv[d]["busy_until"] = done
        rider_busy[rider] = done

        if random.random() < 0.70:           # 70% of completed trips get rated
            score = int(round(min(5, max(1, random.gauss(drv[d]["rating"], 0.6)))))
            comment = random.choice([None, None, None, "Great driver", "Smooth ride", "Late pickup",
                                     "Car was dirty", "Very friendly", "Took a long route"])
            ratings.add(tid, score, comment, ts(done + timedelta(minutes=random.randint(1, 600))))

    # a few live objects at "now" for demos: open requests, active trips
    live = []
    for k in range(6):
        city = 1 if k < 3 else 2
        d_id = city_districts[city][k % 3]
        _, dlat, dlng, _ = dist_info[d_id]
        plat, plng = jitter(dlat, dlng, 0.8)
        rid = requests.add(len(requests.rows) + 1, city_riders[city][k], city, d_id, f"{plat:.6f}", f"{plng:.6f}",
                           f"{plat + 0.02:.6f}", f"{plng + 0.02:.6f}", "car", ts(NOW - timedelta(seconds=40)), "open", None)
        live.append(rid)

    # driver positions (snapshot); updated_at is refreshed by data/refresh_locations.sql before demos
    locs = Table("driver_last_location", ["driver_id", "pos", "is_online", "is_available", "updated_at"])
    for d, info in drv.items():
        online = info["status"] == "active" and random.random() < 0.6
        _, dlat, dlng, _ = dist_info[random.choice(city_districts[info["city"]])]
        lat, lng = jitter(dlat, dlng, 2.0)
        locs.add(d, f"({lng:.6f},{lat:.6f})", online, online and random.random() < 0.75, ts(NOW))

    out = [
        "-- RideLoop D3 seed, generated by data/gen_seed.py (random.seed 20261218). Do not edit by hand.",
        "\\set ON_ERROR_STOP 1",
        "BEGIN;",
        districts.sql(), fx.sql(), riders.sql(), drivers.sql(), vehicles.sql(),
        requests.sql(), trips.sql(), ratings.sql(), locs.sql(),
        "-- explicit ids were loaded: move the identity sequences past them",
        *[f"SELECT setval(pg_get_serial_sequence('{t}', '{c}'), (SELECT max({c}) FROM {t}));"
          for t, c in [("districts", "district_id"), ("riders", "rider_id"), ("drivers", "driver_id"),
                       ("vehicles", "vehicle_id"), ("ride_requests", "request_id"), ("trips", "trip_id")]],
        "COMMIT;",
        "ANALYZE;",
    ]
    Path(__file__).with_name("seed.sql").write_text("\n".join(out) + "\n")
    n_trips = len(trips.rows)
    print(f"districts {len(districts.rows)}, fx {len(fx.rows)}, riders {len(riders.rows)}, drivers {len(drivers.rows)}, "
          f"vehicles {len(vehicles.rows)}, requests {len(requests.rows)}, trips {n_trips}, ratings {len(ratings.rows)}, "
          f"open demo requests {live}")


if __name__ == "__main__":
    main()
