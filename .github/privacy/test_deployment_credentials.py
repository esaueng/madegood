"""Regress the deployment and release credential boundaries."""

from pathlib import Path
import os
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
DOCS = ROOT / "docs"


class DeploymentCredentialTests(unittest.TestCase):
    def test_preview_and_production_use_distinct_environment_secrets(self):
        text = (WORKFLOWS / "deploy.yml").read_text()

        self.assertIn("name: preview", text)
        self.assertIn("secrets.CLOUDFLARE_PREVIEW_API_TOKEN", text)
        self.assertIn("secrets.CLOUDFLARE_PREVIEW_ACCOUNT_ID", text)
        self.assertIn("--environment preview", text)

        self.assertIn("name: production", text)
        self.assertIn("secrets.CLOUDFLARE_PRODUCTION_API_TOKEN", text)
        self.assertIn("secrets.CLOUDFLARE_PRODUCTION_ACCOUNT_ID", text)
        self.assertIn("--environment production", text)

        self.assertNotIn("secrets.CLOUDFLARE_API_TOKEN", text)
        self.assertEqual(text.count("secrets.CLOUDFLARE_PREVIEW_API_TOKEN"), 3)
        self.assertEqual(text.count("secrets.CLOUDFLARE_PRODUCTION_API_TOKEN"), 3)

    def test_cleanup_uses_only_trusted_code_and_the_preview_environment(self):
        text = (WORKFLOWS / "deploy-cleanup.yml").read_text()

        self.assertIn("pull_request_target:", text)
        self.assertIn("name: preview", text)
        self.assertIn("secrets.CLOUDFLARE_PREVIEW_API_TOKEN", text)
        self.assertIn("secrets.CLOUDFLARE_PREVIEW_ACCOUNT_ID", text)
        self.assertIn("api.cloudflare.com/client/v4/accounts/", text)
        self.assertNotIn("actions/checkout", text)
        self.assertNotIn("pnpm", text)
        self.assertNotIn("secrets.CLOUDFLARE_API_TOKEN", text)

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

        self.assertIn("separate Cloudflare account", cloudflare)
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
        self.assertIn("targets only\n`.github/workflows/deploy-cleanup.yml`", cloudflare)
        self.assertIn("explicitly allows the `pull_request_target`", cloudflare)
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


if __name__ == "__main__":
    unittest.main()
