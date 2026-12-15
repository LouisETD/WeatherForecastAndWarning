# Landing: pull raw data straight from BMKG plus the wilayah reference CSV.
# Files are saved as-is (no transformation). UTC timestamp in every file name.
#
# Output in Landing/:
#   bmkg_cuaca_<adm4>_<ts>.json           forecast per route point (3 days, 3-hourly)
#   bmkg_peringatan_dini_rss_<ts>.xml     active early warning feed (RSS)
#   bmkg_peringatan_dini_cap_<id>_<ts>.xml  CAP detail for warnings in WARNING_REGIONS
#   ref_wilayah_<ts>.csv                  kode,nama rows for Jakarta + Kota Tangerang
#
# Data source: BMKG (must be credited on the dashboard).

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
ROUTE_FILE = BASE_DIR / "config" / "route_point.csv"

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

TS = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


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


def save(name, content):
    path = LANDING / name
    path.write_bytes(content)
    print(f"saved {path.name} ({len(content)} bytes)")


def read_route_adm4():
    with open(ROUTE_FILE, newline="", encoding="utf-8") as f:
        rows = list(csv.DictReader(f))
    codes = []
    for row in rows:
        code = row["adm4"].strip()
        if code and code not in codes:
            codes.append(code)
    return codes


def land_forecast(session):
    for adm4 in read_route_adm4():
        r = fetch(session, FORECAST_URL, params={"adm4": adm4})
        save(f"bmkg_cuaca_{adm4}_{TS}.json", r.content)


def land_warnings(session):
    r = fetch(session, WARNING_RSS_URL)
    save(f"bmkg_peringatan_dini_rss_{TS}.xml", r.content)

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
        save(f"bmkg_peringatan_dini_cap_{cap_id}_{TS}.xml", cap.content)


def land_wilayah(session):
    r = fetch(session, WILAYAH_URL)
    lines = r.content.decode("utf-8").splitlines()
    kept = [
        ln for ln in lines
        if ln.split(",", 1)[0].startswith(WILAYAH_PREFIXES)
    ]
    if not kept:
        raise RuntimeError("wilayah CSV has no Jakarta/Tangerang rows, source format changed?")
    save(f"ref_wilayah_{TS}.csv", ("kode,nama\n" + "\n".join(kept) + "\n").encode("utf-8"))


def main():
    LANDING.mkdir(exist_ok=True)
    session = make_session()
    land_forecast(session)
    land_warnings(session)
    land_wilayah(session)


if __name__ == "__main__":
    main()
