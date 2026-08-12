# nix/ensure-env.nix — the `ensure-env` CLI, built by Nix instead of shipped as
# a repo script.
#
# The TypeScript CLI (`scripts/ensure-env.ts`) has to find an `age` binary, find
# your SSH identities, and be reachable on $PATH — which in practice means a
# checkout of this repo plus Bun plus a PATH entry pointing into it. All three
# of those are packaging problems, and Nix is the tool for packaging problems:
# here `age` is pinned by the derivation, the script is self-contained in the
# store, and `environment.systemPackages` (or `nix run`) puts it on $PATH with
# no checkout anywhere.
#
# What it deliberately does NOT change is the contract. Same flags, same output
# formats, same precedence (shell env > personal override > shared vault), same
# fail-loud exit — so a consumer cannot tell which implementation answered. The
# two differences are called out in the README: a bare invocation prints help
# (instead of exiting 2), and the vault directory is discovered rather than
# resolved relative to the script, because a store path has no project next to
# it.
#
# The vault is never sourced or eval'd. It is parsed as a dotenv document, in
# memory, exactly as the loader does — a secret value containing `$(...)` is
# data, not code.
{
  lib,
  writeShellApplication,
  age,
  coreutils,
  # Bake in a vault location, for a consumer that always has one in the same
  # place (a NixOS module, a service user's home). Left null, the CLI discovers
  # the vault from $VAULT_SECRETS_DIR or by walking up from the working
  # directory, which is what makes it work from inside any project checkout.
  defaultSecretsDir ? null,
}:
writeShellApplication {
  name = "ensure-env";

  # age is pinned here, so the TypeScript loader's $AGE_BIN -> age -> rage ->
  # `nix run nixpkgs#age` resolution chain has nothing left to resolve. $AGE_BIN
  # survives as an escape hatch only.
  runtimeInputs = [
    age
    coreutils
  ];

  text = ''
    # The Go `age` this derivation pins; $AGE_BIN overrides it (e.g. to point at
    # a `rage` build). LC_ALL=C is forced on every child below because rage's
    # locale_config dependency can panic parsing the macOS NSLocale before it
    # ever decrypts; it is a no-op for Go age.
    readonly AGE_DEFAULT=${lib.getExe age}
    readonly BAKED_SECRETS_DIR=${if defaultSecretsDir == null then ''""'' else lib.escapeShellArg defaultSecretsDir}

    AGE=''${AGE_BIN:-$AGE_DEFAULT}
    readonly AGE

    # Every diagnostic goes to stderr: stdout carries `export`/dotenv lines that
    # a shell eval's or a dotenv parser reads, so one stray line there corrupts
    # the caller's environment.
    warn() { printf '%s\n' "$*" >&2; }

    HELP="ensure-env — load the age vault and guarantee named secrets are set.

    Usage:
      ensure-env KEY [KEY...]      verify + print 'export KEY=value' lines on stdout
      ensure-env --dotenv KEY...   verify + print 'KEY=\"value\"' dotenv lines on stdout
      ensure-env --all             every secret sealed in the vault (no need to name them)
      ensure-env --list            list available secret names + their source (no values)
      ensure-env --check KEY...    verify only; print nothing on success
      ensure-env -h | --help       show this help

    Any shell (default shell-export format, eval it — capture first so a missing
    key aborts before the eval):
      secrets=\"\$(ensure-env EXAMPLE_API_KEY)\" || exit 1
      eval \"\$secrets\"

    Dotenv consumers that parse stdout directly (the --dotenv right-hand side is a
    JSON string literal, so JSON.parse decodes it exactly):
      ensure-env --dotenv --all

    The vault is found via \$VAULT_SECRETS_DIR, else the directory baked in at
    build time, else the nearest 'secrets/' directory at or above the working
    directory that holds a '*.env.age'.

    Environment:
      VAULT_SECRETS_DIR      the secrets/ directory to read (skips discovery)
      VAULT_USER             login name used to find secrets/user.<name>.env.age
      VAULT_AGE_IDENTITIES   comma/colon-separated SSH keys to decrypt with
      AGE_BIN                an age-compatible binary to use instead of the pinned one

    Missing keys print an actionable message to stderr and exit non-zero, so the
    caller fails loudly. Vault logs go to stderr; stdout stays eval-safe."

    # ---------------------------------------------------------------- arguments
    check_only=false
    dotenv_format=false
    all_from_vault=false
    list_only=false
    declare -a required_names=()

    # Bare invocation prints help rather than erroring: a user typing the command
    # name wants to learn what it does.
    if [ $# -eq 0 ]; then
      printf '%s\n' "$HELP"
      exit 0
    fi

    for arg in "$@"; do
      case $arg in
        -h | --help)
          printf '%s\n' "$HELP"
          exit 0
          ;;
        --check) check_only=true ;;
        --dotenv) dotenv_format=true ;;
        --all) all_from_vault=true ;;
        --list) list_only=true ;;
        -*)
          warn "ensure-env: unknown flag '$arg'. Run ensure-env --help."
          exit 2
          ;;
        *) required_names+=("$arg") ;;
      esac
    done

    # With --all or --list the key list comes from the vault, so an empty explicit
    # list is fine for those; otherwise there is nothing to guarantee.
    if [ ''${#required_names[@]} -eq 0 ] && [ "$all_from_vault" = false ] && [ "$list_only" = false ]; then
      warn "ensure-env: no secret names given. Run ensure-env --help."
      exit 2
    fi

    # ------------------------------------------------------------ vault location
    # A store path has no project next to it, so the vault cannot be resolved
    # relative to this script the way the TypeScript CLI resolves it (ADR-0011).
    # Explicit configuration wins, then a build-time default, then discovery from
    # the working directory — which is what lets one installed binary serve every
    # project checkout on the machine.
    # Plain globbing, not `compgen -G`: the non-interactive bash this script runs
    # under is built without the programmable-completion builtins, so compgen is
    # not available. An unmatched glob stays literal, and the -e test rejects it.
    discover_secrets_dir() {
      local dir=$PWD candidate
      while :; do
        for candidate in "$dir"/secrets/*.env.age; do
          if [ -e "$candidate" ]; then
            printf '%s' "$dir/secrets"
            return 0
          fi
        done
        [ "$dir" = "/" ] && return 1
        dir=$(dirname "$dir")
      done
    }

    secrets_dir=""
    if [ -n "''${VAULT_SECRETS_DIR:-}" ]; then
      secrets_dir=$VAULT_SECRETS_DIR
    elif [ -n "$BAKED_SECRETS_DIR" ]; then
      secrets_dir=$BAKED_SECRETS_DIR
    else
      secrets_dir=$(discover_secrets_dir) || secrets_dir=""
    fi

    # ------------------------------------------------------------- vault layers
    user_name=''${VAULT_USER:-$(id -un)}
    declare -a layer_files=()
    declare -a layer_labels=()
    if [ -n "$secrets_dir" ]; then
      # Highest precedence first — the merge below is "first layer wins", so the
      # personal override has to be read before the shared vault.
      if [ -f "$secrets_dir/user.$user_name.env.age" ]; then
        layer_files+=("$secrets_dir/user.$user_name.env.age")
        layer_labels+=("personal ($user_name)")
      fi
      if [ -f "$secrets_dir/server.env.age" ]; then
        layer_files+=("$secrets_dir/server.env.age")
        layer_labels+=("shared")
      fi
    fi

    # --------------------------------------------------------------- identities
    declare -a identity_flags=()
    collect_identities() {
      local raw candidate home
      # $HOME is not guaranteed: this runs from cron, from CI, and from daemons
      # that start with a near-empty environment. Without a home there are no
      # default identities to try, which is a warning below, not a crash here.
      home=''${HOME:-}
      if [ -n "''${VAULT_AGE_IDENTITIES:-}" ]; then
        raw=''${VAULT_AGE_IDENTITIES//:/,}
      elif [ -n "$home" ]; then
        raw="$home/.ssh/id_ed25519,$home/.ssh/id_rsa"
      else
        raw=""
      fi
      local old_ifs=$IFS
      IFS=','
      for candidate in $raw; do
        [ -n "$candidate" ] && [ -r "$candidate" ] && identity_flags+=(-i "$candidate")
      done
      IFS=$old_ifs
    }
    collect_identities

    # ------------------------------------------------------------------ loading
    # key -> value and key -> source layer, plus the discovery order (associative
    # arrays have none, and --list reports layers in precedence order).
    declare -A vault_value=()
    declare -A vault_source=()
    declare -a vault_order=()

    # Strip surrounding whitespace, then one layer of matching quotes — the same
    # normalisation the TypeScript parseDotenv does.
    shopt -s extglob
    trim() {
      local value=$1
      value=''${value##+([[:space:]])}
      value=''${value%%+([[:space:]])}
      printf '%s' "$value"
    }

    decrypt_layer() {
      local file=$1 errors plaintext
      errors=$(mktemp)
      if ! plaintext=$(LC_ALL=C "$AGE" --decrypt "''${identity_flags[@]}" "$file" 2> "$errors"); then
        warn "[secrets] failed to decrypt $file (no matching identity?): $(tr '\n' ' ' < "$errors")"
        rm -f "$errors"
        return 1
      fi
      rm -f "$errors"
      printf '%s' "$plaintext"
    }

    load_layer() {
      local file=$1 label=$2 plaintext line key value
      plaintext=$(decrypt_layer "$file") || return 0
      while IFS= read -r line; do
        line=''${line%$'\r'}
        line=$(trim "$line")
        [ -z "$line" ] && continue
        case $line in \#*) continue ;; esac
        case $line in *=*) ;; *) continue ;; esac
        key=''${line%%=*}
        value=''${line#*=}
        key=''${key##+(export)+([[:space:]])}
        key=$(trim "$key")
        value=$(trim "$value")
        # One layer of matching surrounding quotes, single or double.
        case $value in
          \"*\") [ ''${#value} -ge 2 ] && value=''${value:1:''${#value}-2} ;;
          \'*\') [ ''${#value} -ge 2 ] && value=''${value:1:''${#value}-2} ;;
        esac
        # Empty values are intentionally not exported, and the first layer to
        # define a key wins, so the personal override beats the shared vault.
        [ -z "$key" ] && continue
        [ -z "$value" ] && continue
        if [ -z "''${vault_value[$key]+set}" ]; then
          vault_value[$key]=$value
          vault_source[$key]=$label
          vault_order+=("$key")
        fi
      done <<< "$plaintext"
    }

    load_vault() {
      if [ ''${#layer_files[@]} -eq 0 ]; then
        if [ -z "$secrets_dir" ]; then
          warn "[secrets] no secrets/ directory found (set \$VAULT_SECRETS_DIR); nothing to load."
        else
          warn "[secrets] no $secrets_dir/server.env.age (or personal override); nothing to load."
        fi
        return 0
      fi
      if [ ''${#identity_flags[@]} -eq 0 ]; then
        warn "[secrets] no readable SSH identity (tried \$VAULT_AGE_IDENTITIES, ~/.ssh/id_ed25519, ~/.ssh/id_rsa) — cannot decrypt the sealed env file(s)."
        return 0
      fi
      local index
      for index in "''${!layer_files[@]}"; do
        load_layer "''${layer_files[$index]}" "''${layer_labels[$index]}"
      done
    }
    load_vault

    # ------------------------------------------------------------------- --list
    # A read-only inspection: names and their source layer, never a value.
    if [ "$list_only" = true ]; then
      if [ ''${#vault_order[@]} -eq 0 ]; then
        warn "ensure-env: --list found no vault secrets (nothing sealed, or no age identity — see the [secrets] warning above)."
        exit 1
      fi
      width=0
      for key in "''${vault_order[@]}"; do
        [ ''${#key} -gt "$width" ] && width=''${#key}
      done
      for key in "''${vault_order[@]}"; do
        printf '%-*s  %s\n' "$width" "$key" "''${vault_source[$key]}"
      done
      exit 0
    fi

    # -------------------------------------------------------------------- --all
    # Expands to every key the vault defines, unioned with any explicitly named
    # ones. The guarantee below still applies to each, with shell-env precedence.
    if [ "$all_from_vault" = true ]; then
      if [ ''${#vault_order[@]} -eq 0 ]; then
        warn "ensure-env: --all found no vault secrets to load (nothing sealed, or no age identity — see the [secrets] warning above)."
        exit 1
      fi
      for key in "''${vault_order[@]}"; do
        already=false
        for name in ''${required_names[@]+"''${required_names[@]}"}; do
          [ "$name" = "$key" ] && already=true && break
        done
        [ "$already" = false ] && required_names+=("$key")
      done
    fi

    # -------------------------------------------------------------- the guarantee
    # Precedence: a non-empty value already in this process's environment wins
    # over the vault, which is how a shell-exported override beats a sealed one.
    declare -A resolved=()
    declare -a missing=()
    for name in "''${required_names[@]}"; do
      current=''${!name:-}
      if [ -n "$current" ]; then
        resolved[$name]=$current
      elif [ -n "''${vault_value[$name]+set}" ]; then
        resolved[$name]=''${vault_value[$name]}
      else
        missing+=("$name")
      fi
    done

    if [ ''${#missing[@]} -gt 0 ]; then
      names=$(printf '%s, ' "''${missing[@]}")
      names=''${names%, }
      plural="secrets"
      [ ''${#missing[@]} -eq 1 ] && plural="secret"
      vault_hint=''${secrets_dir:-secrets}/server.env.age
      {
        printf '[ensure-env] Missing required %s: %s\n\n' "$plural" "$names"
        printf 'Add them to the age vault:\n'
        printf '  ragenix -e %s          # decrypt, edit, re-encrypt in one step\n' "$vault_hint"
        printf '  # …then set %s=… in the editor that opens\n\n' "''${missing[0]}"
        printf '…or export it in your shell:  export %s=…\n' "''${missing[0]}"
      } >&2
      exit 1
    fi

    [ "$check_only" = true ] && exit 0

    # ------------------------------------------------------------------- output
    # Both formats quote the value so arbitrary secret bytes survive the consumer
    # intact. Neither ever runs it.
    if [ "$dotenv_format" = true ]; then
      # KEY="value" with C-style double-quote escaping — the escapes a dotenv
      # parser resolves inside double quotes, and a strict subset of JSON string
      # escaping, so a consumer can JSON.parse the right-hand side. Backslashes
      # go first so the ones added afterwards are not re-escaped.
      for name in "''${required_names[@]}"; do
        value=''${resolved[$name]}
        value=''${value//\\/\\\\}
        value=''${value//\"/\\\"}
        value=''${value//$'\t'/\\t}
        value=''${value//$'\r'/\\r}
        printf '%s="%s"\n' "$name" "$value"
      done
    else
      # export KEY='value' with the standard close-escape-reopen idiom for an
      # embedded single quote, so `eval` reproduces the value byte for byte.
      for name in "''${required_names[@]}"; do
        value=''${resolved[$name]}
        value=''${value//\'/\'\\\'\'}
        printf "export %s='%s'\n" "$name" "$value"
      done
    fi
  '';

  meta = {
    description = "Load an age-sealed env vault and guarantee named secrets are set";
    mainProgram = "ensure-env";
  };
}
