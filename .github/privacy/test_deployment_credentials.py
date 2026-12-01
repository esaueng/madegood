"""Regress the deployment and release credential boundaries."""

from pathlib import Path
import json
import os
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
        self.assertIn("--environment production", text)

        self.assertNotIn("secrets.CLOUDFLARE_API_TOKEN", text)
        self.assertNotIn("secrets.CLOUDFLARE_API_TOKEN", publisher)
        self.assertNotIn("secrets.CLOUDFLARE_PRODUCTION_", publisher)
        self.assertNotIn("secrets.CLOUDFLARE_PREVIEW_API_TOKEN", text)
        self.assertEqual(text.count("secrets.CLOUDFLARE_PRODUCTION_API_TOKEN"), 3)

    def test_pr_build_has_no_cloudflare_credentials(self):
        build = (WORKFLOWS / "preview-build.yml").read_text()
        self.assertIn("\n  pull_request:\n", build)
        self.assertIn("permissions:\n  contents: read\n", build)
        self.assertNotIn("secrets.", build)
        self.assertNotIn("environment:", build)
        self.assertNotIn("wrangler ", build)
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
        self.assertIn("--no-bundle --preview-alias", publish)
        self.assertNotIn("secrets.CLOUDFLARE_PREVIEW_MIGRATIONS_API_TOKEN", publish)
        self.assertNotIn("wrangler d1 ", publish)

    def test_ci_does_not_manage_shared_staging_schema(self):
        text = (WORKFLOWS / "deploy.yml").read_text()
        self.assertIn("github.ref == 'refs/heads/main'", text)
        self.assertNotIn("\n  pull_request:", text)
        self.assertNotIn("secrets.D1_PREVIEW_DATABASE_ID", text)
        self.assertNotIn("secrets.CLOUDFLARE_PREVIEW_", text)
        self.assertEqual(text.count("wrangler d1 migrations apply"), 1)
        self.assertNotIn("--env preview", text)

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
            "RELEASE_MADEGOOD_API_URL",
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
        ):
            self.assertNotIn(legacy, text)

    def test_setup_docs_keep_credentials_out_of_repository_secrets(self):
        cloudflare = (DOCS / "self-hosting.md").read_text()
        release = (DOCS / "releasing.md").read_text()

        self.assertIn("`preview` allows only the protected `main` branch", cloudflare)
        self.assertIn("CLOUDFLARE_PREVIEW_API_TOKEN", cloudflare)
        self.assertIn("CLOUDFLARE_PRODUCTION_API_TOKEN", cloudflare)
        self.assertIn("never repository or organization secrets", cloudflare)
        self.assertIn("Cancel every queued or running **Deploy**", cloudflare)
        self.assertIn("remove this repository's access", cloudflare)
        self.assertIn("Revoke the legacy Cloudflare token", cloudflare)
        self.assertIn(
            "Only after revocation, use the Cloudflare dashboard or a separate owner credential to\n"
            "   inventory and delete **every** D1 database named `madegood-pr-*` in the old Cloudflare\n"
            "   account, including databases for pull requests that are still open",
            cloudflare,
        )
        self.assertLess(
            cloudflare.index("Delete `CLOUDFLARE_API_TOKEN`"),
            cloudflare.index("Revoke the legacy Cloudflare token"),
        )
        self.assertLess(
            cloudflare.index("Revoke the legacy Cloudflare token"),
            cloudflare.index("Only after revocation"),
        )
        self.assertIn("| `preview` | `CLOUDFLARE_PREVIEW_API_TOKEN` | Worker publish token for `madegood-preview` |", cloudflare)
        self.assertIn("Apply staging migrations after they land on protected `main`", cloudflare)
        self.assertIn("Leave WeatherKit disabled on previews by\ndefault", cloudflare)
        self.assertIn("never reuse the\nproduction private key", cloudflare)
        self.assertIn("delete every old preview Worker version and\nalias", cloudflare)
        self.assertIn("rotate the production key and revoke the old", cloudflare)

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


class CloudflareConfigTests(unittest.TestCase):
    def run_config(self, environment: str | None, variables: dict[str, str]):
        source = ROOT / "web" / "wrangler.jsonc"
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "wrangler.jsonc"
            target.write_bytes(source.read_bytes())
            env = os.environ.copy()
            env.update(variables)
            command = [str(ROOT / "scripts" / "cloudflare-config")]
            if environment is not None:
                command.extend(("--environment", environment))
            command.append(str(target))
            result = subprocess.run(
                command,
                check=False,
                capture_output=True,
                text=True,
                env=env,
            )
            return result, target.read_text()

    def test_legacy_invocation_still_rewrites_both_environments(self):
        production_id = "11111111-1111-1111-1111-111111111111"
        preview_id = "22222222-2222-2222-2222-222222222222"
        result, text = self.run_config(
            None,
            {
                "D1_DATABASE_ID": production_id,
                "D1_PREVIEW_DATABASE_ID": preview_id,
            },
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'"database_id": "{production_id}"', text)
        self.assertIn(f'"database_id": "{preview_id}"', text)
        self.assertNotIn('"namespace_id": "1001"', text)
        self.assertNotIn('"namespace_id": "1003"', text)

    def test_preview_does_not_need_or_rewrite_production_id(self):
        preview_id = "11111111-1111-1111-1111-111111111111"
        result, text = self.run_config(
            "preview", {"D1_PREVIEW_DATABASE_ID": preview_id, "D1_DATABASE_ID": ""}
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('"database_id": "00000000-0000-0000-0000-000000000000"', text)
        self.assertIn(f'"database_id": "{preview_id}"', text)
        self.assertNotIn('"namespace_id": "1003"', text)
        self.assertIn('"namespace_id": "1001"', text)

    def test_production_does_not_need_or_rewrite_preview_id(self):
        production_id = "22222222-2222-2222-2222-222222222222"
        result, text = self.run_config(
            "production", {"D1_DATABASE_ID": production_id, "D1_PREVIEW_DATABASE_ID": ""}
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'"database_id": "{production_id}"', text)
        self.assertIn('"database_id": "00000000-0000-0000-0000-000000000001"', text)
        self.assertNotIn('"namespace_id": "1001"', text)
        self.assertIn('"namespace_id": "1003"', text)


class PreviewArtifactTests(unittest.TestCase):
    def prepare(self, folder, extra=(), production_id="22222222-2222-2222-2222-222222222222"):
        folder = Path(folder)
        archive = folder / "preview.zip"
        with ZipFile(archive, "w") as bundle:
            bundle.writestr("client/index.html", "<!doctype html><title>Preview</title>")
            bundle.writestr("madegood/index.js", "export default {};")
            for name, content in extra:
                bundle.writestr(name, content)
        output = folder / "upload"
        result = subprocess.run(
            ["python3", str(ROOT / "scripts/prepare-preview.py"), str(archive), str(output)],
            capture_output=True,
            text=True,
            env={
                **os.environ,
                "D1_PREVIEW_DATABASE_ID": "11111111-1111-1111-1111-111111111111",
                "D1_PRODUCTION_DATABASE_ID": production_id,
            },
        )
        return result, output

    def test_staging_bindings_are_generated_for_a_valid_bundle(self):
        with tempfile.TemporaryDirectory() as folder:
            result, output = self.prepare(folder, [("madegood/assets/font.bin", b"font")])
            self.assertEqual(result.returncode, 0, result.stderr)
            config = json.loads((output / "wrangler.json").read_text())
            self.assertEqual(config["name"], "madegood-preview")
            self.assertEqual(config["d1_databases"][0]["database_name"], "madegood-preview")
            self.assertEqual(config["d1_databases"][0]["database_id"], "11111111-1111-1111-1111-111111111111")
            self.assertEqual(config["r2_buckets"][0]["bucket_name"], "madegood-tracks-preview")
            self.assertEqual(config["vars"]["CANONICAL_ORIGIN"], "")
            self.assertEqual(config["assets"]["directory"], "client")
            self.assertTrue(config["no_bundle"])
            for forbidden in ("services", "build", "routes", "queues", "account_id"):
                self.assertNotIn(forbidden, config)

    def test_only_expected_artifact_files_are_accepted(self):
        link = ZipInfo("client/linked-file")
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        for name in ("wrangler.json", "madegood/wrangler.json", "client/.assetsignore", "client/../outside", link):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as folder:
                result, output = self.prepare(folder, [(name, b"unexpected data")])
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(output.exists())

    def test_production_database_cannot_be_used_for_preview(self):
        for production_id in ("11111111-1111-1111-1111-111111111111", ""):
            with self.subTest(production_id=production_id), tempfile.TemporaryDirectory() as folder:
                result, output = self.prepare(folder, production_id=production_id)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((output / "wrangler.json").exists())


if __name__ == "__main__":
    unittest.main()
