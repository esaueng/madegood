#!/usr/bin/env python3
"""Prepare a static site preview upload without interpreting a PR's configuration.

The untrusted pull_request build uploads site/public as an artifact. The trusted
publisher (preview-publish.yml, running main's copy of this script) unpacks it as plain
files, refuses anything but the site's file types, and writes the Wrangler config itself
from main's site/wrangler.jsonc: an assets-only Worker named madegood-site-preview, with
no code, bindings, routes or account ID. The artifact can supply neither the config nor
Wrangler flags.

Usage: prepare-preview.py <artifact.zip> <output folder>
"""

from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import json
from pathlib import Path
import re
import shutil
import stat
import sys
from zipfile import BadZipFile, ZipFile


ROOT = Path(__file__).resolve().parents[1]
PREVIEW_NAME = "madegood-site-preview"
PORTABLE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*")
SITE_SUFFIXES = {".html", ".css", ".svg", ".png", ".webp", ".jpg", ".ico", ".txt"}
# Cloudflare reads _headers at the site root; no other control file (_redirects,
# _worker.js, .assetsignore) is accepted.
CONTROL_FILES = {"_headers"}
MAX_FILES = 500
MAX_TOTAL_BYTES = 64 * 1024 * 1024
REQUIRED_FILES = {"index.html", "privacy.html", "support.html"}


def site_config_checker():
    """scripts/check-site-config, loaded as a module from the trusted checkout."""
    loader = SourceFileLoader("check_site_config", str(ROOT / "scripts/check-site-config"))
    module = module_from_spec(spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module


def allowed(name: str) -> bool:
    parts = name.split("/")
    if any(part in {"node_modules", "__pycache__"} for part in parts):
        return False
    if name in CONTROL_FILES:
        return True
    return all(PORTABLE_NAME.fullmatch(part) for part in parts) and Path(name).suffix in SITE_SUFFIXES


def unpack_preview(archive: Path, destination: Path) -> None:
    with ZipFile(archive) as bundle:
        entries = bundle.infolist()
        if len(entries) > MAX_FILES or sum(entry.file_size for entry in entries) > MAX_TOTAL_BYTES:
            raise ValueError("preview archive exceeds the size or file count limit")
        files = {}
        for entry in entries:
            name = entry.orig_filename.removesuffix("/")
            mode = stat.S_IFMT(entry.external_attr >> 16)
            if entry.is_dir():
                if mode in {0, stat.S_IFDIR} and all(PORTABLE_NAME.fullmatch(p) for p in name.split("/")):
                    continue
                raise ValueError("unexpected preview archive directory")
            if mode not in {0, stat.S_IFREG}:
                raise ValueError("preview archive must contain regular files")
            if not allowed(name):
                raise ValueError("unexpected file in preview archive")
            if name in files:
                raise ValueError("duplicate preview archive entry")
            files[name] = entry

        if not REQUIRED_FILES <= files.keys():
            raise ValueError("preview archive is missing a site page")

        destination.mkdir(mode=0o700)
        public = destination / "public"
        for name, entry in files.items():
            target = public / name
            target.parent.mkdir(parents=True, exist_ok=True)
            with bundle.open(entry) as source, target.open("xb") as output:
                shutil.copyfileobj(source, output)


def write_config(destination: Path) -> None:
    checker = site_config_checker()
    source = checker.load(ROOT / "site/wrangler.jsonc")
    if checker.problems(source):
        raise ValueError("site/wrangler.jsonc is not an assets-only site config")
    config = {
        "name": PREVIEW_NAME,
        "compatibility_date": source["compatibility_date"],
        "workers_dev": True,
        "preview_urls": True,
        "observability": {"enabled": False},
        "logpush": False,
        "assets": {**source["assets"], "directory": "public"},
    }
    path = destination / "wrangler.json"
    path.write_text(json.dumps(config, indent=2) + "\n")


if __name__ == "__main__":
    archive_path, output_dir = map(Path, sys.argv[1:])
    try:
        unpack_preview(archive_path, output_dir)
        write_config(output_dir)
    except (BadZipFile, OSError, ValueError, KeyError):
        sys.exit("Could not prepare the preview artifact or its trusted configuration.")
