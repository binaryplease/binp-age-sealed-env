# The agenix-shell method

[agenix-shell](https://github.com/aciceri/agenix-shell) is the missing middle
between [the current method](../age-sealed-env/README.md) and
[agenix](../agenix/README.md): it reuses agenix's *storage* (a `secrets/` dir of
`.age` files plus a `secrets.nix` rules file) but decrypts with the **developer's
personal** SSH key — like this repo's loader — and does it when you enter a
`nix develop` shell rather than at NixOS activation.

It is the closest off-the-shelf thing to "replace the hand-rolled loader with a
Nix package", which is why it gets its own concept folder. Everything below was
verified by running it, not read off the README; the caveats at the end are the
part that decides whether it can actually replace `src/secrets.ts`.

- Recipients are declared in `secrets.nix` — the same Nix expression agenix
  uses, so the `agenix`/`ragenix` CLI can edit the same files.
- Decryption uses the **developer's personal** SSH key (`~/.ssh/id_ed25519`,
  `~/.ssh/id_rsa`; overridable via the `identityPaths` option).
- Decrypted plaintext lands in a file under
  `$XDG_RUNTIME_DIR/agenix-shell/<flake-hash>/<name>`, `chmod 0400`, at
  **devShell entry**.
- For each secret it exports two env vars: `<name>` holding the decrypted
  *contents*, and `<name>_PATH` holding the path to that file.
- Runtime dependency is Nix and a flake — but no NixOS, no activation, no root.

## Example

The rules file is agenix's, unchanged:

```nix
# secrets/secrets.nix — who may decrypt what.
let
  enrico = [ "ssh-ed25519 AAAA…enrico" ];
in {
  "server.env.age".publicKeys = enrico;
}
```

The flake wires the generated installation script into the devShell:

```nix
# flake.nix
inputs.agenix-shell.url = "github:aciceri/agenix-shell";

# …
let
  installationScript = inputs.agenix-shell.lib.installationScript system {
    secrets.server_env.file = ./secrets/server.env.age;
  };
in {
  devShells.${system}.default = pkgs.mkShell {
    shellHook = ''
      source ${pkgs.lib.getExe installationScript}
      # $server_env holds the file's contents, $server_env_PATH its path.
    '';
  };
}
```

Editing is agenix's one-step flow — the plaintext never touches the project
directory, so this repo's "delete the plaintext on seal" rule becomes structural
rather than something a script has to remember:

```fish
ragenix -e secrets/server.env.age    # decrypt → $EDITOR → re-encrypt, in a temp dir
git add secrets/server.env.age       # required: Nix cannot see untracked files
nix develop                          # secrets are in the shell's environment
```

Use **`ragenix`**, not the bash `agenix`, if you want to keep the ASCII-armor
invariant: agenix 0.15 has no `--armor` support and writes binary `.age` files,
while ragenix armors by default. Both read either format, so an armored blob
sealed by this repo's `secrets-seal.ts` is decrypted by agenix-shell unchanged —
no re-sealing is needed to migrate.

## What it does not give you

These are the reasons agenix-shell is a *storage and delivery* replacement, not
a drop-in for the loader. Each was reproduced on a scratch flake.

- **One variable per file, not per key.** `agenix-shell` exports the whole
  decrypted blob as a single variable. Turning a `KEY=value` vault into real env
  vars is left to the caller, and the idiom the docs and our own
  `cust-bbhs-form-generator` flake reach for — `set -a; source "$server_env_PATH";
  set +a` — is a **shell eval of secret material**. In the scratch flake, a value
  of `value with spaces` silently arrived as the empty string (with a
  `line 2: with: command not found` on stderr), and a value of
  `$(touch /tmp/…/PWNED)` **executed** on devShell entry. A vault is a dotenv
  document; it has to be parsed as one, which is exactly what
  `src/secrets.ts`'s `parseDotenv` does and what a `source` cannot.
- **Only inside `nix develop`.** The script exports into the shell it is sourced
  by, so it cannot serve a CLI on `$PATH`, a cron job, a daemon, or CI without
  each of those entering the flake's devShell first. A child process cannot
  export into its parent — which is precisely why `ensure-env` emits `export`
  lines for `eval` instead.
- **No fail-loud guarantee, no inspection.** There is no equivalent of
  `--check KEY` (verify a required secret and exit non-zero with an actionable
  message), `--list` (names only, no values), or `--all`. A missing identity only
  warns: `[agenix] WARNING: no readable identities found!` and the shell starts
  anyway with the variables unset.
- **No layering.** One file, one variable. The shell env > personal override >
  shared vault precedence has no expression here; you would rebuild it in
  whatever reads the file.
- **The blob must be git-tracked.** Flake evaluation only sees tracked files, so
  a freshly re-sealed vault errors with `Path 'secrets/server.env.age' … is not
  tracked by Git` until you `git add` it. Harmless in daily use (the blob is
  committed anyway) but it makes "re-seal, then test" a three-step loop.
- **The ciphertext is copied into the Nix store.** Safe — it is ciphertext, and
  the plaintext goes to `$XDG_RUNTIME_DIR` (tmpfs, `0400`, your user) — but the
  store copy is world-readable, so it is one more place an old blob persists
  after a rotation, alongside git history.

See the [concepts comparison](../README.md#comparison) for the dimension-by-
dimension table, and
[the feasibility assessment](../agenix-migration.md) for what this means for
actually replacing this repo's loader.
