"""Save Elia's near-real-time Belgian solar forecast before Elia overwrites it.

Elia replaces the forecast in place and no archive keeps the old versions, so a
timer runs this every hour. Each capture becomes one new file, never changed or
deleted: raw/<UTC time>.json.gz. Its first line is a JSON object about the
capture; everything after that line is the response body, byte for byte.

last-good is touched after a capture that passes the check. Its age is what the
EliaForecastStale alert looks at.
"""

import gzip
import http.client
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

# An export returns every matching row in one response; /records stops at 100.
# Without a select it returns every field, also ones Elia adds later.
URL = "https://opendata.elia.be/api/explore/v2.1/catalog/datasets/ods210/exports/json?" + urllib.parse.urlencode(
    {
        "where": 'region="Belgium" and gridconnectiontype="Total" and datetime>=now(hours=-6)',
        "order_by": "datetime",
        "timezone": "UTC",
    }
)
FIELDS = {"datetime", "measured", "monitoredcapacity"} | {
    prefix + suffix
    for prefix in ("mostrecent", "dayahead11h", "dayahead")
    for suffix in ("forecast", "confidence10", "confidence90")
}
# Elia forecasts to the end of the tenth day ahead, in quarter-hours. While it
# reloads the dataset, for up to a minute just after every fifth minute
# (xx:00, xx:05, ...), an export lacks part of the rows.
STEP = timedelta(minutes=15)
HORIZON = timedelta(days=9)
# Seconds before each attempt. From a start at xx:12 all of them stay clear of the
# reloads and well inside the hour.
WAITS = (0, 60, 300, 600)


def utcnow():
    return datetime.now(timezone.utc)


def save(raw, captured, server_date, url, body):
    """Write one capture, through a temporary file. Refuses to replace a file."""
    path = raw / f"{captured:%Y-%m-%dT%H%M%SZ}.json.gz"
    if path.exists():
        raise FileExistsError(path)
    about = {"captured_at": captured.isoformat(), "server_date": server_date, "url": url}
    tmp = path.with_name(f".{path.name}.tmp")
    with open(tmp, "wb") as f:
        f.write(gzip.compress(json.dumps(about).encode() + b"\n" + body))
        f.flush()
        os.fsync(f.fileno())
    os.rename(tmp, path)
    return path


def problem(body, captured):
    """What is wrong with a response, or None."""
    try:
        rows = json.loads(body)
    except ValueError as error:
        return f"not JSON: {error}"
    if not isinstance(rows, list) or not rows or not all(isinstance(row, dict) for row in rows):
        return "not a non-empty list of rows"
    missing = {field for row in rows for field in FIELDS - row.keys()}
    if missing:
        return f"fields missing: {', '.join(sorted(missing))}"
    times = [datetime.fromisoformat(row["datetime"]) for row in rows]
    if any(later - earlier != STEP for earlier, later in zip(times, times[1:])):
        return "rows missing in between"
    if times[-1] - captured < HORIZON:
        return f"rows end at {times[-1]:%Y-%m-%d %H:%M} UTC"
    if any(row["mostrecentforecast"] is None for row, at in zip(rows, times) if at > captured):
        return "a future row has no forecast"
    return None


def capture(root):
    """One attempt. Returns what is wrong with the stored response, or None."""
    request = urllib.request.Request(URL, headers={"User-Agent": "forecast-archiver"})
    with urllib.request.urlopen(request, timeout=60) as response:
        body = response.read()
        server_date = response.headers["Date"]
    captured = utcnow()
    path = save(root / "raw", captured, server_date, URL, body)
    wrong = problem(body, captured)
    if wrong:
        return f"{path.name}: {wrong}"
    (root / "last-good").touch()
    print(f"Saved {path.name}, {path.stat().st_size} bytes")
    return None


def main(root):
    wrong = None
    for wait in WAITS:
        time.sleep(wait)
        try:
            wrong = capture(root)
        except (urllib.error.URLError, TimeoutError, ConnectionError, http.client.HTTPException) as error:
            # Elia or the network is down. EliaForecastStale alerts if it lasts.
            print(f"No response: {error!r}", file=sys.stderr)
            continue
        if not wrong:
            return
        print(f"Wrong response, saved as {wrong}", file=sys.stderr)
    if wrong:
        sys.exit(1)  # the failed unit alerts through Prometheus


if __name__ == "__main__":
    main(Path(sys.argv[1]))
