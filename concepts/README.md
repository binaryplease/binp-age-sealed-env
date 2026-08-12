# concepts/

Each secrets-management approach this repo compares lives in its own folder here,
so a concept can be read (and later extended) on its own:

- [`age-sealed-env/`](age-sealed-env/README.md) — **the current method**: the
  pattern this repo implements. Bun files that decrypt an `age` vault into
  `process.env` at app startup, no Nix at runtime.
- [`agenix/`](agenix/README.md) — **agenix**: the Nix-native approach this
  pattern is modeled on. A NixOS module that decrypts `age` secrets to files at
  system activation.
- [`agenix-shell/`](agenix-shell/README.md) — **agenix-shell**: agenix's storage
  and rules, but decrypted with the *developer's* key when you enter a
  `nix develop` shell — no NixOS, no activation, no root.

New approaches get a new folder next to these; the comparison below grows a
column per concept.

Whether agenix (plus a Nix-packaged CLI) could *replace* the current method
outright is answered, with the experiments behind it, in
[`agenix-migration.md`](agenix-migration.md).

## Comparison

All three encrypt secrets to SSH public keys and commit the ciphertext to git;
all three let you add or remove readers by editing a recipient list and
re-sealing. The difference is what sits *around* `age`: the current method is a
handful of Bun files that inject into `process.env`, agenix is a Nix module that
decrypts to files at system activation, and agenix-shell decrypts to files when
you enter a devShell.

| Dimension | This method (age-sealed-env) | agenix | agenix-shell |
|---|---|---|---|
| Where secrets live | In your repo, `age`-encrypted (versioned, reviewable, one source of truth) | In your repo, `age`-encrypted — same | In your repo, `age`-encrypted — same |
| Recipients declared in | `secrets/recipients.txt` — a plain list of SSH public keys | `secrets.nix` — a Nix expression mapping each `*.age` to its `publicKeys` | `secrets.nix` — agenix's, unchanged |
| Identity used to decrypt | The developer's **personal** SSH key (`~/.ssh/id_ed25519`) | The **host** SSH key on the NixOS machine | The developer's **personal** SSH key — same as this method |
| Where decrypted values land | `process.env`, in-process, at app startup | Files under `/run/agenix/<name>`, at NixOS/home-manager activation | A `0400` file under `$XDG_RUNTIME_DIR/agenix-shell/…`, at `nix develop` entry |
| How values become env vars | Parsed as dotenv and merged into `process.env` | Whatever reads the file does it (systemd `EnvironmentFile`) | One var per *file*, holding the whole blob; splitting it into keys is on you |
| Runtime dependency | Bun + one `age`-compatible binary (or `nix` as an automatic fallback) | Nix + a NixOS/home-manager activation | Nix + a flake, but no NixOS and no root |
| Editing workflow | `unseal` → edit plaintext → `seal` (plaintext deleted on seal) | `agenix -e secret.age` (decrypt, edit, re-encrypt in one step) | `ragenix -e secret.age` — agenix's, and it keeps the armor |
| Works outside a Nix shell / NixOS | Yes — any cwd, cron, CI, macOS | Only where the system was activated | No — only inside that flake's devShell |
| Fail-loud on a missing secret | `ensureEnv()` / `ensure-env --check` exits non-zero, naming the key | None (a service starts without its `EnvironmentFile`) | None — warns, then starts the shell anyway |
| Coupling | None — drop the files into any Bun project | Requires Nix and the agenix module wired into your system config | Requires the project to have a flake |
| Diffs | Readable text (ASCII-armored), so rotations show up in code review | Readable text **only with `ragenix`** — bash `agenix` 0.15 writes binary | Same as agenix — the CLI decides |
| Best for | App-level env vars, non-Nix teams and CI | NixOS system-service secrets, declarative hosts | Onboarding developers into a flake-based project |

The current method is the convenience of agenix (encrypt to SSH keys,
edit-and-reseal) without requiring Nix to be in the loop at runtime.
