# Bronze: load Landing files and config seed CSVs into SQL Server, as-is. Append-only.
#
# Landing/bmkg/cuaca/<date>/bmkg_cuaca_<adm4>_<ts>.json                -> bronze.bmkg_cuaca           (1 row per file)
# Landing/bmkg/peringatan_dini/<date>/bmkg_peringatan_dini_{rss,cap_<id>}_<ts>.xml -> bronze.bmkg_peringatan_dini (1 row per file)
# Landing/kaggle/wilayah/<date>/kaggle_wilayah_<ts>.csv                -> bronze.kaggle_wilayah       (1 row per CSV line)
# Landing/manual/<entity>/<date>/manual_<entity>_<ts>.csv -> bronze.manual_*  (newest file only; new batch only if content changed)
#
# Re-running is safe: a Landing file already loaded (same file name) is skipped.
# Connection: env vars or a git-ignored .env file (see README).
#   BRONZE_DB_SERVER, BRONZE_DB_NAME, BRONZE_DB_DRIVER (default: ODBC Driver 18 for SQL Server)
#   BRONZE_DB_USER + BRONZE_DB_PASSWORD (omit both for Windows integrated auth)
#
# Usage: python Bronze_Load_Script.py [--dry-run]

import argparse
import csv
import hashlib
import io
import os
import re
import sys
import uuid
from datetime import datetime, timezone
from pathlib import Path

BASE_DIR = Path(__file__).parent
LANDING = BASE_DIR / "Landing"

TS_RE = r"(?P<ts>\d{8}T\d{6}Z)"
CUACA_RE = re.compile(rf"^bmkg_cuaca_(?P<adm4>[\d.]+)_{TS_RE}\.json$")
RSS_RE = re.compile(rf"^bmkg_peringatan_dini_rss_{TS_RE}\.xml$")
CAP_RE = re.compile(rf"^bmkg_peringatan_dini_cap_(?P<cap_id>[A-Za-z0-9]+)_{TS_RE}\.xml$")
WILAYAH_RE = re.compile(rf"^kaggle_wilayah_{TS_RE}\.csv$")


def load_env():
    """Read .env (KEY=VALUE lines) into os.environ. Real env vars win. Keeps DB credentials out of the code."""
    env_file = BASE_DIR / ".env"
    if not env_file.exists():
        return
    for line in env_file.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))


def connect():
    """Open a SQL Server connection from the BRONZE_DB_* settings. Windows auth if no user is set. autocommit off."""
    import pyodbc  # imported here so --dry-run works without it

    server = os.environ.get("BRONZE_DB_SERVER")
    db = os.environ.get("BRONZE_DB_NAME")
    if not server or not db:
        sys.exit("Set BRONZE_DB_SERVER and BRONZE_DB_NAME (env or .env).")
    driver = os.environ.get("BRONZE_DB_DRIVER", "ODBC Driver 18 for SQL Server")
    parts = [f"DRIVER={{{driver}}}", f"SERVER={server}", f"DATABASE={db}", "TrustServerCertificate=yes"]
    user, pwd = os.environ.get("BRONZE_DB_USER"), os.environ.get("BRONZE_DB_PASSWORD")
    parts += [f"UID={user}", f"PWD={pwd}"] if user else ["Trusted_Connection=yes"]
    return pyodbc.connect(";".join(parts), autocommit=False)


def parse_ts(ts):
    """Turn the UTC stamp in a Landing file name (20261215T044922Z) into a datetime for file_at."""
    return datetime.strptime(ts, "%Y%m%dT%H%M%SZ")  # naive UTC, matches DATETIME2


def read_text(path):
    """Return a Landing file as text without changing its content (only a leading BOM is dropped)."""
    # utf-8-sig drops a BOM if present; content otherwise untouched
    return path.read_text(encoding="utf-8-sig")


def loaded_files(cur, table):
    """Names of files already in a Bronze table. Used to skip them, so re-runs never duplicate rows."""
    cur.execute(f"SELECT dwh_source_file FROM bronze.{table}")
    return {r[0] for r in cur.fetchall()}


def load_cuaca(cur, dry):
    """Forecast JSON files -> bronze.bmkg_cuaca. One row per file; adm4 and pull time come from the file name."""
    done = loaded_files(cur, "bmkg_cuaca") if cur else set()
    n = 0
    for path in sorted((LANDING / "bmkg" / "cuaca").rglob("bmkg_cuaca_*.json")):
        m = CUACA_RE.match(path.name)
        if not m or path.name in done:
            continue
        n += 1
        if not dry:
            cur.execute(
                "INSERT INTO bronze.bmkg_cuaca (adm4, dwh_source_file, file_at, raw_payload) VALUES (?,?,?,?)",
                m["adm4"], path.name, parse_ts(m["ts"]), read_text(path),
            )
    print(f"bmkg_cuaca: {n} new file(s)")


def load_peringatan(cur, dry):
    """Warning XML files (RSS feed and CAP alerts) -> bronze.bmkg_peringatan_dini. One row per file, tagged rss or cap."""
    done = loaded_files(cur, "bmkg_peringatan_dini") if cur else set()
    n = 0
    for path in sorted((LANDING / "bmkg" / "peringatan_dini").rglob("bmkg_peringatan_dini_*.xml")):
        if path.name in done:
            continue
        if (m := RSS_RE.match(path.name)):
            doc_type, cap_id = "rss", None
        elif (m := CAP_RE.match(path.name)):
            doc_type, cap_id = "cap", m["cap_id"]
        else:
            continue
        n += 1
        if not dry:
            cur.execute(
                "INSERT INTO bronze.bmkg_peringatan_dini (doc_type, cap_id, dwh_source_file, file_at, raw_payload) "
                "VALUES (?,?,?,?,?)",
                doc_type, cap_id, path.name, parse_ts(m["ts"]), read_text(path),
            )
    print(f"bmkg_peringatan_dini: {n} new file(s)")


def load_wilayah(cur, dry):
    """Wilayah reference CSV -> bronze.kaggle_wilayah. One row per CSV line, bulk inserted per file."""
    done = loaded_files(cur, "kaggle_wilayah") if cur else set()
    n_files = n_rows = 0
    for path in sorted((LANDING / "kaggle" / "wilayah").rglob("kaggle_wilayah_*.csv")):
        m = WILAYAH_RE.match(path.name)
        if not m or path.name in done:
            continue
        rows = list(csv.DictReader(io.StringIO(read_text(path))))
        n_files += 1
        n_rows += len(rows)
        if not dry:
            ts = parse_ts(m["ts"])
            cur.fast_executemany = True
            cur.executemany(
                "INSERT INTO bronze.kaggle_wilayah (kode, nama, dwh_source_file, file_at) VALUES (?,?,?,?)",
                [(r["kode"], r["nama"], path.name, ts) for r in rows],
            )
    print(f"kaggle_wilayah: {n_files} new file(s), {n_rows} row(s)")


def load_manual(cur, dry, table, columns):
    """Config seed CSV (newest Landing/manual/<entity> file) -> bronze.manual_* table.

    Hashes the CSV and compares with the last loaded batch. Same hash: skip.
    Changed: append all rows as a new batch (batch_id), so config history is kept.
    """
    entity = table.removeprefix("manual_")
    files = sorted((LANDING / "manual" / entity).rglob(f"manual_{entity}_*.csv"))  # ts in the name = oldest first
    if not files:
        sys.exit(f"No Landing file for {table}. Run extract_manual_{entity}.py first.")
    path = files[-1]
    raw = path.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    if cur:
        cur.execute(f"SELECT TOP 1 batch_hash FROM bronze.{table} ORDER BY {table}_key DESC")
        last = cur.fetchone()
        if last and last[0] == digest:
            print(f"{table}: unchanged, skipped")
            return
    rows = list(csv.DictReader(io.StringIO(raw.decode("utf-8-sig"))))
    print(f"{table}: new batch from {path.name}, {len(rows)} row(s)")
    if dry:
        return
    batch_id = str(uuid.uuid4())
    cols = ", ".join(columns)
    marks = ",".join("?" * len(columns))
    cur.executemany(
        f"INSERT INTO bronze.{table} (batch_id, batch_hash, dwh_source_file, {cols}) VALUES (?,?,?,{marks})",
        [(batch_id, digest, path.name, *[(r.get(c) or "").strip() or None for c in columns]) for r in rows],
    )


def main():
    """Run all loads in one transaction: all succeed and commit, or any error rolls back everything. --dry-run skips the DB."""
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true", help="show what would load, no DB connection")
    args = ap.parse_args()
    load_env()

    conn = None if args.dry_run else connect()
    cur = conn.cursor() if conn else None
    try:
        load_cuaca(cur, args.dry_run)
        load_peringatan(cur, args.dry_run)
        load_wilayah(cur, args.dry_run)
        load_manual(cur, args.dry_run, "manual_route_point",
                    ["seq", "role", "name", "adm4", "kelurahan", "kecamatan", "kota"])
        load_manual(cur, args.dry_run, "manual_decision_rule",
                    ["rule_id", "condition", "threshold", "decision", "note"])
        if conn:
            conn.commit()  # all-or-nothing: one bad file rolls the whole run back
    except Exception:
        if conn:
            conn.rollback()
        raise
    finally:
        if conn:
            conn.close()


if __name__ == "__main__":
    main()
