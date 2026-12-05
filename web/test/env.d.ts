declare namespace Cloudflare {
  interface Env {
    // Added by vitest.config.ts for test/apply-migrations.ts.
    TEST_MIGRATION_DB: D1Database;
    TEST_MIGRATIONS: import("cloudflare:test").D1Migration[];
  }
}

// Vite's `?raw` imports (test/web-shell.test.ts reads index.html).
declare module "*?raw" {
  const content: string;
  export default content;
}

// Vite's `import.meta.glob` (test/web-shell.test.ts scans the client sources as text).
interface ImportMeta {
  glob(pattern: string | string[], options?: Record<string, unknown>): Record<string, unknown>;
}
