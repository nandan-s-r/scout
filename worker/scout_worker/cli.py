import argparse
import json
import os
import sqlite3
import sys
import time
from datetime import UTC, datetime
from pathlib import Path

import httpx

from .collectors.catalog import source_readiness
from .collectors.registry import load_sources
from .control_client import ControlClient, ControlError, GatewayError
from .retrieval.cache import refresh_timestamp, source_refresh_time
from .doctor import diagnose
from .runner import poll_once, run_once


def poll_queue(client, sources, cache_path, *, sleep=time.sleep):
    backoff = 5
    while True:
        retrying = False
        try:
            state, wait = poll_once(client, sources, cache_path=cache_path)
            # A successful queue check resets transport-error backoff, including
            # an empty queue. Honor the server's normal polling interval.
            backoff = 5
        except httpx.TransportError:
            retrying = True
            state = "control endpoint unreachable"
            wait = backoff
        except GatewayError as exc:
            retrying = True
            state = str(exc)
            wait = max(backoff, exc.retry_after_seconds)
        except ControlError as exc:
            if not exc.error.retryable or exc.error.code not in {"rate_limited", "unavailable"}:
                raise
            retrying = True
            state = exc.error.code
            wait = max(backoff, exc.error.retry_after_seconds or 0)
        print(state, flush=True)
        # Finished jobs continue immediately; only failed requests back off.
        if wait:
            sleep(max(wait, backoff))
            if retrying:
                backoff = min(max(backoff, min(wait, 300)) * 2, 300)
        else:
            backoff = 5


def main():
    parser = argparse.ArgumentParser(description="Run Scout research jobs from the cloud queue")
    parser.add_argument(
        "command",
        choices=["run", "check-source", "doctor", "export-local-diagnostics"],
        nargs="?",
        help="Poll for jobs or inspect a source locally",
    )
    parser.add_argument("source_id", nargs="?", help="Registered source ID for check-source")
    parser.add_argument("--once", action="store_true", help="Claim at most one job and exit")
    parser.add_argument("--sources", type=Path, default=Path("config/sources"))
    parser.add_argument("--cache", type=Path, help="Path to the private local observation database")
    args = parser.parse_args()
    if args.command in {"doctor", "export-local-diagnostics"}:
        if args.source_id or args.once:
            parser.error(f"Use {args.command} with optional --sources and --cache paths")
        report = diagnose(
            args.sources,
            args.cache or Path.home() / ".scout" / "observations.sqlite3",
            os.environ.get("SCOUT_CONTROL_URL", ""),
            os.environ.get("SCOUT_WORKER_TOKEN", ""),
        )
        if args.command == "export-local-diagnostics":
            report["enabled_listing_count"] = len(report.pop("enabled_listing_sources", []))
            report["enabled_company_page_count"] = len(report.pop("enabled_company_pages", []))
            report["generated_at"] = datetime.now(UTC).isoformat()
            report["schema_version"] = 1
        print(json.dumps(report, indent=2))
        if report["errors"]:
            parser.exit(1)
        return
    if args.command == "check-source":
        if not args.source_id or args.once:
            parser.error("Use check-source SOURCE_ID")
        source = load_sources(args.sources).get(args.source_id)
        if source is None:
            parser.error(f"Unknown source {args.source_id}")
        path = args.cache or Path.home() / ".scout" / "observations.sqlite3"
        try:
            refresh = source_refresh_time(path, source)
        except sqlite3.Error:
            parser.exit(1, "Could not read the source refresh ledger\n")
        status = source_readiness(source)
        if status == "ready" and refresh > time.time():
            status = "cooldown"
        print(
            json.dumps(
                {
                    "source_id": source.id,
                    "status": status,
                    "terms": source.terms_decision,
                    "robots": source.robots_decision,
                    "retention": source.permitted_retention,
                    "next_refresh_at": refresh_timestamp(refresh)
                    if status == "cooldown"
                    else None,
                }
            )
        )
        return
    if args.source_id:
        parser.error("Only check-source accepts a source ID")
    endpoint = os.environ.get("SCOUT_CONTROL_URL")
    token = os.environ.get("SCOUT_WORKER_TOKEN")
    if not endpoint or not token:
        parser.error("Set SCOUT_CONTROL_URL and SCOUT_WORKER_TOKEN")
    try:
        with ControlClient(endpoint, token) as client:
            if args.command == "run" and not args.once:
                poll_queue(client, args.sources, args.cache)
            else:
                print(run_once(client, args.sources, cache_path=args.cache))
    except ControlError as exc:
        parser.exit(1, f"Worker control rejected the operation: {exc}\n")
    except GatewayError as exc:
        parser.exit(1, f"{exc}\n")
    except httpx.TransportError:
        parser.exit(1, "Worker control is unreachable\n")
    except KeyboardInterrupt:
        print("Worker stopped", file=sys.stderr)


if __name__ == "__main__":
    main()
