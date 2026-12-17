#!/usr/bin/env python3
"""Times every dashboard page that reads reports, one request at a time.

    dashboard_times.py --url http://127.0.0.1:8080 --session <cookie value> --app <app id> [--signature <sha>]

Prints one JSON line per page: status, seconds, bytes. The session is the
value of the debris_session cookie of a signed-in browser (or, on a throwaway
database, a row inserted into _fluent_sessions). Standard library only.
"""
import argparse
import http.client
import json
import time
from urllib.parse import urlsplit


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--url", required=True)
    parser.add_argument("--session", required=True)
    parser.add_argument("--app", required=True)
    parser.add_argument("--signature")
    parser.add_argument("--timeout", type=float, default=300)
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--only", help="comma-separated page names")
    args = parser.parse_args()
    pages = {
        "overview": "/dashboard",
        "app overview": f"/dashboard?app={args.app}",
        "crashes": f"/dashboard/crashes?app={args.app}",
        "crash search": f"/dashboard/crashes?app={args.app}&q=nomatch",
        "groups": f"/dashboard/groups?app={args.app}",
        "group search": f"/dashboard/groups?app={args.app}&q=NewsApp",
        "versions": f"/dashboard/apps/{args.app}/versions",
        "metrics": f"/dashboard/apps/{args.app}/metrics",
        "digest": "/dashboard/digest",
        "apps": "/dashboard/apps",
        "ops": "/dashboard/ops",
    }
    if args.signature:
        pages["group detail"] = f"/dashboard/groups/{args.signature}?app={args.app}"
    if args.only:
        pages = {name: pages[name] for name in args.only.split(",")}
    parts = urlsplit(args.url)
    for name, path in pages.items():
        for attempt in range(args.repeat):
            start = time.perf_counter()
            try:
                conn = http.client.HTTPConnection(parts.hostname, parts.port or 80, timeout=args.timeout)
                conn.request("GET", path, headers={"Cookie": f"debris_session={args.session}"})
                response = conn.getresponse()
                status, size = response.status, len(response.read())
                conn.close()
            except Exception as error:
                status, size = type(error).__name__, 0
            print(json.dumps({"page": name, "run": attempt + 1, "status": status,
                              "seconds": round(time.perf_counter() - start, 3), "bytes": size}), flush=True)


if __name__ == "__main__":
    main()
