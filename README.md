# Weather Forecast and Warning for Commute Decision Making

Should I ride a motorbike, ride with a rain jacket, or take a car? This project pulls Jakarta and Banten weather data from BMKG, stores it in SQL Server, and turns it into a daily commute recommendation. It is an on-prem ELT pipeline using the Medallion architecture (Landing → Bronze → Silver → Gold → Power BI).

![Architecture](assets/architecture.png)

## Status

| Layer | Status |
|---|---|
| 1. Sources | Done: BMKG forecast + early warning, wilayah CSV from GitHub |
| 2. Landing | Done: `API_Data_Landing_Script.py` |
| 3. Bronze | Done: `sql/bronze/001_create_bronze.sql` + `Bronze_Load_Script.py` |
| 4. Silver | Not started |
| 5. Gold | Not started |
| 6. Dashboard (Power BI) | Not started |
| Orchestration (Airflow + Docker) | Not started |
| Git + CI (GitHub Actions) | Not started |

## Quick start

Gets you from a fresh clone to data in the Bronze tables.

### Prerequisites

- Windows with Python 3
- SQL Server and SQL Server Management Studio (SSMS)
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
python API_Data_Landing_Script.py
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

Re-running steps 5 and 7 is safe: files already loaded are skipped, so no duplicate rows.

## Repo layout

```
.
├── API_Data_Landing_Script.py      Landing: pull raw files from the sources
├── Bronze_Load_Script.py           Bronze: load Landing + config into SQL Server
├── README.md
├── .env                            DB connection settings (git-ignored, you create it)
│
├── config/                         Seed CSVs, tracked in git
│   ├── route_point.csv             Route points with adm4 code
│   └── decision_rule.csv           Decision thresholds (placeholder values)
│
├── sql/
│   └── bronze/
│       └── 001_create_bronze.sql   Bronze schema + 5 tables
│
├── assets/
│   └── architecture.png            Diagram used in this README
│
└── Landing/                        Raw output, git-ignored, created by the Landing script
    ├── bmkg_cuaca_<adm4>_<ts>.json                    one per route point
    ├── bmkg_peringatan_dini_rss_<ts>.xml              warning feed
    ├── bmkg_peringatan_dini_cap_<cap_id>_<ts>.xml     one per relevant warning
    └── ref_wilayah_<ts>.csv                           wilayah reference
```

`<ts>` is the pull time in UTC, e.g. `20261215T085503Z`. The Bronze loader reads it from the file name.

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

Raw files exactly as the source returned them, no transformation. File names carry the source, the entity and the UTC pull time (see the layout above).

| Source | URL | Output |
|---|---|---|
| Forecast per route adm4 | `api.bmkg.go.id/publik/prakiraan-cuaca?adm4=` (301 redirects to `www.bmkg.go.id/publik/cuaca/<adm4>`) | `bmkg_cuaca_<adm4>_<ts>.json` |
| Early warning feed | `www.bmkg.go.id/alerts/nowcast/id` (RSS) | `bmkg_peringatan_dini_rss_<ts>.xml` |
| Early warning detail | CAP link of each RSS item that mentions Jakarta or Banten | `bmkg_peringatan_dini_cap_<cap_id>_<ts>.xml` |
| Wilayah reference | GitHub raw CSV, rows `31*` and `36.71*` only | `ref_wilayah_<ts>.csv` |

The BMKG "Jakarta" warning also lists nearby areas (e.g. Ciputat, Serpong). Check the CAP area when joining to route points in Silver.

### 3. Bronze (raw), SQL Server

Append-only tables in schema `bronze`. Never updated or deleted. Every row keeps its `source_file` and `dwh_loaded_at` (UTC), so any load can be audited or replayed. Payloads are stored as text, untouched.

| Table | Grain | Load rule |
|---|---|---|
| `bronze.bmkg_cuaca` | 1 row per Landing JSON file | skip file already loaded (unique `source_file`) |
| `bronze.bmkg_peringatan_dini` | 1 row per RSS or CAP XML file (`doc_type`, `cap_id`) | same |
| `bronze.kaggle_wilayah` | 1 row per CSV line | skip file already loaded |
| `bronze.manual_route_point`, `bronze.manual_decision_rule` | 1 row per config row, grouped by `batch_id` | new batch only if the CSV sha256 differs from the last batch |

One load run is one transaction: it fully succeeds or loads nothing.

### 4. Silver (clean), planned

Parse JSON and XML, dedup snapshots, convert UTC to WIB, map area codes, polygon to geography, check types and nulls. Goal: one clean, consistent version of the data.

### 5. Gold (serving), planned

Star schema as views: `dim_area`, `dim_date`, `dim_time`, `fact_forecast`, `fact_warning`, `bridge_route_area`, `bridge_warning_area`, plus `agg_commute_decision`. Goal: answer "what do I ride tomorrow?".

### 6. Dashboard (Power BI), planned

- Morning recommendation, e.g. **NAIK MOTOR** (bring a rain jacket)
- Rain-risk heatmap along the route
- BMKG warning card: event, severity, valid until, whether it hits the route
- Hourly weather by departure time, up to 3 days
- Footer: data source BMKG (attribution required)

## Decision logic

Defaults first, then overridden by rows in `manual_decision_rule`.

| Result | Condition |
|---|---|
| MOTOR | No rain on route, no warning |
| MOTOR + jas hujan | Light rain, no warning |
| MOBIL | Moderate or heavy rain, thunderstorm, or a warning hits the route |

## Route

Metland Puri (Kel. Petir, Kec. Cipondoh, Kota Tangerang, Banten, `36.71.05.1006`) → Wisma 46 (Kel. Karet Tengsin, Kec. Tanah Abang, Jakarta Pusat, `31.71.07.1003`).

The origin is in Banten, so the wilayah filter and warning filter cover both Jakarta and Banten. To add via points, add rows to `config/route_point.csv`.

## Planned: orchestration and CI

Airflow on Docker, scheduled before departure time:

| DAG | Schedule |
|---|---|
| `el_bmkg_cuaca` | Morning and evening |
| `el_bmkg_peringatan_dini` | Every 15 min, more often at commute hours |
| `el_reference` | Kaggle + config, manual |
| `tr_commute_decision` | Silver → Gold |

GitHub Actions: lint, test, SQL check.

## Conventions

- Timestamps are stored in UTC and converted to WIB in Silver.
- Bronze is append-only.
- Never invent numbers; cite the source of every figure.
- BMKG must be credited on the dashboard.
