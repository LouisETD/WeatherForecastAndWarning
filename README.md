# Weather Forecast and Warning for Commute Decision Making

Should I ride a motorbike, ride with a rain jacket, or take a car? This project pulls Jakarta and Banten weather data from BMKG, stores it in SQL Server, and turns it into a daily commute recommendation. It is an on-prem ELT pipeline using the Medallion architecture (Landing → Bronze → Silver → Gold → Power BI).

![Architecture](assets/architecture.png)

## Status

| Layer | Status |
|---|---|
| 1. Sources | Done: BMKG forecast + early warning, wilayah CSV from GitHub |
| 2. Landing | Done: `Landing_Extract_Script.py` |
| 3. Bronze | Done: `sql/bronze/001_create_bronze.sql` + `Bronze_Load_Script.py` |
| 4. Silver | Done and verified on SQL Server 2019: `sql/silver/001_create_silver.sql`, `002_load_silver.sql` |
| 5. Gold | Not started |
| 6. Dashboard (Power BI) | Not started |
| Orchestration (Airflow + Docker) | Not started |
| Git + CI (GitHub Actions) | Not started |

## Quick start

Gets you from a fresh clone to data in the Silver tables. One command per layer: `Landing_Extract_Script.py` (Landing), `Bronze_Load_Script.py` (Bronze), `002_load_silver.sql` (Silver).

### Prerequisites

- Windows with Python 3
- SQL Server 2017 or newer (Silver uses `STRING_AGG` and `TRIM`; tested on 2019) and SQL Server Management Studio (SSMS)
- ODBC Driver 18 for SQL Server (Driver 17 also works, see step 4)

### Steps

**1. Install the Python packages**

```
pip install requests pyodbc
```

**2. Create the database.** Open SSMS, connect to your server, open a new query and run:

```sql
CREATE DATABASE WeatherProject;
```

**3. Create the Bronze tables.** Open a new query, paste the whole content of `sql/bronze/001_create_bronze.sql` and run it. The script starts with `USE WeatherProject;`, so the tables always land in the right database. It is safe to run again. In Object Explorer, right-click **Databases → Refresh** to see `WeatherProject → Tables → bronze.*`.

**4. Create the `.env` file** in the project root (it is git-ignored):

```
BRONZE_DB_SERVER=<your server name, as shown in SSMS>
BRONZE_DB_NAME=WeatherProject
```

Optional settings:

| Variable | When to set it |
|---|---|
| `BRONZE_DB_USER`, `BRONZE_DB_PASSWORD` | Only for SQL login. If `BRONZE_DB_USER` is empty, Windows authentication is used. |
| `BRONZE_DB_DRIVER` | Only if you do not have ODBC Driver 18, e.g. `ODBC Driver 17 for SQL Server`. |

Save the file before running anything. An empty `.env` gives the error `Set BRONZE_DB_SERVER and BRONZE_DB_NAME`.

**5. Pull the raw data into `Landing/`**

```
python Landing_Extract_Script.py
```

**6. Check what Bronze would load** (no database needed)

```
python Bronze_Load_Script.py --dry-run
```

**7. Load Bronze**

```
python Bronze_Load_Script.py
```

**8. Check the result in SSMS**

```sql
SELECT * FROM bronze.manual_decision_rule;
```

**9. Create the Silver tables.** New query, paste `sql/silver/001_create_silver.sql`, run. Safe to run again.

**10. Load Silver.** New query, paste `sql/silver/002_load_silver.sql`, run. It creates six load procedures and runs them in order. The last result grid shows the row count per Silver table. Bronze must be loaded first (steps 5 and 7), otherwise `silver.load_manual_route_point` stops with `silver.manual_route_point is empty` (error 50001) on purpose.

Re-running steps 5, 7 and 10 is safe: files already loaded are skipped, so no duplicate rows. Row counts after a first run on the sample data (grow with every pull): `kaggle_wilayah` 436, `manual_route_point` 2, `manual_decision_rule` 4, `bmkg_cuaca` 76, `bmkg_peringatan_dini` 5, `bmkg_peringatan_dini_area` 120.

## Repo layout

```
.
├── Landing_Extract_Script.py       Landing: pull all raw data in one run (or one entity: `python Landing_Extract_Script.py bmkg_cuaca`)
├── Bronze_Load_Script.py           Bronze: load Landing files into SQL Server
├── README.md
├── .env                            DB connection settings (git-ignored, you create it)
│
├── config/                         Seed CSVs, tracked in git
│   ├── route_point.csv             Route points with adm4 code
│   └── decision_rule.csv           Decision thresholds (placeholder values)
│
├── sql/
│   ├── bronze/
│   │   └── 001_create_bronze.sql   Bronze schema + 5 tables, run once
│   └── silver/
│       ├── 001_create_silver.sql   Silver schema + 6 tables, run once
│       └── 002_load_silver.sql     6 load procedures + run all, re-run on every load
│
├── assets/
│   └── architecture.png            Diagram used in this README
│
└── Landing/                        Raw output, git-ignored, created by the extract scripts
    ├── bmkg/cuaca/<yyyy-mm-dd>/bmkg_cuaca_<adm4>_<ts>.json                         one per route point
    ├── bmkg/peringatan_dini/<yyyy-mm-dd>/bmkg_peringatan_dini_rss_<ts>.xml         warning feed
    ├── bmkg/peringatan_dini/<yyyy-mm-dd>/bmkg_peringatan_dini_cap_<cap_id>_<ts>.xml  one per relevant warning
    ├── kaggle/wilayah/<yyyy-mm-dd>/kaggle_wilayah_<ts>.csv                         wilayah reference
    └── manual/<entity>/<yyyy-mm-dd>/manual_<entity>_<ts>.csv                       copy of config/<entity>.csv
```

`<ts>` is the pull time in UTC, e.g. `20261215T085503Z`; the date folder is the same UTC day. The Bronze loader reads `<ts>` from the file name.

## How it works

### 1. Sources

| Source | Content |
|---|---|
| BMKG forecast API | JSON per kelurahan, 3 days, every 3 hours |
| BMKG early warning | RSS + CAP XML: severity, time, polygon |
| Wilayah CSV ([Tooya12/Kode-Wilayah-Indonesia](https://github.com/Tooya12/Kode-Wilayah-Indonesia), Kepmendagri 2022) | Area code and name, Jakarta and Kota Tangerang only |
| `config/route_point.csv` | Origin, via points, destination |
| `config/decision_rule.csv` | Thresholds for rain, wind, warning |

No API key is needed. BMKG allows 60 requests per minute per IP, so the script waits 1 s between calls and retries with backoff on 429 and 5xx.

### 2. Landing

Raw files exactly as the source returned them, no transformation. File names carry the source, the entity and the UTC pull time (see the layout above). One script pulls all five entities; pass entity names to pull only some.

| Source | URL | Output |
|---|---|---|
| Forecast per route adm4 | `api.bmkg.go.id/publik/prakiraan-cuaca?adm4=` (301 redirects to `www.bmkg.go.id/publik/cuaca/<adm4>`) | `bmkg_cuaca_<adm4>_<ts>.json` |
| Early warning feed | `www.bmkg.go.id/alerts/nowcast/id` (RSS) | `bmkg_peringatan_dini_rss_<ts>.xml` |
| Early warning detail | CAP link of each RSS item that mentions Jakarta or Banten | `bmkg_peringatan_dini_cap_<cap_id>_<ts>.xml` |
| Wilayah reference | GitHub raw CSV, rows `31*` and `36.71*` only | `kaggle_wilayah_<ts>.csv` |
| Config seeds | `config/route_point.csv`, `config/decision_rule.csv` copied as-is | `manual_route_point_<ts>.csv`, `manual_decision_rule_<ts>.csv` |

The BMKG "Jakarta" warning also lists nearby areas (e.g. Ciputat, Serpong). Check the CAP area when joining to route points in Silver.

### 3. Bronze (raw), SQL Server

Append-only tables in schema `bronze`. Never updated or deleted. Every row keeps its `dwh_source_file` and `dwh_loaded_at` (UTC), so any load can be audited or replayed. Payloads are stored as text, untouched.

| Table | Grain | Load rule |
|---|---|---|
| `bronze.bmkg_cuaca` | 1 row per Landing JSON file | skip file already loaded (unique `dwh_source_file`) |
| `bronze.bmkg_peringatan_dini` | 1 row per RSS or CAP XML file (`doc_type`, `cap_id`) | same |
| `bronze.kaggle_wilayah` | 1 row per CSV line | skip file already loaded |
| `bronze.manual_route_point`, `bronze.manual_decision_rule` | 1 row per config row, grouped by `batch_id` | newest Landing file only; new batch only if the CSV sha256 differs from the last batch |

One load run is one transaction: it fully succeeds or loads nothing.

### 4. Silver (clean), SQL Server

Tables in schema `silver`, same names as Bronze (child table with suffix). One load procedure per table, `silver.load_<sourcesystem>_<entity>`, each in its own transaction. `sql/silver/002_load_silver.sql` creates them and runs them in dependency order.

| Silver table | Load method | What it holds |
|---|---|---|
| `silver.kaggle_wilayah` | truncate and insert | `wilayah_code`, name, level (`province`, `city`, `district`, `village`), parent codes. Village code = BMKG `adm4_code`. Newest Landing file wins per code. |
| `silver.manual_route_point` | truncate and insert | Latest config batch: `point_seq`, `point_role`, `adm4_code`, names. |
| `silver.manual_decision_rule` | truncate and insert | Latest config batch: `rule_id`, `rule_condition`, `threshold`, `recommendation` (`MOTOR`, `MOTOR_RAINCOAT`, `CAR`). Config text is conformed: `MOTOR + jas hujan` becomes `MOTOR_RAINCOAT`, `MOBIL` becomes `CAR`. |
| `silver.bmkg_cuaca` | incremental | One row per village per 3-hour slot per `analysis_date`. PK (`adm4_code`, `forecast_at`, `analysis_date`). Columns: `forecast_at` (UTC), `forecast_at_wib`, `latitude`, `longitude`, `temperature_c`, `cloud_cover_pct`, `precipitation_mm`, `wind_speed_kmh`, `humidity_pct`, weather code and text, visibility. |
| `silver.bmkg_peringatan_dini` | incremental | One row per CAP alert (`alert_id`, `cap_id`): event, severity, urgency, certainty, headline, description, `sent_at`, `effective_at`, `expires_at` (each also `_wib`). |
| `silver.bmkg_peringatan_dini_area` | incremental, child | One row per CAP polygon as `geography` (SRID 4326, lon/lat), key (`alert_id`, `polygon_no`). |

Rules applied:
- **Incremental** = only Bronze files whose `dwh_source_file` is not in Silver yet are parsed. Re-running loads nothing twice.
- **Dedup:** cuaca keeps every `analysis_date` (revision history) and drops duplicate pulls of the same one, newest pull wins. Same `alert_id` already in Silver is skipped (BMKG issues a new id per update).
- **Time:** UTC kept as `<event>_at`, WIB = UTC + 7 h as `<event>_at_wib`. CAP times carry an offset in the XML and are converted to both.
- **Area code mapping:** a route point `adm4_code` must exist in `silver.kaggle_wilayah`, otherwise the load stops (error 50002).
- **Polygon to geography:** CAP polygon `lat,lon` pairs are flipped to WKT `lon lat`, repaired with `MakeValid`, and `ReorientObject` fixes rings written clockwise. All 40 polygons of the sample data parsed.
- **Data quality:** not-null keys and timestamps; out-of-range values become NULL (temperature -10 to 50, cloud and humidity 0 to 100, wind 0 to 200, rain not negative). Config CSV errors (non-numeric `seq` or `threshold`, unknown `role`, unknown recommendation) fail the load on purpose, because that CSV is edited by hand.
- **Bronze payload quirk:** the CAP XML has an `<?xml ... encoding="UTF-8"?>` prolog that SQL Server cannot cast from NVARCHAR; Silver cuts it off before casting.

Facts to remember:
- `ws` is wind speed in km/h per the [BMKG data page](https://www.bmkg.go.id/data/prakiraan-cuaca). `tp` is treated as mm per 3 hours (matches `rain_mm_per_3h` in the decision rules); BMKG's unit for `tp` was not confirmed.
- RSS feed files stay in Bronze only. All alert detail comes from CAP.
- `analysis_date` is stored as published by BMKG (no time zone given).
- Silver has no `silver.area` table. Village latitude and longitude sit in `silver.bmkg_cuaca`.

### 5. Gold (serving), planned: start here next

Views in schema `gold`, no load step (always reads current Silver): `dim_area`, `dim_date`, `dim_time`, `fact_forecast`, `fact_warning`, `bridge_route_area`, `bridge_warning_area`, plus `agg_commute_decision`. Goal: answer "what do I ride tomorrow?". If `agg_commute_decision` turns out slow as a view, turn it into a table with `gold.load_agg_commute_decision`; not before.

What Gold needs from Silver, and the traps:
- **Latest forecast:** `fact_forecast` must take the newest `analysis_date` per (`adm4_code`, `forecast_at`), because Silver keeps all of them.
- **Warning on route:** build a point with `geography::Point(latitude, longitude, 4326)` from `silver.bmkg_cuaca`, then `point.STIntersects(polygon_geo) = 1` against `silver.bmkg_peringatan_dini_area`. Only count alerts active at the departure time: `effective_at_wib <= departure < expires_at_wib`. The Jakarta alert often names areas far from the route, so expect no hit most days.
- **Decision rules:** `silver.manual_decision_rule` has `rule_condition` values `rain_mm_per_3h` (threshold 0, 0.5, 5 mm) and `warning_on_route` (1). Gold picks the highest matching rule; the recommendation values are already `MOTOR`, `MOTOR_RAINCOAT`, `CAR`.
- **Gold data quality (from the layer design):** every route point has a forecast, and the data is fresh.
- **Dim keys:** surrogate keys are `<entity>_key` (`area_key`, `date_key`, `time_key`).

### 6. Dashboard (Power BI), planned

Power BI reads the Gold views directly (no extra export script). Scheduled refresh in Power BI Service needs an on-premises data gateway because SQL Server is on-prem; Power BI Desktop does not.

- Morning recommendation, e.g. **TAKE THE MOTORBIKE** (bring a raincoat)
- Rain-risk heatmap along the route
- BMKG warning card: event, severity, valid until, whether it hits the route
- Hourly weather by departure time, up to 3 days
- Footer: data source BMKG (attribution required)

## Decision logic

Defaults first, then overridden by rows in `manual_decision_rule`.

| Result (`recommendation`) | Condition |
|---|---|
| `MOTOR` | No rain on route, no warning |
| `MOTOR_RAINCOAT` | Light rain, no warning |
| `CAR` | Moderate or heavy rain, thunderstorm, or a warning hits the route |

`config/decision_rule.csv` still uses the plain-language text (`MOTOR + jas hujan`, `MOBIL`); Silver conforms it to the values above.

## Route

Metland Puri (Kel. Petir, Kec. Cipondoh, Kota Tangerang, Banten, `36.71.05.1006`) → Wisma 46 (Kel. Karet Tengsin, Kec. Tanah Abang, Jakarta Pusat, `31.71.07.1003`).

The origin is in Banten, so the wilayah filter and warning filter cover both Jakarta and Banten. To add via points, add rows to `config/route_point.csv`.

## Planned: orchestration and CI

How each step runs once the data is in or out of the database:

| Step | Runs as |
|---|---|
| Source to Landing | `python Landing_Extract_Script.py [entity ...]` |
| Landing to Bronze | `python Bronze_Load_Script.py` |
| Bronze to Silver | SQL procedures `EXEC silver.load_<sourcesystem>_<entity>` |
| Silver to Gold | Views, nothing to run (a `gold.load_*` procedure only if a view gets too slow) |
| Gold to dashboard | Power BI reads the Gold views |

Airflow on Docker only sequences these calls, scheduled before departure time. Planned DAGs:

| DAG | Schedule |
|---|---|
| `el_bmkg_cuaca` | Morning and evening |
| `el_bmkg_peringatan_dini` | Every 15 min, more often at commute hours |
| `el_reference` | Kaggle + config, manual |
| `tr_commute_decision` | Silver → Gold |

Open decision: which DAG runs Bronze to Silver (the layer design only names `tr_commute_decision` for Silver to Gold). Entity names can be passed to the Landing script so each DAG pulls only its own source.

GitHub Actions: lint, test, SQL check.

## Conventions

- Timestamps are stored in UTC and converted to WIB in Silver.
- Bronze is append-only. Silver is rebuilt or extended from Bronze only; Landing is never overwritten.
- Never invent numbers; cite the source of every figure.
- BMKG must be credited on the dashboard.

## Naming convention (rules for every SQL, Python and Airflow object)

**General**
- `snake_case`, lowercase, underscores. Language: English.
- Exception: Bronze and Silver entities keep the source name (`cuaca`, `peringatan_dini`, `wilayah`).
- No SQL reserved words as object names.
- SQL Server schemas: `bronze`, `silver`, `gold`.

**Tables**

| Layer | Rule | Examples |
|---|---|---|
| Bronze | `<sourcesystem>_<entity>`; entity name matches the source. Source systems: `bmkg` (official API), `kaggle` (dataset), `manual` (own config) | `bronze.bmkg_cuaca`, `bronze.bmkg_peringatan_dini`, `bronze.kaggle_wilayah`, `bronze.manual_route_point`, `bronze.manual_decision_rule` |
| Silver | Same table names as Bronze. Child tables add a suffix | `silver.bmkg_cuaca`, `silver.bmkg_peringatan_dini_area` |
| Gold | `<category>_<entity>`, business names in English. `dim_` dimension, `fact_` fact, `bridge_` many-to-many, `agg_` aggregate | `gold.dim_area`, `gold.dim_date`, `gold.dim_time`, `gold.fact_forecast`, `gold.fact_warning`, `gold.bridge_route_area`, `gold.bridge_warning_area`, `gold.agg_commute_decision` |

**Columns**
- Surrogate key: `<entity>_key`. Source identifier: `<entity>_id` or `<entity>_code` (e.g. `adm4_code`).
- Timestamp in UTC: `<event>_at`. Local time: `<event>_at_wib`.
- Units as suffix: `temperature_c`, `humidity_pct`, `precipitation_mm`, `wind_speed_kmh`.
- Boolean: `is_<state>` (`is_on_route`, `is_warning_active`).
- Recommendation values: `MOTOR`, `MOTOR_RAINCOAT`, `CAR`.
- Technical columns: `dwh_<name>` (`dwh_loaded_at`, `dwh_source_file`).

**Procedures, DAGs, files**
- Load procedure: `<layer>.load_<sourcesystem>_<entity>` (e.g. `silver.load_bmkg_cuaca`).
- Airflow DAG: `<el|tr>_<subject>`: `el_bmkg_cuaca`, `el_bmkg_peringatan_dini`, `el_reference`, `tr_commute_decision`.
- Python script: one per layer step, not per entity: `Landing_Extract_Script.py [entity ...]` (all five by default), `Bronze_Load_Script.py`. Decision: one run per layer; Airflow passes entity names to split schedules. (This replaces the original `extract_<sourcesystem>_<entity>.py` rule.)
- Landing path: `Landing/<source>/<entity>/<yyyy-mm-dd>/<source>_<entity>_<yyyymmddThhmmssZ>.<ext>`.
- Power BI: pages and measures use Title Case (Commute Decision, Rain Risk Score).

No known gaps against this convention right now.

## Medallion layer rules

| | Landing | Bronze | Silver | Gold |
|---|---|---|---|---|
| Definition | Original files from source | Raw data, as-is, in the database | Clean and standardized data | Business-ready data |
| Objective | Replay without calling the API again | Traceability, debugging, history | Prepare data for analysis | Answer: motorbike or car, and why |
| Object type | Files: JSON, XML, CSV | Tables | Tables | Views |
| Objects | `bmkg/cuaca/*.json`, `bmkg/peringatan_dini/*.xml`, `kaggle/wilayah/*.csv`, `manual/<entity>/*.csv` | `bmkg_cuaca`, `bmkg_peringatan_dini`, `kaggle_wilayah`, `manual_route_point`, `manual_decision_rule` | Bronze names + `bmkg_peringatan_dini_area` | `dim_area`, `dim_date`, `dim_time`, `fact_forecast`, `fact_warning`, `bridge_route_area`, `bridge_warning_area`, `agg_commute_decision` |
| Load method | New file per run, never overwritten | Append only (never truncate) | **Incremental:** cuaca, peringatan. **Truncate and insert:** wilayah, config | No load (views) |
| Transformation | None | None (as-is) + technical columns `dwh_loaded_at`, `dwh_source_file` | Parse JSON/XML; dedup (keep latest `analysis_date`); UTC to WIB; map Kaggle codes to BMKG adm4; polygon CAP to geography | Join route x forecast x warning; warning on route (`STIntersects`); aggregate by date and departure time; apply decision rules |
| Data modeling | None | None (as-is) | None (as-is, already flat) | Star schema + aggregated view |
| Data quality | File not empty, HTTP 200 | Row count vs file | Unique (`adm4_code`, `forecast_at`, `analysis_date`); not null; temperature and wind ranges | Every route point has a forecast; data is fresh |
| Audience | Data Engineer | Data Engineer | Data Analyst, Data Engineer | Me (commuter), Data Analyst |

Silver implementation notes (decisions made while building):
- `silver.bmkg_cuaca` keeps every `analysis_date` per (`adm4_code`, `forecast_at`). Gold picks the latest `analysis_date`.
- Incremental = only Bronze files whose `dwh_source_file` is not yet in Silver are parsed.
- Config recommendations are conformed to `MOTOR`, `MOTOR_RAINCOAT`, `CAR` in Silver.

**For Claude and contributors:** read this section before writing any SQL, Python or DAG, and check new objects against both tables above.
