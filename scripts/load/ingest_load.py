#!/usr/bin/env python3
"""Load generator for Debris's ingest endpoints.

Each request is one device's daily upload, built from the contract's own
fixtures (Spec/fixtures): metrics/full.json without the opt-in resource tier,
and, for a share of devices, reports/crash.json with its stack grown to a
realistic size. Every request gets fresh report IDs and an install token, so
nothing is a duplicate.

    ingest_load.py --url http://127.0.0.1:8080 --key dbr_... --bundle-id com.example.demo \
        --connections 64 --duration 20                # as fast as it will go
    ingest_load.py ... --rate 500                     # open loop, 500 uploads/s

With --rate, latency counts from when the upload was due, so a stalled server
shows up as latency rather than as fewer requests. Standard library only.
Never point it at a real deployment: it stores junk reports in the key's app.
"""
import argparse
import asyncio
import collections
import copy
import datetime
import json
import multiprocessing
import os
import pathlib
import random
import time
from urllib.parse import urlsplit

FIXTURES = pathlib.Path(__file__).resolve().parents[2] / "Spec" / "fixtures"
RESOURCE_TIER = ("cpuInstructionsCount", "cpuTimeSeconds", "gpuTimeSeconds", "metalFrameRate",
                 "peakMemoryBytes", "suspendedMemoryBytes")


def fixture(name, bundle_id):
    body = json.loads((FIXTURES / name).read_text())
    today = datetime.datetime.now(datetime.timezone.utc).date()
    for report in body["reports"]:
        report["appBundleID"] = bundle_id
        report["windowStart"] = f"{today - datetime.timedelta(days=1)}T00:00:00.000Z"
        report["windowEnd"] = f"{today}T00:00:00.000Z"
        report["reportID"] = "@REPORT@"
        report["installToken"] = "@TOKEN@"
        report.pop("sampleRate", None)
    return body


def metrics_body(bundle_id):
    body = fixture("metrics/full.json", bundle_id)
    for key in RESOURCE_TIER:
        body["reports"][0]["metrics"].pop(key, None)
    return body


def crash_body(bundle_id, frames, rng):
    """reports/crash.json with 16-deep threads added up to `frames` frames."""
    body = fixture("reports/crash.json", bundle_id)
    tree = body["reports"][0]["diagnostics"][0]["callStackTree"]
    binaries = list(tree["binaryInfo"])
    have = sum(len(t["frames"]) for t in tree["threads"])
    while have < frames:
        depth = min(16, frames - have)
        tree["threads"].append({"frames": [
            {"binaryUUID": rng.choice(binaries), "depth": d,
             "offsetIntoBinaryTextSegment": rng.randrange(20_000_000)} for d in range(depth)]})
        have += depth
    return body


class Upload:
    """A request with holes for the report ID and install token."""

    def __init__(self, path, body, host, key):
        text = json.dumps(body, separators=(",", ":"))
        size = len(text) + 2 * 36 - len("@REPORT@") - len("@TOKEN@")
        head = (f"POST {path} HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\n"
                f"X-API-Key: {key}\r\nContent-Length: {size}\r\n\r\n")
        token_at, report_at = text.index("@TOKEN@"), text.index("@REPORT@")
        assert token_at < report_at
        self.parts = ((head + text[:token_at]).encode(),
                      text[token_at + 7:report_at].encode(), text[report_at + 8:].encode())

    def render(self):
        raw = os.urandom(32).hex()
        def uid(h):
            return f"{h[:8]}-{h[8:12]}-4{h[13:16]}-8{h[17:20]}-{h[20:32]}".encode()
        a, b, c = self.parts
        return b"".join((a, uid(raw[:32]), b, uid(raw[32:]), c))


async def exchange(conn, host, port, payload, timeout):
    """Sends one request on a kept-alive connection; returns (status, conn)."""
    if conn is None:
        conn = await asyncio.wait_for(asyncio.open_connection(host, port), timeout)
    reader, writer = conn
    writer.write(payload)
    head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout)
    status = int(head[9:12])
    length = 0
    for line in head.split(b"\r\n")[1:]:
        if line[:15].lower() == b"content-length:":
            length = int(line[15:])
    if length:
        await asyncio.wait_for(reader.readexactly(length), timeout)
    if b"connection: close" in head.lower():
        writer.close()
        conn = None
    return status, conn


async def run_worker(args, seed):
    rng = random.Random(seed)
    parts = urlsplit(args.url)
    host, port = parts.hostname, parts.port or 80
    keys = args.key.split(",")
    bundles = args.bundle_id.split(",")
    uploads = [(Upload("/api/v1/metrics", metrics_body(b), host, k),
                Upload("/api/v1/reports", crash_body(b, args.frames, rng), host, k))
               for k, b in zip(keys, bundles)]
    statuses, latencies, bytes_sent = collections.Counter(), [], 0
    start = time.perf_counter()
    stop = start + args.duration
    queue = asyncio.Queue()

    async def send_one(conn, due):
        nonlocal bytes_sent
        pair = rng.choice(uploads)
        payload = pair[rng.random() < args.crash_share].render()
        bytes_sent += len(payload)
        try:
            status, conn = await exchange(conn, host, port, payload, args.timeout)
        except Exception as error:  # a refused, reset or timed-out upload is a result
            status = type(error).__name__
            if conn:
                conn[1].close()
            conn = None
        statuses[status] += 1
        latencies.append(time.perf_counter() - due)
        if args.reconnect and conn:
            conn[1].close()
            conn = None
        return conn

    async def closed_loop():
        conn = None
        while time.perf_counter() < stop:
            conn = await send_one(conn, time.perf_counter())

    async def open_loop_sender():
        conn = None
        while (due := await queue.get()) is not None:
            conn = await send_one(conn, due)

    senders = max(1, args.connections // args.processes)
    if args.rate:
        tasks = [asyncio.create_task(open_loop_sender()) for _ in range(senders)]
        due, rate = time.perf_counter(), args.rate / args.processes
        while due < stop:
            due += rng.expovariate(rate)
            delay = due - time.perf_counter()
            if delay > 0:
                await asyncio.sleep(delay)
            queue.put_nowait(due)
        for _ in tasks:
            queue.put_nowait(None)
        await asyncio.gather(*tasks)
    else:
        await asyncio.gather(*(closed_loop() for _ in range(senders)))
    return statuses, latencies, bytes_sent, time.perf_counter() - start


def worker(args, seed, results):
    results.put(asyncio.run(run_worker(args, seed)))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--url", required=True)
    parser.add_argument("--key", required=True, help="ingest key; comma-separated for several apps")
    parser.add_argument("--bundle-id", required=True, help="comma-separated, in the keys' order")
    parser.add_argument("--connections", type=int, default=64)
    parser.add_argument("--processes", type=int, default=4)
    parser.add_argument("--duration", type=float, default=15)
    parser.add_argument("--rate", type=float, help="uploads per second, open loop")
    parser.add_argument("--crash-share", type=float, default=0.05, help="uploads that are a diagnostic")
    parser.add_argument("--frames", type=int, default=400, help="frames in a diagnostic's stack")
    parser.add_argument("--timeout", type=float, default=30)
    parser.add_argument("--reconnect", action="store_true", help="a new connection per upload, like real devices")
    parser.add_argument("--label", default="")
    args = parser.parse_args()

    results = multiprocessing.Queue()
    processes = [multiprocessing.Process(target=worker, args=(args, n, results)) for n in range(args.processes)]
    for p in processes:
        p.start()
    statuses, latencies, sent, elapsed = collections.Counter(), [], 0, 0.0
    for _ in processes:
        s, l, b, e = results.get()
        statuses += s
        latencies += l
        sent += b
        elapsed = max(elapsed, e)
    for p in processes:
        p.join()
    latencies.sort()

    def pct(q):
        return round(latencies[min(len(latencies) - 1, int(q * len(latencies)))] * 1000, 1)
    print(json.dumps({
        "label": args.label, "connections": args.connections, "rate": args.rate,
        "uploads": len(latencies), "accepted_per_s": round(statuses[202] / elapsed),
        "statuses": {str(k): v for k, v in statuses.most_common()},
        "ms": {"p50": pct(.5), "p95": pct(.95), "p99": pct(.99), "max": pct(1)},
        "mb_per_s": round(sent / elapsed / 1e6, 1)}))


if __name__ == "__main__":
    main()
