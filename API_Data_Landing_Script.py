# Fetch location, weather forecast and early warning data from apiindonesia.id
# Output: Landing/<name>_YYYYMMDD_HHMMSS.csv (lokasi, cuaca, peringatan_dini)

import os
import requests
import pandas as pd
from dotenv import load_dotenv
from pathlib import Path
from datetime import datetime

load_dotenv()
APIKEY = os.environ["APIKEY"]

headers = {"x-api-key": APIKEY}
landing = Path(__file__).parent / "Landing"
# File names use the extraction time so older files are not overwritten
timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")

# 1. Weather location search API
# Definition: Searches by name for villages or cities that have weather forecast data. Returns a list of adm4 codes for use in the forecast endpoint.
# Query Parameter: q = village or city name (mandatory)
r = requests.get(
    "https://use.apiindonesia.id/api/v1/cuaca/search",
    params={"q": "jakarta"},
    headers=headers,
    timeout=30  # stop if the server does not respond within 30 seconds
)
r.raise_for_status()  # stop on an API error so it is not saved
df = pd.json_normalize(r.json()["data"])  # only the "data" key is used
df.to_csv(landing / f"lokasi_{timestamp}.csv", index=False)

# 2. Village weather forecast API
# Definition: Returns a 3-day weather forecast for one village.
# Query Parameter: adm4 = village code, or kabupaten_id = regency/city code
r = requests.get(
    "https://use.apiindonesia.id/api/v1/cuaca",
    params={"adm4": "32.73.01.1001"},
    headers=headers,
    timeout=30
)
r.raise_for_status()
df = pd.json_normalize(r.json()["data"])
df.to_csv(landing / f"cuaca_{timestamp}.csv", index=False)

# 3. Weather early warning API
# Definition: Returns all active extreme weather warnings from BMKG.
# Query Parameter: provinsi = province name (filter)
r = requests.get(
    "https://use.apiindonesia.id/api/v1/peringatan-dini",
    params={"provinsi": "Jawa Barat"},
    headers=headers,
    timeout=30
)
r.raise_for_status()
df = pd.json_normalize(r.json()["data"])
df.to_csv(landing / f"peringatan_dini_{timestamp}.csv", index=False)
