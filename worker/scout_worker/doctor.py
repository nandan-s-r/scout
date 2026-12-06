"""Local pilot-laptop checks. Values from credential configuration stay private."""

import platform
import shutil
import sqlite3
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory

import pycurl
import yaml

from .collectors.catalog import company_page_ready, listing_ready
from .collectors.registry import load_sources
from .control_client import ControlClient
from .retrieval.cache import Cache
from .planner import load_vocabulary


def diagnose(sources_dir: Path, cache_path: Path, endpoint: str, token: str) -> dict:
    errors = []
    report = {
        "os": platform.platform(),
        "architecture": platform.machine(),
        "python": platform.python_version(),
        "curl_tls": pycurl.version_info()[5],
        "sqlite": sqlite3.sqlite_version,
        "errors": errors,
    }
    if not report["curl_tls"]:
        errors.append("The installed curl library lacks TLS support.")
    try:
        sources = load_sources(sources_dir)
        listings = [s.id for s in sources.values() if listing_ready(s)]
        company_pages = [s.id for s in sources.values() if company_page_ready(s)]
        report["enabled_listing_sources"] = listings
        report["enabled_company_pages"] = company_pages
        if not listings and not company_pages:
            errors.append("No permitted listing or company page adapter found in the source directory.")
    except (OSError, ValueError, yaml.YAMLError):
        errors.append("Source configuration could not be loaded.")
    try:
        load_vocabulary(sources_dir.parent / "subthemes.yaml")
    except (OSError, ValueError):
        errors.append("Subtheme vocabulary could not be loaded.")
    try:
        cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        report["free_disk_bytes"] = shutil.disk_usage(cache_path.parent).free
        with TemporaryDirectory(dir=cache_path.parent) as scratch:
            probe = Cache(Path(scratch) / "probe.sqlite3")
            with closing(probe.connect()) as db, db:
                db.execute("CREATE TABLE write_probe (id INTEGER)")
                db.execute("INSERT INTO write_probe VALUES (1)")
        if cache_path.exists():
            with closing(sqlite3.connect(cache_path.resolve().as_uri() + "?mode=rw", uri=True)) as db:
                db.execute("BEGIN IMMEDIATE")
                db.execute("SELECT snapshot_id FROM observations LIMIT 0")
                db.rollback()
    except (sqlite3.Error, OSError):
        errors.append("The observation database or its directory is unavailable for writing.")
    try:
        with ControlClient(endpoint, token):
            pass
    except ValueError:
        errors.append("Configure SCOUT_CONTROL_URL and SCOUT_WORKER_TOKEN for the worker endpoint.")
    return report
