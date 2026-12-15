# Landing: pull all raw data in one run and save it as-is (no transformation).
# Output: Landing/<source>/<entity>/<yyyy-mm-dd>/<source>_<entity>_<yyyymmddThhmmssZ>.<ext>
# Date folder and file name stamp are both the UTC pull time.
#
#   bmkg_cuaca            Landing/bmkg/cuaca/            bmkg_cuaca_<adm4>_<ts>.json       forecast per route point
#   bmkg_peringatan_dini  Landing/bmkg/peringatan_dini/  bmkg_peringatan_dini_rss_<ts>.xml, ..._cap_<cap_id>_<ts>.xml
#   kaggle_wilayah        Landing/kaggle/wilayah/        kaggle_wilayah_<ts>.csv           Jakarta + Kota Tangerang rows
#   manual_route_point    Landing/manual/route_point/    manual_route_point_<ts>.csv       copy of config/route_point.csv
#   manual_decision_rule  Landing/manual/decision_rule/  manual_decision_rule_<ts>.csv     copy of config/decision_rule.csv
#
# Usage: python Landing_Extract_Script.py                  (all five)
#        python Landing_Extract_Script.py bmkg_cuaca       (only the named entities, e.g. for one Airflow DAG)
# Data source: BMKG (must be credited on the dashboard).

import argparse
import csv
import re
import time
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from pathlib import Path

import requests
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry

BASE_DIR = Path(__file__).parent
LANDING = BASE_DIR / "Landing"
CONFIG = BASE_DIR / "config"

# BMKG endpoints. The forecast URL redirects (301) to www.bmkg.go.id; requests follows it.
FORECAST_URL = "https://api.bmkg.go.id/publik/prakiraan-cuaca"
WARNING_RSS_URL = "https://www.bmkg.go.id/alerts/nowcast/id"

# Reference CSV (Kepmendagri 2022, columns: kode,nama, no header, all Indonesia)
WILAYAH_URL = (
    "https://raw.githubusercontent.com/Tooya12/Kode-Wilayah-Indonesia/"
    "main/dist/kepmendagri-2022.csv"
)
WILAYAH_PREFIXES = ("31", "36.71")  # DKI Jakarta, Kota Tangerang (origin Petir is here)

# Keep only warnings whose RSS title/description mention these regions
WARNING_REGIONS = ("jakarta", "banten")

TIMEOUT = 30  # seconds
PAUSE = 1.0   # seconds between BMKG calls (limit is 60 req/min per IP)

NOW = datetime.now(timezone.utc)
TS = NOW.strftime("%Y%m%dT%H%M%SZ")
DAY = NOW.strftime("%Y-%m-%d")


def make_session():
    session = requests.Session()
    retry = Retry(
        total=4,
        backoff_factor=2,  # 2s, 4s, 8s, 16s
        status_forcelist=(429, 500, 502, 503, 504),
        allowed_methods=("GET",),
    )
    session.mount("https://", HTTPAdapter(max_retries=retry))
    return session


def fetch(session, url, **kwargs):
    r = session.get(url, timeout=TIMEOUT, **kwargs)
    r.raise_for_status()  # stop on an error so nothing empty/bad is saved
    time.sleep(PAUSE)
    return r


def save(source, entity, name, content):
    """Write one file under Landing/<source>/<entity>/<yyyy-mm-dd>/. The UTC stamp in the name keeps every pull."""
    folder = LANDING / source / entity / DAY
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / name
    path.write_bytes(content)
    print(f"saved {path.relative_to(BASE_DIR)} ({len(content)} bytes)")


def read_route_adm4():
    with open(CONFIG / "route_point.csv", newline="", encoding="utf-8") as f:
        rows = list(csv.DictReader(f))
    codes = []
    for row in rows:
        code = row["adm4"].strip()
        if code and code not in codes:
            codes.append(code)
    return codes


def land_bmkg_cuaca(session):
    for adm4 in read_route_adm4():
        r = fetch(session, FORECAST_URL, params={"adm4": adm4})
        save("bmkg", "cuaca", f"bmkg_cuaca_{adm4}_{TS}.json", r.content)


def land_bmkg_peringatan_dini(session):
    r = fetch(session, WARNING_RSS_URL)
    save("bmkg", "peringatan_dini", f"bmkg_peringatan_dini_rss_{TS}.xml", r.content)

    root = ET.fromstring(r.content)
    for item in root.iter("item"):
        text = f"{item.findtext('title', '')} {item.findtext('description', '')}".lower()
        if not any(region in text for region in WARNING_REGIONS):
            continue
        link = (item.findtext("link") or "").strip()
        if not link:
            continue
        cap_id = re.sub(r"_alert\.xml$", "", link.rsplit("/", 1)[-1])
        cap = fetch(session, link)
        save("bmkg", "peringatan_dini", f"bmkg_peringatan_dini_cap_{cap_id}_{TS}.xml", cap.content)


def land_kaggle_wilayah(session):
    r = fetch(session, WILAYAH_URL)
    lines = r.content.decode("utf-8").splitlines()
    kept = [ln for ln in lines if ln.split(",", 1)[0].startswith(WILAYAH_PREFIXES)]
    if not kept:
        raise RuntimeError("wilayah CSV has no Jakarta/Tangerang rows, source format changed?")
    save("kaggle", "wilayah", f"kaggle_wilayah_{TS}.csv", ("kode,nama\n" + "\n".join(kept) + "\n").encode("utf-8"))


def land_config(entity):
    """Copy config/<entity>.csv into Landing/manual/<entity>/ as-is, one new file per run."""
    save("manual", entity, f"manual_{entity}_{TS}.csv", (CONFIG / f"{entity}.csv").read_bytes())


ENTITIES = {
    "bmkg_cuaca": land_bmkg_cuaca,
    "bmkg_peringatan_dini": land_bmkg_peringatan_dini,
    "kaggle_wilayah": land_kaggle_wilayah,
    "manual_route_point": lambda session: land_config("route_point"),
    "manual_decision_rule": lambda session: land_config("decision_rule"),
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("entities", nargs="*", choices=list(ENTITIES), help="entities to pull (default: all)")
    args = ap.parse_args()

    session = make_session()
    for entity in args.entities or ENTITIES:
        ENTITIES[entity](session)


if __name__ == "__main__":
    main()
