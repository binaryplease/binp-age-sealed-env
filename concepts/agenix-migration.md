# Feasibility: replacing this loader with agenix + a Nix package

**Question asked:** can the hand-rolled age-sealed-env pattern — including
`ensure-env` — be replaced by agenix for managing secrets plus a Nix package for
handling them?

**Verdict: yes, as a split.** agenix replaces the *storage, recipient, and
sealing* half outright and deletes the two scripts that handle plaintext.
The *delivery* half — turning a sealed dotenv document into environment
variables, with layering, a fail-loud guarantee, and availability outside a Nix
devShell — has no agenix equivalent, so it stays. What changes is what it is
written in: `ensure-env` is now a **Nix package** ([`nix/ensure-env.nix`](../nix/ensure-env.nix)),
not a Bun script that needs a checkout.

Nothing here is a paper exercise: every claim was reproduced on a scratch flake
with a throwaway SSH key (`agenix -e`, `ragenix -e`, `nix develop`), and the
package was diffed against the TypeScript CLI on a shared vault.

## What already exists (the migration is half-done elsewhere)

Two real precedents in this workspace, both of which the plan builds on:

| Where | Shape | Identity used |
|---|---|---|
| `binp-nixos-infra` | agenix NixOS module; `age.secrets.<name>.path` → systemd `EnvironmentFile` | machine **host** key |
| `nixos` (personal machines) | `secrets/user.env.age` → `/run/agenix/user-env`, read by the shell at login | machine **host** key |

So the server-side story is already agenix. The open question was only what
happens to `ensure-env` and to the consumers that are neither a NixOS service
nor a devShell — which in exocortex is most of them.

## What agenix replaces outright

| Concern | Today | Under agenix |
|---|---|---|
| Recipient list | `secrets/recipients.txt` (plain key list) | `secrets/secrets.nix` (per-file `publicKeys`) |
| Sealing | `scripts/secrets-seal.ts` (97 lines) | `ragenix -e file.age` |
| Unsealing for edit | `scripts/secrets-unseal.ts` (84 lines) | same command — one step, plaintext lives in a temp dir |
| "Delete the plaintext on seal" | a deliberate default in our script | structural: plaintext never enters the project dir |
| Adding/removing a reader | edit `recipients.txt`, re-seal each blob | edit `secrets.nix`, `ragenix --rekey` |
| Per-file access control | none — one recipient list for the whole `secrets/` dir | native: each `.age` names its own `publicKeys` |
| `age`/`rage` binary + `nix run` fallback resolution | `resolveAgeCommand()` | pinned by the derivation |
| SSH identity discovery | `resolveIdentities()` | kept — but see below |

Two findings worth knowing before you commit to this:

- **Use `ragenix`, not the bash `agenix`.** agenix 0.15 has no `--armor` flag and
  writes binary `.age` files; `ragenix` ASCII-armors by default. Armor is a
  stated invariant of this repo (readable git diffs), and it is why the existing
  `nixos` and exocortex vaults are armored. Switching the edit CLI to bash
  `agenix` would silently turn every rotation into a binary diff.
- **No re-sealing is needed to migrate.** An armored blob produced by
  `secrets-seal.ts` decrypts unchanged through agenix — it is plain `age` either
  way. The migration is a rules file, not a re-encryption event.

## What agenix does not replace

agenix's contract is *"a decrypted file appears at a path"*. Ours is *"the named
variables are in this process's environment, or the process dies with a message
telling you how to fix it"*. The gap:

1. **File → environment variables.** agenix hands you a path; nothing in it
   parses a dotenv document. The idiom that fills the gap in the wild —
   `set -a; source "$secret_PATH"; set +a` — is a shell eval of secret material,
   and it is wrong in two ways that were reproduced: a value of
   `value with spaces` arrived as the empty string, and a value of
   `$(touch /tmp/…/PWNED)` **executed**. Parsing, not sourcing, is the safe
   boundary.
2. **The fail-loud guarantee.** `ensure-env --check KEY` — verify, then exit
   non-zero naming the missing key and the recipe to seal it. A systemd unit
   with a missing `EnvironmentFile` just starts without it.
3. **Name-only inspection.** `--list` (which secrets exist, and from which layer,
   without decrypting a value onto stdout) has no counterpart.
4. **Layering.** shell env > personal override > shared vault. agenix has one
   file per secret and no precedence concept.
5. **Everything not activated by NixOS.** `ensure-env` works from any cwd, in
   cron, in the nightshift daemon (`NIGHTSHIFT_ENV_COMMAND`), in CI, on macOS.
   A child process cannot export into its parent, which is exactly why the CLI
   emits `export` lines for `eval` and `KEY="value"` lines for a dotenv parser.
   That indirection *is* the product.

## The answer: `ensure-env`, written in Nix

[`nix/ensure-env.nix`](../nix/ensure-env.nix) is the CLI as a derivation. `age`
is pinned by the package, the script is self-contained in the store, and
installation is `environment.systemPackages` or `nix run` — no Bun, no checkout,
no `PATH_add` pointing into a repo.

```fish
nix run .#ensure-env -- --list          # from this flake
nix profile install .#ensure-env        # or put it on $PATH for good
```

```nix
# In a NixOS/home-manager config: add the overlay, then the package.
nixpkgs.overlays = [ inputs.binp-age-sealed-env.overlays.default ];
environment.systemPackages = [ pkgs.ensure-env ];
```

**The contract is unchanged, and that was verified rather than asserted.** On a
scratch vault holding deliberately hostile values — spaces, embedded single and
double quotes, backslashes, a `$(touch …)` payload, an empty value, an
`export `-prefixed line, and a key defined in both the personal and shared
layers — all three output formats are **byte-identical** to
`scripts/ensure-env.ts`:

```
diff ts-export.txt nix-export.txt   # identical
diff ts-dotenv.txt nix-dotenv.txt   # identical
diff ts-list.txt   nix-list.txt     # identical
```

Also checked: values round-trip byte-exact through `eval` (the `$(touch …)`
payload stayed data — the file was never created); the personal layer beats the
shared one; a shell-exported value beats both; `--check` exits 1 with the seal
recipe and 0 in silence; the vault is found by walking up from a nested cwd; and
the binary works under `env -i` from `/` with no `$HOME`, no Bun, and no
checkout anywhere.

Two deviations from the TypeScript CLI, both deliberate and documented in the
README:

- **A bare invocation prints help and exits 0**, rather than exiting 2. A user
  typing the command name wants to learn what it does.
- **The vault is discovered, not resolved relative to the script.** A store path
  has no project next to it, so the order is `$VAULT_SECRETS_DIR`, then a
  directory baked in at build time, then the nearest `secrets/` at or above the
  working directory that holds a `*.env.age`. One installed binary then serves
  every checkout on the machine.

## Considered and rejected: agenix-shell

[agenix-shell](https://github.com/aciceri/agenix-shell) injects agenix secrets
into a `nix develop` shell, decrypting with the developer's own key. It looks
like the obvious fit and it is not, for reasons that are worth keeping written
down:

- It exports **one variable per file**, holding the whole blob — so every
  consumer still has to turn a dotenv document into variables, and the idiom its
  docs reach for is the `set -a; source` command-injection hazard above.
- It only exports into the shell that sources it, so it cannot serve a CLI on
  `$PATH`, cron, a daemon, or CI.
- Its failure mode is a warning and a shell that starts anyway with the
  variables unset — the opposite of the fail-loud guarantee.
- Operationally: a re-sealed blob is invisible to Nix until `git add`, and the
  ciphertext is copied into the world-readable Nix store.

The devShell problem it solves is already solved here by other means. A Nix
package that any shell can call covers strictly more ground.

## Line-count impact

| | Lines | Fate |
|---|---|---|
| `scripts/secrets-seal.ts` | 97 | deleted, once `ragenix` is adopted |
| `scripts/secrets-unseal.ts` | 84 | deleted, same |
| `scripts/ensure-env.ts` + the loader's `age` plumbing | ~335 | superseded by the Nix package for shell consumers; kept for in-process Bun use |

In exocortex the saving is larger: `secrets-seal.ts` (140) + `secrets-unseal.ts`
(127) + most of `secrets-doctor.ts` (286, whose whole job is diagnosing "no
identity matched any recipient", a class of failure that per-file rules and
`ragenix --rekey` make far rarer) out of 1155.

## Security deltas — both directions

**Better under agenix:**

- Per-file recipients. Today one `recipients.txt` governs the whole directory, so
  adding a reader for one secret grants them all of them. `secrets.nix` scopes
  each blob.
- No plaintext in the working tree, ever. `ragenix -e` edits in a temp dir, so
  the `secrets/*.env` + `.gitignore` + delete-on-seal stack stops needing to be
  defended by discipline.
- Rekeying is a command, not a manual loop over blobs.

**Worse, unless explicitly designed around:**

- **Never `source` a decrypted vault.** Proven above; the Nix package parses.
- **Blanket export.** The `nixos` repo's shell init exports every key in
  `user.env.age` into *every* interactive shell, handing all API keys to every
  process the user starts — where `ensure-env KEY` hands one key to one process
  that asked. That existing pattern is a separate weakness needing its own fix;
  adopting agenix neither causes nor excuses it, and the project vaults must not
  repeat it.
- **Ciphertext in the Nix store** is one more place a rotated blob lingers,
  alongside git history. Rotation still has to happen at the source.

## Remaining work

1. Add `secrets/secrets.nix` and retire `recipients.txt`; adopt `ragenix -e` and
   delete the seal/unseal scripts.
2. Teach the in-process Bun loader to read an agenix-materialized path when one
   is configured, keeping in-process decryption as the portable floor for CI,
   macOS, and non-NixOS machines.
3. Install the package where exocortex's `ensure-env` lives today, and drop the
   `PATH_add` that points into a checkout.
