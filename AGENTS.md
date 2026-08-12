# AGENTS.md

Guidance for AI agents working in **binp-age-sealed-env**.

> **This is a reference, not a rulebook.** This repo is a self-contained
> *showcase* of the age-sealed-env pattern, meant to be copied into other
> projects. Treat the notes below as a menu: adopt only what fits the project,
> platform, and user you're actually working for. When this file disagrees with
> the repo in front of you, the repo wins.

## What this project is

Keep secrets **in git**, `age`-encrypted, and have them appear in `process.env`
at startup — decrypted with the SSH key the user already has. A standalone,
non-Nix take on the [agenix](https://github.com/ryantm/agenix) pattern, built
directly on [`age`](https://github.com/FiloSottile/age). No vault server, no
secret-manager SaaS, no wrapper process.

The whole system is a handful of short files plus a `secrets/` dir:

- `src/secrets.ts` — the loader: `applyAgeSecrets()` (best-effort) + `ensureEnv()`
  (fail-loud guarantee for required secrets) + `listAvailableSecrets()` /
  `vaultSecretNames()` (name-only vault inspection) + tool/identity resolution.
- `src/demo.ts` — tiny example: loads the vault, reports which vars are set.
- `scripts/secrets-seal.ts` — encrypt `secrets/server.env` → `server.env.age`.
- `scripts/secrets-unseal.ts` — decrypt `server.env.age` → `server.env` for editing.
- `scripts/ensure-env.ts` — the shell-facing `ensure-env` CLI: guarantee named
  secrets are set (or `--all`/`--list`), then emit `export`/dotenv lines on stdout
  for a shell to `eval` or a dotenv parser to read.
- `nix/ensure-env.nix` — the **same CLI, built by Nix** (`nix run .#ensure-env`,
  `pkgs.ensure-env` via `overlays.default`). Pins `age`, needs no Bun and no
  checkout. It keeps the same flags, output formats, and precedence — the three
  formats are byte-identical to the TypeScript CLI's on the same vault — so if
  you change one, change both. Its two deliberate differences are documented in
  `README.md`: a bare invocation prints help, and the vault is *discovered*
  (`$VAULT_SECRETS_DIR` → build-time default → nearest `secrets/` above the cwd)
  because a store path has no project next to it.

`README.md` and `secrets/README.md` are the canonical, up-to-date docs — read
them before changing behavior.

## Stack & commands

- **Runtime:** [Bun](https://bun.sh) + TypeScript, ESM (`"type": "module"`),
  `strict` on. No build step (`noEmit`); files run directly via Bun.
- **No test suite or linter is configured.** Don't invent a `bun test` run in
  your reporting — there are no tests to pass yet. If you add tests, say so.

```fish
bun install

bun run src/demo.ts                  # run the demo
bun run scripts/secrets-seal.ts      # seal shared vault   (also: --user, --keep)
bun run scripts/secrets-unseal.ts    # unseal for editing  (also: --user, --force)
bun run --no-env-file scripts/ensure-env.ts KEY…   # guarantee secrets, print exports

nix build .#ensure-env               # build the Nix-packaged CLI (shellcheck runs here)
nix run .#ensure-env -- --list       # …and run it
```

`ensure-env` runs with `--no-env-file` (via its shebang, the `ensure-env`
package script, and the `mise run ensure-env` task) so a stray project-root
`.env` can't silently satisfy a `--check`; keep that flag when you invoke it.

`mise.toml` and `package.json` scripts mirror these (`mise run demo`,
`bun run secrets-seal`, …); a `flake.nix` exposes
`nix run .#{demo,seal,unseal,ensure-env}`, `packages.ensure-env`,
`overlays.default`, and `nix develop`. They're conveniences — plain `bun run …`
always works, except for the Nix package, which only Nix builds.

`nix build .#ensure-env` runs **shellcheck** on the packaged script (that's
`writeShellApplication`), so it is the closest thing this repo has to a linter.
The bash it builds runs under `set -euo pipefail` in a **non-interactive** nixpkgs
bash: no programmable-completion builtins (`compgen` is absent), and any unset
variable is fatal — guard every environment read (`''${HOME:-}`), because this CLI
runs from cron, CI, and daemons with a near-empty environment.

## A note for AI agents working here

On a checkout where the user's SSH key is present, you (like any local process)
*can* decrypt this vault — unseal it, run `age --decrypt`, or read the values out
of `process.env` after `applyAgeSecrets()`. That's inside the trust boundary, but
treat the decrypted values as the user's secrets: never echo, log, paste, or
otherwise exfiltrate them, and don't decrypt the vault unless the task actually
needs it. See the **Security model** section in `README.md` for the full picture.

## Invariants — do not break these

- **Never commit decrypted plaintext.** Only `*.env.age` blobs and `*.example`
  templates belong in git. `.gitignore` enforces `secrets/*.env`; keep it that
  way. If you create a `secrets/*.env`, it must stay local.
- **Never print or log a secret value.** Mirror `demo.ts`: prove presence
  (e.g. char count), never the contents. The loader logs key *names* only.
- **All loader diagnostics go to stderr** (`console.warn`), never stdout. The
  `ensure-env` CLI emits eval-able `export`/dotenv lines on stdout, so a stray
  log line there would corrupt what a shell `eval`s or a dotenv parser reads.
  Keep new loader logging on `console.warn`/`console.error` — and in
  `nix/ensure-env.nix`, on the `warn` helper, which is `>&2` for the same reason.
- **Never `source` or `eval` a decrypted vault.** Parse it as a dotenv document,
  as `parseDotenv` and the Nix package both do. A vault sourced into a shell
  executes any value containing `$(...)` and silently drops any value containing
  a space — this was reproduced, it is not theoretical.
- **The loader is best-effort and never throws.** A missing blob, missing `age`
  binary, or absent identity must `console.warn` and leave `process.env`
  untouched so the program still starts. Don't add throwing paths to
  `applyAgeSecrets()` or its helpers. (`ensureEnv()` is the deliberate opt-in
  exception — the fail-loud edge for *required* secrets — and it fails via
  `process.exit`, not a thrown error, so the best-effort loader stays non-throwing.)
- **Seal deletes the plaintext by default.** On a successful seal,
  `secrets-seal.ts` removes the plaintext `*.env` input (unless `--keep`) so no
  decrypted secret is left on disk. It's a deliberate safety default — preserve
  it, and keep `--keep` as the only opt-out.
- **Precedence is shell env > personal override > shared vault.** It's enforced
  by "already-set wins" merging, applying the personal layer before the shared
  one (see `applyAgeSecrets`). Preserve that ordering.
- **`age` output stays ASCII-armored** (`--armor`) so `*.age` files are text
  with readable git diffs — not binary blobs.
- **Tool resolution order is deliberate:** `$AGE_BIN` → `age` → `rage` →
  `nix run nixpkgs#age`. Go `age` is preferred over `rage` (no locale
  dependency). Keep `AGE_CHILD_ENV` (`LC_ALL=C`) on every `age`/`rage` child —
  it stops `rage`'s locale crash on macOS. The Nix package has nothing to
  resolve — the derivation pins Go `age`, `$AGE_BIN` survives as an escape hatch
  only — but it still forces `LC_ALL=C`, because that escape hatch may point at
  a `rage`.
- **The two `ensure-env` implementations must not drift.** `scripts/ensure-env.ts`
  and `nix/ensure-env.nix` are one contract with two builds: same flags, same
  `export`/dotenv escaping, same precedence, same exit codes. Change one, change
  the other, and re-check that the output still diffs clean on a vault holding
  spaces, quotes, and backslashes.

## Conventions

- Match the existing style: descriptive names, full sentences in comments, and a
  module-level doc comment explaining *why*. These files are teaching material —
  clarity over cleverness.
- Keep the loader free of config *validation/parsing*: it only populates
  `process.env`; the consuming app reads and validates later.
- `scripts/*.ts` import shared helpers (`resolveAgeCommand`, `resolveIdentities`,
  `resolveUserName`, `AGE_CHILD_ENV`) from `src/secrets.ts` — reuse them rather
  than re-implementing tool/identity resolution.
- Knobs are env vars, documented in `README.md` → Configuration: `VAULT_USER`,
  `VAULT_AGE_IDENTITIES`, `AGE_BIN`, `AGE_NIX_REF`. If you add one, document it
  there too.

## Before you finish

- Keep `README.md`, `secrets/README.md`, `mise.toml`, and `package.json` scripts
  in sync if you change file names, flags, or behavior.
- Verify by running `bun run src/demo.ts` (it works with or without a vault).
- Double-check `git status` for any stray `secrets/*.env` plaintext before
  considering the work done.
</content>
</invoke>
