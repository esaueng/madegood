#!/usr/bin/env python3
"""Prepare Worker upload data without interpreting a PR's deployment configuration."""

import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
from uuid import UUID
from zipfile import BadZipFile, ZipFile


ROOT = Path(__file__).resolve().parents[1]
PORTABLE_NAME = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*")
WORKER_SUFFIXES = {".js", ".mjs", ".wasm", ".bin"}
MAX_FILES = 2_000
MAX_TOTAL_BYTES = 128 * 1024 * 1024
REQUIRED_FILES = {"madegood/index.js", "client/index.html"}


def unpack_preview(archive: Path, destination: Path) -> None:
    with ZipFile(archive) as bundle:
        entries = bundle.infolist()
        if len(entries) > MAX_FILES or sum(entry.file_size for entry in entries) > MAX_TOTAL_BYTES:
            raise ValueError("preview archive exceeds the size or file count limit")
        files = {}
        for entry in entries:
            name = entry.orig_filename.removesuffix("/")
            parts = name.split("/")
            mode = stat.S_IFMT(entry.external_attr >> 16)
            if (
                parts[0] not in {"client", "madegood"}
                or any(not PORTABLE_NAME.fullmatch(part) for part in parts)
                or any(part in {"node_modules", "__pycache__"} for part in parts)
            ):
                raise ValueError("unexpected preview archive path")
            if entry.is_dir() and mode in {0, stat.S_IFDIR}:
                continue
            if len(parts) < 2 or mode not in {0, stat.S_IFREG} or entry.is_dir():
                raise ValueError("preview archive must contain regular files")
            if parts[0] == "madegood" and Path(name).suffix not in WORKER_SUFFIXES:
                raise ValueError("unexpected file in Worker bundle")
            if name in files:
                raise ValueError("duplicate preview archive entry")
            files[name] = entry

        if not REQUIRED_FILES <= files.keys():
            raise ValueError("preview archive is missing the Worker or client entry point")

        destination.mkdir(mode=0o700)
        for name, entry in files.items():
            target = destination / name
            target.parent.mkdir(parents=True, exist_ok=True)
            with bundle.open(entry) as source, target.open("xb") as output:
                shutil.copyfileobj(source, output)


def write_config(destination: Path) -> None:
    staging_id = UUID(os.environ.get("D1_PREVIEW_DATABASE_ID", ""))
    production_id = UUID(os.environ.get("D1_PRODUCTION_DATABASE_ID", ""))
    if staging_id == production_id:
        raise ValueError("preview database must differ from the production database")

    # This checked-in JSONC uses full-line comments. Read it from the publisher's
    # trusted checkout. An archive can supply neither this file nor Wrangler flags.
    lines = (ROOT / "web/wrangler.jsonc").read_text().splitlines()
    source = json.loads("\n".join(line for line in lines if not line.lstrip().startswith("//")))
    preview = source["env"]["preview"]
    config = {
        "name": "madegood-preview",
        "main": "madegood/index.js",
        "base_dir": "madegood",
        "no_bundle": True,
        "compatibility_date": source["compatibility_date"],
        "compatibility_flags": source["compatibility_flags"],
        "workers_dev": True,
        "preview_urls": True,
        "observability": {"enabled": False},
        "logpush": False,
        "assets": {**source["assets"], "directory": "client"},
        "vars": preview["vars"],
        "d1_databases": preview["d1_databases"],
        "r2_buckets": preview["r2_buckets"],
        "ratelimits": preview["ratelimits"],
        "rules": [
            {"type": "ESModule", "globs": ["**/*.js", "**/*.mjs"]},
            {"type": "CompiledWasm", "globs": ["**/*.wasm"], "fallthrough": False},
            {"type": "Data", "globs": ["**/*.bin"], "fallthrough": False},
        ],
    }
    path = destination / "wrangler.json"
    path.write_text(json.dumps(config, indent=2) + "\n")
    subprocess.run([ROOT / "scripts/cloudflare-config", "--environment", "preview", path], check=True)


if __name__ == "__main__":
    archive_path, output_dir = map(Path, sys.argv[1:])
    try:
        unpack_preview(archive_path, output_dir)
        write_config(output_dir)
    except (BadZipFile, OSError, ValueError, subprocess.CalledProcessError):
        sys.exit("Could not prepare the preview artifact or its trusted configuration.")
