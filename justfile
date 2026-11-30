# Encrypt backup.sh (age) and the .env files (sops: hop/.env, hop/snippets.json5, tip/.env) into their .enc copies.
encrypt:
    [ ! -f backup.sh ] || age -r age16td0lf6gaycxwef5ga3yhkjxrrcmptrcu25g4s9zg5wcm0qzf4uqdj94pf -o backup.sh.enc backup.sh
    bash scripts/env.sh encrypt

# Decrypt backup.sh and the .env files from their .enc copies (needs the age key).
decrypt:
    age --decrypt -i "$HOME/Library/Application Support/sops/age/keys.txt" -o backup.sh backup.sh.enc
    bash scripts/env.sh decrypt

# Edit an encrypted .env in place (e.g. just edit-env hop/.env), then refresh the decrypted copy.
edit-env path:
    SOPS_AGE_KEY_FILE="$HOME/Library/Application Support/sops/age/keys.txt" sops edit --input-type dotenv --output-type dotenv {{path}}.enc
    bash scripts/env.sh decrypt

# This Mac's Brewfile: hosts/<host>/Brewfile (host = bootstrap's choice, else the hostname).
brewfile := "hosts/" + `cat ~/.config/dotfiles/host 2>/dev/null || scutil --get LocalHostName | tr '[:upper:]' '[:lower:]'` + "/Brewfile"

# Snapshot everything installed (formulae, casks, taps, mas, go, npm, vscode) into this Mac's Brewfile,
# then append the hand-written <Brewfile>.extra (notes, apps outside Homebrew) when it exists.
# npm globals come from Homebrew's node, not fnm's. Untrusted taps make the dump drop their formulae.
brew-dump:
    #!/usr/bin/env bash
    set -euo pipefail
    untrusted=$(brew tap-info --installed --json | jq -r '.[] | select(.trusted == false) | .name')
    if [ -n "$untrusted" ]; then echo "untrusted taps (run: brew trust --tap <tap>):"; echo "$untrusted"; exit 1; fi
    PATH="$(brew --prefix)/bin:$PATH" brew bundle dump --file {{brewfile}} --force
    if [ -f {{brewfile}}.extra ]; then { echo; cat {{brewfile}}.extra; } >> {{brewfile}}; fi

# What this Mac's Brewfile lists but is not installed on this machine.
brew-check:
    brew bundle check --file {{brewfile}} --verbose

# What is installed but missing from this Mac's Brewfile (dry run; add --force to uninstall it).
brew-extra:
    brew bundle cleanup --file {{brewfile}}

# Taps Homebrew currently ignores because they are not trusted.
brew-untrusted:
    brew tap-info --installed --json | jq -r '.[] | select(.trusted == false) | .name'

# Pack GPG keys, ~/.ssh, the age key, WireGuard tunnels and the keychain certificates (.p12) into one passphrase-encrypted file (the .env files come from the repo).
secrets-export out_dir="~/Downloads":
    bash scripts/secrets.sh export {{out_dir}}

# Unpack a secrets bundle from `just secrets-export` into place on this machine.
secrets-import file:
    bash scripts/secrets.sh import {{file}}

# Show what a secrets bundle holds: files, certificates (with or without private key), GPG keys.
secrets-list file:
    bash scripts/secrets.sh list {{file}}

# Only the GPG keys, encrypted to the sops age key (backup.sh carries every other secret on each run).
secrets-gpg out_dir="~/Downloads":
    AGE_RECIPIENT=age16td0lf6gaycxwef5ga3yhkjxrrcmptrcu25g4s9zg5wcm0qzf4uqdj94pf bash scripts/secrets.sh gpg {{out_dir}}
