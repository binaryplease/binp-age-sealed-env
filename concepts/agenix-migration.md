# Feasibility: replacing this loader with agenix + a Nix package

**Question asked:** can the hand-rolled age-sealed-env pattern — including
`ensure-env` — be replaced by agenix for managing secrets plus a Nix package for
handling them?

**Verdict: feasible, but it is a two-thirds replacement, not a swap.** agenix
(with `ragenix` as the edit CLI) replaces the *storage, recipient, and sealing*
half outright and deletes the two scripts that are the most dangerous code we
own. The *delivery* half — turning a sealed dotenv document into environment
variables, with layering, a fail-loud guarantee, and availability outside a Nix
devShell — has no agenix equivalent and must survive as a small CLI. Packaging
that CLI with Nix is the easy part and is the right answer to "a Nix package for
handling them".

Nothing here is a paper exercise: every claim below was reproduced on a scratch
flake with a throwaway SSH key (`agenix -e`, `ragenix -e`,
`agenix-shell.lib.installationScript`, `nix develop`). Where the answer was
different from what the upstream docs imply, that is called out.

## What already exists (the migration is half-done elsewhere)

Three real precedents in this workspace, all of which the plan below builds on
rather than replaces:

| Where | Shape | Identity used |
|---|---|---|
| `binp-nixos-infra` | agenix NixOS module; `age.secrets.<name>.path` → systemd `EnvironmentFile` | machine **host** key |
| `nixos` (personal machines) | `secrets/user.env.age` → `/run/agenix/user-env`, sourced by `fish`/`bash` `shellInit` | machine **host** key |
| `cust-bbhs-form-generator` | `agenix-shell.lib.installationScript` in the devShell + `set -a; source $server_env_PATH` | developer's **personal** key |

So the server-side story is already agenix, and the developer-side story already
has a working agenix-shell instance. The open question is only what happens to
`ensure-env` and to the consumers that are not a NixOS service and not a
devShell — which in exocortex is *most* of them.

## What agenix replaces outright

| Concern | Today | Under agenix |
|---|---|---|
| Recipient list | `secrets/recipients.txt` (plain key list) | `secrets/secrets.nix` (per-file `publicKeys`) |
| Sealing | `scripts/secrets-seal.ts` (97 lines) | `ragenix -e file.age` |
| Unsealing for edit | `scripts/secrets-unseal.ts` (84 lines) | same command — one step, plaintext lives in a temp dir |
| "Delete the plaintext on seal" | a deliberate default in our script | structural: plaintext never enters the project dir |
| Adding/removing a reader | edit `recipients.txt`, re-seal each blob | edit `secrets.nix`, `ragenix --rekey` |
| Per-file access control | none — one recipient list for the whole `secrets/` dir | native: each `.age` names its own `publicKeys` |
| `age`/`rage` binary + `nix run` fallback resolution | `resolveAgeCommand()` | the flake pins the binary |
| SSH identity discovery | `resolveIdentities()` | agenix / agenix-shell `identityPaths` |
| `LC_ALL=C` workaround for `rage`'s locale crash | `AGE_CHILD_ENV` | still needed — agenix-shell already ships `LANG=C` in its generated script for the same reason |

Two findings worth knowing before you commit to this:

- **Use `ragenix`, not the bash `agenix`.** agenix 0.15 has no `--armor` flag and
  writes binary `.age` files; `ragenix` ASCII-armors by default. Armor is a
  stated invariant of this repo (readable git diffs), and it is also why the
  existing `nixos` and exocortex vaults are armored — they were sealed with a
  tool that armors. Switching the edit CLI to bash `agenix` would silently turn
  every rotation into a binary diff.
- **No re-sealing is needed to migrate.** An armored blob produced by
  `secrets-seal.ts` decrypts unchanged through agenix and agenix-shell — the
  format is plain `age` either way. The migration is a rules file and a flake,
  not a re-encryption event.

## What agenix does not replace

This is the part that decides the shape of the work. agenix's contract is *"a
decrypted file appears at a path"*. Our contract is *"the named variables are in
this process's environment, or the process dies with a message telling you how to
fix it"*. The gap:

1. **File → environment variables.** agenix hands you a path; agenix-shell hands
   you the file's whole contents in one variable. Neither parses a dotenv
   document. The idiom that fills the gap in the wild — `set -a; source
   "$secret_PATH"; set +a` — is a shell eval of secret material, and it is
   *wrong* in two ways that the scratch flake demonstrated: a value of
   `value with spaces` arrived as the empty string, and a value of
   `$(touch /tmp/…/PWNED)` **executed on devShell entry**. Our
   `parseDotenv` + `process.env` merge is not incidental convenience; it is the
   safe boundary. It stays.
2. **The fail-loud guarantee.** `ensure-env --check KEY` (and `ensureEnv()`) —
   verify, then exit non-zero naming the missing key and the recipe to seal it.
   agenix-shell's failure mode is a `WARNING: no readable identities found!` and
   a shell that starts anyway with the variables unset, which is the exact
   failure this repo built `ensureEnv` to prevent.
3. **Name-only inspection.** `--list` (which secrets exist, and from which
   layer, without decrypting a value onto stdout) has no counterpart.
4. **Layering.** shell env > personal override > shared vault. agenix has one
   file per secret and no precedence concept.
5. **Everything that is not a devShell or a systemd unit.** `ensure-env` is on
   `$PATH` in exocortex and works from any cwd, in cron, in the nightshift
   daemon, in CI, on a non-NixOS machine, on macOS. agenix-shell only exports
   into the shell that sources it; a child process cannot export into its
   parent. This is why `ensure-env` emits `export` lines for `eval` and
   `KEY="value"` lines for `NIGHTSHIFT_ENV_COMMAND` — that indirection *is* the
   product, and no Nix mechanism removes the need for it.

## Line-count impact

| | Lines | Fate |
|---|---|---|
| `scripts/secrets-seal.ts` | 97 | deleted |
| `scripts/secrets-unseal.ts` | 84 | deleted |
| `src/secrets.ts` — tool/identity/`age`-spawn/locale layer | ~130 | deleted **only if** you accept a Nix-only decrypt path |
| `src/secrets.ts` — dotenv parse, layering, `ensureEnv`, `listAvailableSecrets` | ~250 | kept |
| `scripts/ensure-env.ts` | 205 | kept, packaged with Nix |

So: **181 of 764 lines (24%) go unconditionally**; a further ~130 (total ~41%)
go if the vault is always materialized by Nix. In exocortex the unconditional
saving is larger — `secrets-seal.ts` (140) + `secrets-unseal.ts` (127) + most of
`secrets-doctor.ts` (286, whose whole job is diagnosing "no identity matched any
recipient", a class of failure `ragenix --rekey` and a rules file make far rarer)
out of 1155.

## Security deltas — both directions

**Better under agenix:**

- Per-file recipients. Today one `recipients.txt` governs the whole directory, so
  adding a reader for one secret grants them all of them. `secrets.nix` scopes
  each blob — the strictest posture becomes expressible.
- No plaintext in the working tree, ever. `ragenix -e` uses a temp dir, so the
  `secrets/*.env` + `.gitignore` + delete-on-seal defence-in-depth stack stops
  needing to be defended.
- Rekeying is a command, not a manual loop over blobs.

**Worse, unless explicitly designed around:**

- **`set -a; source` is command injection** from vault contents into the
  developer's shell (proven above). If we adopt agenix-shell, the shellHook must
  parse the file, not source it — i.e. call the kept `ensure-env`.
- **Blanket export.** The `nixos` repo's `fish`/`bash` `shellInit` exports every
  key in `user.env.age` into *every* interactive shell. That puts all API keys in
  the environment of every process the user starts — every `npm` postinstall,
  every AI coding agent — where today `ensureEnv("KEY")` exposes one key to one
  process that asked for it. That pattern already exists and is out of scope
  here, but it must not be extended to the project vaults: keep the
  `/run/agenix/*` file `0400` and let the CLI read it on demand. (Flagged
  separately: the existing blanket export is its own weakness and needs its own
  fix; adopting agenix here neither causes nor excuses it.)
- **Ciphertext in the Nix store** (world-readable) is one more place a rotated
  blob lingers, alongside git history. Rotation must still happen at the source.

## Recommended shape

Keep the contract, swap the backend:

1. **Storage & rules:** agenix layout. `secrets/secrets.nix` replaces
   `recipients.txt`; blobs stay ASCII-armored `age` files in git.
2. **Editing:** `ragenix -e` / `ragenix --rekey`. Delete `secrets-seal.ts` and
   `secrets-unseal.ts`.
3. **Machines & services:** the agenix NixOS module, as `binp-nixos-infra`
   already does — `age.secrets.<name>.path` into an `EnvironmentFile`.
4. **Loading, everywhere else:** the kept loader, taught one new source layer —
   *if an agenix path is configured and readable, read it; otherwise decrypt the
   repo blob in-process as it does today*. That fallback is what keeps CI,
   macOS, and non-NixOS machines working, and it is the deciding argument
   against a Nix-only design.
5. **Packaging:** expose `ensure-env` as a flake output (`packages.ensure-env`,
   `apps.ensure-env`) plus an overlay, so it reaches `$PATH` via
   `environment.systemPackages` or `nix run` instead of via a repo checkout and a
   `PATH_add`. This is the "Nix package for handling them" — the package is the
   *CLI*, not the secrets.
6. **agenix-shell:** optional, per project, as a devShell convenience only — and
   with `eval "$(ensure-env --all)"` in the shellHook rather than `set -a;
   source`.

## What would have to be true to go further

A full Nix-only replacement (drop the in-process `age` decryption entirely) is
feasible only if all of these hold, and today they do not:

- Every consumer runs on a machine where a Nix activation or devShell has
  already materialized the vault. exocortex's CLIs deliberately run anywhere.
- CI has a path to the secrets that is not `nix develop` in the project flake.
- macOS/non-NixOS collaborators are out of scope, or run nix-darwin with the
  agenix module.

Until then the honest answer is: adopt agenix for *managing* secrets, package
`ensure-env` with Nix for *handling* them, and keep the in-process decrypt as the
portable floor.
