"""Regress the deployment and release credential boundaries."""

from pathlib import Path
import json
import re
import stat
import subprocess
import tempfile
import unittest
from zipfile import ZipFile, ZipInfo


ROOT = Path(__file__).parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
DOCS = ROOT / "docs"


class DeploymentCredentialTests(unittest.TestCase):
    def test_preview_and_production_use_distinct_environment_secrets(self):
        text = (WORKFLOWS / "deploy.yml").read_text()
        publisher = (WORKFLOWS / "preview-publish.yml").read_text()

        self.assertIn("name: preview\n", publisher)
        self.assertEqual(publisher.count("secrets.CLOUDFLARE_PREVIEW_API_TOKEN"), 1)
        self.assertIn("secrets.CLOUDFLARE_PREVIEW_ACCOUNT_ID", publisher)

        self.assertIn("name: production", text)
        self.assertIn("secrets.CLOUDFLARE_PRODUCTION_API_TOKEN", text)
        self.assertIn("secrets.CLOUDFLARE_PRODUCTION_ACCOUNT_ID", text)

        self.assertNotIn("secrets.CLOUDFLARE_API_TOKEN", text)
        self.assertNotIn("secrets.CLOUDFLARE_API_TOKEN", publisher)
        self.assertNotIn("secrets.CLOUDFLARE_PRODUCTION_", publisher)
        self.assertNotIn("secrets.CLOUDFLARE_PREVIEW_API_TOKEN", text)
        self.assertEqual(text.count("secrets.CLOUDFLARE_PRODUCTION_API_TOKEN"), 1)

    def test_pr_build_has_no_cloudflare_credentials(self):
        build = (WORKFLOWS / "preview-build.yml").read_text()
        self.assertIn("\n  pull_request:\n", build)
        self.assertIn("permissions:\n  contents: read\n", build)
        self.assertNotIn("secrets.", build)
        self.assertNotIn("environment:", build)
        self.assertNotIn("wrangler ", build)
        self.assertIn("persist-credentials: false", build)
        # Plain files only: the untrusted build installs and runs nothing.
        self.assertNotIn("pnpm install", build)
        self.assertIn("path: site/public/", build)
        self.assertFalse((WORKFLOWS / "deploy-cleanup.yml").exists())

    def test_publisher_uses_only_trusted_checkout_and_upload_data(self):
        publish = (WORKFLOWS / "preview-publish.yml").read_text()
        self.assertIn("\n  workflow_run:\n    workflows: [Preview build]", publish)
        self.assertIn("github.ref == 'refs/heads/main'", publish)
        self.assertIn("github.event.workflow_run.head_repository.full_name == github.repository", publish)
        self.assertIn("actions/workflows/preview-build.yml", publish)
        self.assertIn(".head.sha == $sha", publish)
        self.assertIn("ref: ${{ github.sha }}", publish)
        self.assertEqual(publish.count("ref: ${{"), 1)
        self.assertNotIn("cache: pnpm", publish)
        self.assertIn("python3 scripts/prepare-preview.py", publish)
        self.assertIn('versions upload --config "$RUNNER_TEMP/preview-package/wrangler.json"', publish)
        self.assertIn('--preview-alias "$alias"', publish)
        self.assertIn("pnpm install --frozen-lockfile --ignore-scripts", publish)
        self.assertNotIn("secrets.CLOUDFLARE_PREVIEW_MIGRATIONS_API_TOKEN", publish)
        self.assertNotIn("wrangler d1 ", publish)
        self.assertNotIn("wrangler deploy", publish)
        self.assertNotIn("secret put", publish)

    def test_ci_does_not_manage_shared_staging_schema(self):
        text = (WORKFLOWS / "deploy.yml").read_text()
        self.assertIn("github.ref == 'refs/heads/main'", text)
        self.assertNotIn("\n  pull_request:", text)
        self.assertNotIn("secrets.D1_PREVIEW_DATABASE_ID", text)
        self.assertNotIn("secrets.CLOUDFLARE_PREVIEW_", text)
        self.assertNotIn("wrangler d1", text)
        self.assertNotIn("--env preview", text)

    def test_deploys_only_the_checked_assets_only_site(self):
        # The old `madegood` Worker holds production data (a Durable Object class, queue
        # consumers, a cron). No workflow may deploy over it, delete it or touch its data.
        deploy = (WORKFLOWS / "deploy.yml").read_text()
        self.assertIn("python3 scripts/check-site-config site/wrangler.jsonc", deploy)
        self.assertLess(deploy.index("scripts/check-site-config"), deploy.index("wrangler deploy"))
        # Wrangler deploys exactly the checked file, not a config it discovers itself (it
        # prefers wrangler.json over wrangler.jsonc).
        self.assertIn("wrangler deploy --config wrangler.jsonc", deploy)
        self.assertEqual(deploy.count("wrangler deploy"), deploy.count("wrangler deploy --config wrangler.jsonc"))
        self.assertEqual(deploy.count("wrangler "), 1)
        self.assertIn("working-directory: site", deploy)
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            text = path.read_text()
            with self.subTest(workflow=path.name):
                for forbidden in (
                    "wrangler delete",
                    "deleted_classes",
                    "wrangler d1",
                    "wrangler r2",
                    "wrangler queues",
                    "wrangler secret",
                    "--name",
                    "web/wrangler",
                ):
                    self.assertNotIn(forbidden, text)

    def test_every_workflow_pins_actions_and_drops_checkout_credentials(self):
        for name in ("deploy.yml", "preview-build.yml", "preview-publish.yml"):
            text = (WORKFLOWS / name).read_text()
            with self.subTest(workflow=name):
                self.assertIn("permissions:", text)
                for line in text.splitlines():
                    if "uses:" in line:
                        self.assertRegex(line, r"uses: [\w.-]+/[\w.-]+@[0-9a-f]{40}\b")
                self.assertEqual(
                    text.count("actions/checkout@"), text.count("persist-credentials: false")
                )

    def test_testflight_uses_only_the_release_environment(self):
        text = (WORKFLOWS / "testflight.yml").read_text()

        self.assertIn("name: release", text)
        self.assertIn("github.ref == 'refs/heads/main'", text)
        self.assertIn("startsWith(github.ref, 'refs/tags/v')", text)
        for name in (
            "RELEASE_APP_STORE_CONNECT_API_KEY",
            "RELEASE_APPLE_SIGNING_P12",
            "RELEASE_APPLE_SIGNING_P12_PASSWORD",
            "RELEASE_APPLE_TEAM_ID",
            "RELEASE_APP_STORE_CONNECT_KEY_ID",
            "RELEASE_APP_STORE_CONNECT_ISSUER_ID",
        ):
            self.assertIn(f"secrets.{name}", text)

        for legacy in (
            "secrets.APP_STORE_CONNECT_API_KEY",
            "secrets.APPLE_SIGNING_P12",
            "secrets.APPLE_SIGNING_P12_PASSWORD",
            "secrets.APPLE_TEAM_ID",
            "secrets.APP_STORE_CONNECT_KEY_ID",
            "secrets.APP_STORE_CONNECT_ISSUER_ID",
            "secrets.MADEGOOD_API_URL",
            # The API is gone (#336): no build may point the app at a server.
            "MADEGOOD_API_URL",
        ):
            self.assertNotIn(legacy, text)

    def test_testflight_checks_the_watch_ui_tests_before_any_secret(self):
        text = (WORKFLOWS / "testflight.yml").read_text()
        gate, upload = text.split("\n  watch-ui-gate:\n", 1)[1].split("\n  upload:\n", 1)

        self.assertIn("run: scripts/watch-ui-gate", gate)
        self.assertIn("    permissions:\n      contents: read\n      actions: read\n", gate)
        for forbidden in ("secrets.", "environment:", "write", "continue-on-error"):
            self.assertNotIn(forbidden, gate)
        # A failed or skipped gate skips the upload, unless its `if` ignores that.
        self.assertIn("    needs: watch-ui-gate\n", upload)
        condition = upload.split("    if: ", 1)[1].splitlines()[0]
        self.assertNotRegex(condition, r"always|failure|cancelled")
        # The upload can start long after the gate passed (the approval, or a re-run of failed
        # jobs, which keeps the gate's earlier result), so it checks again before any secret.
        steps = upload.split("    steps:\n", 1)[1]
        before_secrets = steps.split("secrets.", 1)[0]
        self.assertIn("        run: scripts/watch-ui-gate\n", before_secrets)
        again = before_secrets.split("      - name: Check the Watch UI tests still pass for this code\n", 1)[1]
        again = again.split("run: scripts/watch-ui-gate", 1)[0]
        for forbidden in ("if:", "continue-on-error"):
            self.assertNotIn(forbidden, again)
        # Both use the same override, which is off unless someone chooses it.
        skip = "SKIP_WATCH_UI_GATE: ${{ inputs.skip_watch_ui_gate || false }}\n"
        self.assertIn(skip, gate)
        self.assertIn(skip, again)
        override = text.split("      skip_watch_ui_gate:\n", 1)[1].split("\n  push:", 1)[0]
        self.assertIn("default: false", override)

    def test_testflight_writes_only_its_version_tag_without_secrets(self):
        text = (WORKFLOWS / "testflight.yml").read_text()
        upload, record = text.split("\n  record:\n", 1)

        # The upload job holds the release secrets and may only read the repository.
        self.assertNotRegex(upload, r"(?m):\s*write\s*$")
        self.assertRegex(text, r"(?m)^permissions:\n  contents: read\n")
        # The tagging job is the only writer: no secrets, environment, checkout or actions.
        self.assertIn("    permissions:\n      contents: write\n", record)
        for forbidden in ("secrets.", "environment:", "uses:"):
            self.assertNotIn(forbidden, record)
        self.assertIn("refs/tags/testflight/$VERSION", record)
        self.assertIn("needs: upload", record)

    def test_setup_docs_keep_credentials_out_of_repository_secrets(self):
        cloudflare = (DOCS / "site.md").read_text()
        release = (DOCS / "releasing.md").read_text()

        self.assertIn("`preview` allows only the protected `main` branch", cloudflare)
        self.assertIn("`production` allows only the protected `main` branch", cloudflare)
        self.assertIn("CLOUDFLARE_PREVIEW_API_TOKEN", cloudflare)
        self.assertIn("CLOUDFLARE_PRODUCTION_API_TOKEN", cloudflare)
        self.assertIn("never repository or organization secrets", cloudflare)
        self.assertIn("Cancel every queued or running **Deploy**", cloudflare)
        self.assertIn("remove this repository's access", cloudflare)
        self.assertIn("Revoke the legacy Cloudflare token", cloudflare)
        self.assertLess(
            cloudflare.index("Delete the old secret"),
            cloudflare.index("Revoke the legacy Cloudflare token"),
        )
        self.assertIn(
            "| `preview` | `CLOUDFLARE_PREVIEW_API_TOKEN` | Worker publish token for `madegood-site-preview` |",
            cloudflare,
        )
        self.assertIn("The preview Worker\n  has no bindings or secrets", cloudflare)
        self.assertIn("**Never deploy to the name `madegood`**", cloudflare)
        self.assertIn("removing a Worker secret\ndoes not invalidate a copied key", cloudflare)

        self.assertIn("create `release`", release)
        self.assertRegex(release, re.compile(r"prevent\s+self-review"))
        self.assertIn("active tag ruleset", release)
        self.assertIn("Restrict creations", release)
        self.assertIn("Restrict updates", release)
        self.assertIn("Restrict deletions", release)
        self.assertIn("disable **Allow administrators to bypass configured protection rules**", release)
        self.assertIn(
            "compare the pending workflow run's exact commit\n"
            "   SHA with the current protected `main` SHA",
            release,
        )
        self.assertIn(
            "Re-runs retain the original run SHA even if\n"
            "   a tag later moves, so repeat this check for every approval and reject stale runs",
            release,
        )
        self.assertIn("RELEASE_APP_STORE_CONNECT_API_KEY", release)
        self.assertIn("cancel every queued or running\n**TestFlight**", release)
        self.assertIn(
            "revoke the legacy App Store Connect key and the old Apple Development\n"
            "certificate",
            release,
        )


class SiteConfigTests(unittest.TestCase):
    """scripts/check-site-config: the site stays an assets-only Worker named madegood-site."""

    def check(self, config):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "wrangler.jsonc"
            path.write_text("// A comment line, as in the real file.\n" + json.dumps(config))
            return subprocess.run(
                [str(ROOT / "scripts" / "check-site-config"), str(path)],
                check=False,
                capture_output=True,
                text=True,
            )

    def checked_in(self):
        lines = (ROOT / "site" / "wrangler.jsonc").read_text().splitlines()
        return json.loads("\n".join(line for line in lines if not line.lstrip().startswith("//")))

    def test_checked_in_config_is_assets_only(self):
        result = subprocess.run(
            [str(ROOT / "scripts" / "check-site-config")], check=False, capture_output=True, text=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        config = self.checked_in()
        self.assertEqual(config["name"], "madegood-site")
        self.assertEqual(config["assets"]["directory"], "./public")
        self.assertEqual(config["observability"], {"enabled": False})
        self.assertIs(config["logpush"], False)
        text = (ROOT / "site" / "wrangler.jsonc").read_text()
        self.assertNotRegex(text, r"[0-9a-f]{32}")
        self.assertNotIn("account_id", text)

    def test_code_bindings_routes_ids_and_the_old_name_are_refused(self):
        base = self.checked_in()
        changes = [
            {"name": "madegood"},
            {"name": "madegood-preview"},
            {"main": "./src/index.ts"},
            {"account_id": "0" * 32},
            {"routes": [{"pattern": "madegood.app", "custom_domain": True}]},
            {"route": "madegood.app/*"},
            {"vars": {"A": "B"}},
            {"d1_databases": [{"binding": "DB", "database_name": "madegood"}]},
            {"r2_buckets": [{"binding": "TRACKS", "bucket_name": "madegood-tracks"}]},
            {"durable_objects": {"bindings": []}},
            {"migrations": [{"tag": "v2", "deleted_classes": ["VoyageLive"]}]},
            {"queues": {"consumers": []}},
            {"triggers": {"crons": []}},
            {"services": []},
            {"observability": {"enabled": True}},
            {"logpush": True},
            {"assets": {"directory": "./public", "binding": "ASSETS"}},
            {"assets": {"directory": "./public", "run_worker_first": True}},
            {"assets": {"directory": "../"}},
        ]
        for change in changes:
            with self.subTest(change=change):
                result = self.check({**base, **change})
                self.assertNotEqual(result.returncode, 0)


class PreviewArtifactTests(unittest.TestCase):
    PAGES = (
        ("index.html", "<!doctype html><title>Preview</title>"),
        ("privacy.html", "<!doctype html><title>Privacy</title>"),
        ("support.html", "<!doctype html><title>Support</title>"),
    )

    def prepare(self, folder, extra=(), pages=PAGES):
        folder = Path(folder)
        archive = folder / "preview.zip"
        with ZipFile(archive, "w") as bundle:
            for name, content in (*pages, *extra):
                bundle.writestr(name, content)
        output = folder / "upload"
        result = subprocess.run(
            ["python3", str(ROOT / "scripts/prepare-preview.py"), str(archive), str(output)],
            capture_output=True,
            text=True,
        )
        return result, output

    def test_preview_config_is_generated_for_a_valid_site(self):
        with tempfile.TemporaryDirectory() as folder:
            result, output = self.prepare(
                folder,
                [("styles.css", "body{}"), ("screenshots/phone.webp", b"webp"), ("_headers", "/*\n")],
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            config = json.loads((output / "wrangler.json").read_text())
            self.assertEqual(config["name"], "madegood-site-preview")
            self.assertEqual(config["assets"]["directory"], "public")
            self.assertTrue(config["preview_urls"])
            self.assertEqual(config["observability"], {"enabled": False})
            for forbidden in (
                "main",
                "services",
                "build",
                "routes",
                "route",
                "queues",
                "account_id",
                "vars",
                "d1_databases",
                "r2_buckets",
                "durable_objects",
                "migrations",
            ):
                self.assertNotIn(forbidden, config)
            self.assertNotIn("binding", config["assets"])
            self.assertTrue((output / "public" / "screenshots" / "phone.webp").is_file())
            self.assertTrue((output / "public" / "_headers").is_file())

    def test_only_expected_artifact_files_are_accepted(self):
        link = ZipInfo("linked.html")
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        for name in (
            "wrangler.json",
            "wrangler.jsonc",
            "_worker.js",
            "_redirects",
            "_routes.json",
            "index.js",
            "nested/_headers",
            ".assetsignore",
            "../outside.html",
            "node_modules/x.html",
            link,
        ):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as folder:
                result, output = self.prepare(folder, [(name, b"unexpected data")])
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(output.exists())

    def test_a_site_without_its_pages_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            result, output = self.prepare(folder, pages=self.PAGES[:1])
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((output / "wrangler.json").exists())


if __name__ == "__main__":
    unittest.main()
