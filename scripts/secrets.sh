#!/bin/bash
# ============================================================================
#  secrets.sh — move the machine secrets that never go into the public dotfiles
# ============================================================================
#
#  export [out-dir]   pack everything below into ONE passphrase-encrypted file
#                     (age -p) — default out-dir: ~/Downloads
#  import <file>      unpack it on a new machine into the right places,
#                     backing up anything that would be overwritten
#  list <file>        show what a bundle holds (files, certificates, GPG keys)
#  gpg [dir]          only the GPG keys, as gpg-<host>-<date>.tar.gz.age (they rarely
#                     change; backup.sh carries everything else on every run)
#
#  What travels:
#    gpg      my secret keys, their public keys and ownertrust (no one else's keys)
#    ssh      ~/.ssh (keys, config, known_hosts), without backups
#    age      ~/Library/Application Support/sops/age/keys.txt
#    master_keys  ~/.master_keys (KeePass keyfiles)
#    wireguard  the wg-quick tunnels in /etc/wireguard/<name>.conf (hop's WireGuard
#             plugin; sudo asks once). Without /etc/wireguard: the WireGuard app's
#             tunnels from the login keychain (macOS asks per tunnel, Always Allow)
#    certs    personal certificates with their private keys from the login keychain,
#             only those issued by CERT_ISSUERS (macOS asks once per private key:
#             enter the login password, Always Allow)
#
#  The .env files (hop, tip) are in the repo as sops-encrypted *.enc;
#  import decrypts them with the age key it just placed (scripts/env.sh).
#
#  AGE_RECIPIENT=age1… (export; the post-quantum key in age-recipient.txt) / AGE_IDENTITY=file (import) replace the passphrase
#  with an age key: backup.sh uses it to export without a prompt.
#  SECRETS_SKIP="gpg …" leaves parts out, SECRETS_ONLY="…" keeps only those
#  (parts: gpg certs wireguard ssh age master_keys).
# ============================================================================

set -uo pipefail

DOTFILES="${DOTFILES:-$HOME/.dotfiles}"
AGE_KEYS="$HOME/Library/Application Support/sops/age/keys.txt"
# Certificates worth carrying: Slovenian qualified e-ID (SIGEN-CA). Apple Development and
# Developer ID stay behind (CI signs releases); proXSign makes its own localhost one.
CERT_ISSUERS="${CERT_ISSUERS:-CN = SIGEN-CA}"

if [[ -t 1 ]]; then
    G=$'\033[38;5;78m'; Y=$'\033[38;5;214m'; R=$'\033[38;5;203m'; D=$'\033[38;5;245m'; B=$'\033[1m'; N=$'\033[0m'
else
    G=""; Y=""; R=""; D=""; B=""; N=""
fi
ok()   { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
skip() { printf '  %s–%s %s\n' "$D" "$N" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; }
die()  { printf '  %s✗ %s%s\n' "$R" "$*" "$N"; exit 1; }

command -v age >/dev/null || die "age is not installed (brew install age)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/secrets.XXXXXX")" || die "mktemp failed"
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

# want <part> — SECRETS_ONLY="a b" keeps only those parts, SECRETS_SKIP="a b" leaves those out
want() {
    if [[ -n "${SECRETS_ONLY:-}" && " $SECRETS_ONLY " != *" $1 "* ]]; then return 1; fi
    if [[ " ${SECRETS_SKIP:-} " == *" $1 "* ]]; then skip "$1 (skipped)"; return 1; fi
    return 0
}

stash() { # stash <src> <name-in-bundle>
    local src="$1" dst="$WORK/bundle/$2"
    if [[ -e "$src" ]]; then
        mkdir -p "$(dirname "$dst")"
        # sockets (sshd's ~/.ssh/agent) cannot be copied and are dropped below — keep cp quiet about them
        cp -Rp "$src" "$dst" 2> >(grep -v 'is a socket' >&2) && ok "$2"
    else
        skip "$2 ${D}(not on this machine)${N}"
    fi
}

# wg_dump <dir> — every wg-quick tunnel (/etc/wireguard), else every WireGuard app tunnel
# from the login keychain, into <dir>/<name>.conf
wg_dump() {
    local dir="$1" acct tun nt=0 f
    if compgen -G "/etc/wireguard/*.conf" >/dev/null; then
        mkdir -p "$dir" && chmod 700 "$dir"
        printf '  %s  sudo reads /etc/wireguard%s\n' "$D" "$N"
        for f in /etc/wireguard/*.conf; do
            # shellcheck disable=SC2024  # root reads, the copy stays the user's (600, private dir)
            if sudo cat "$f" >"$dir/${f##*/}" && grep -q '^\[Interface\]' "$dir/${f##*/}"; then
                chmod 600 "$dir/${f##*/}"; nt=$((nt + 1))
            else
                rm -f "$dir/${f##*/}"; warn "wireguard: ${f##*/} was not readable"
            fi
        done
        if (( nt )); then ok "wireguard ($nt tunnels from /etc/wireguard: $(ls "$dir" | sed 's/\.conf$//' | paste -sd, - | sed 's/,/, /g'))"; else skip "wireguard (no tunnels)"; return 1; fi
        return 0
    fi
    printf '  %s  macOS asks for each tunnel: login password, then Always Allow%s\n' "$D" "$N"
    while IFS= read -r acct; do
        tun="${acct%: *}"
        mkdir -p "$dir" && chmod 700 "$dir"
        # `security -w` prints the config hex-encoded (it has newlines)
        if security find-generic-password -s com.wireguard.macos -a "$acct" -w 2>/dev/null | xxd -r -p >"$dir/$tun.conf" \
            && grep -q '^\[Interface\]' "$dir/$tun.conf"; then
            chmod 600 "$dir/$tun.conf"; nt=$((nt + 1))
        else
            rm -f "$dir/$tun.conf"; warn "wireguard: $tun was not readable"
        fi
    done < <(security dump-keychain 2>/dev/null | awk '/"acct"<blob>=/{a=$0} /"svce"<blob>="com.wireguard.macos"/{sub(/.*"acct"<blob>="/,"",a); sub(/"$/,"",a); print a}')
    if (( nt )); then ok "wireguard ($nt tunnels: $(ls "$dir" | sed 's/\.conf$//' | paste -sd, - | sed 's/,/, /g'))"; else skip "wireguard (no tunnels)"; return 1; fi
}

cmd_export() {
    local out_dir="${1:-$HOME/Downloads}" host out
    host="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
    out="$out_dir/${SECRETS_NAME:-secrets}-$host-$(date +%Y%m%d).tar.gz.age"
    mkdir -p "$WORK/bundle" "$out_dir" || die "cannot create $out_dir"
    printf '\n  %sExporting secrets from %s%s\n\n' "$B" "$host" "$N"

    # gpg
    if ! want gpg; then
        :
    elif command -v gpg >/dev/null && gpg --list-secret-keys --with-colons 2>/dev/null | grep -q '^sec'; then
        mkdir -p "$WORK/bundle/gpg"
        printf '  %s  gpg may ask for each key passphrase%s\n' "$D" "$N"
        local fprs
        fprs=$(gpg --list-secret-keys --with-colons | awk -F: '$1=="sec"{s=1;next} s&&$1=="fpr"{print $10;s=0}')
        # shellcheck disable=SC2086
        gpg --armor --export-secret-keys $fprs >"$WORK/bundle/gpg/secret.asc" || die "gpg secret key export failed"
        # shellcheck disable=SC2086
        gpg --armor --export $fprs >"$WORK/bundle/gpg/public.asc"
        gpg --export-ownertrust | grep -F -f <(printf '%s\n' $fprs) >"$WORK/bundle/gpg/ownertrust.txt"
        ok "gpg ($(wc -w <<<"$fprs" | tr -d ' ') secret keys, no one else's public keys)"
    else
        skip "gpg (no secret keys)"
    fi

    # certificates with private keys (.p12): iCloud Keychain does not carry them
    local login_kc="$HOME/Library/Keychains/login.keychain-db" pass names
    if ! want certs; then
        :
    elif security find-identity 2>/dev/null | grep -qE '^ +[1-9][0-9]* identities found'; then
        pass=$(openssl rand -hex 24)
        printf '  %s  macOS asks for each private key: login password, then Always Allow%s\n' "$D" "$N"
        if security export -k "$login_kc" -t identities -f pkcs12 -P "$pass" -o "$WORK/all.p12" >/dev/null 2>&1; then
            if names=$(python3 "$DOTFILES/scripts/certs.py" split "$WORK/all.p12" "$pass" "$WORK/bundle/certs" "$CERT_ISSUERS"); then
                printf '%s' "$pass" >"$WORK/bundle/certs/password"
                ok "certs ($(grep -c . <<<"$names") with private keys: $(paste -sd, - <<<"$names" | sed 's/,/, /g'))"
            else
                warn "certs: a certificate came without its private key — check the list above"
                [[ -d "$WORK/bundle/certs" ]] && printf '%s' "$pass" >"$WORK/bundle/certs/password"
            fi
        else
            warn "certs: the keychain export was refused — export them by hand in Keychain Access (My Certificates › Export…)"
        fi
        rm -f "$WORK/all.p12"
    else
        skip "certs (no identities in the login keychain)"
    fi

    # WireGuard tunnels: /etc/wireguard (wg-quick), else the WireGuard app's keychain
    want wireguard && wg_dump "$WORK/bundle/wireguard"

    if want ssh; then
        stash "$HOME/.ssh" "ssh"
        # no backups
        rm -f "$WORK/bundle/ssh/"*.bak* "$WORK/bundle/ssh/"*.old "$WORK/bundle/ssh/"*~ 2>/dev/null
    fi
    want age && stash "$AGE_KEYS" "age/keys.txt"
    # KeePass keyfiles (hop/.env: KEEPASS_*_KEY): the databases themselves are backed up elsewhere
    want master_keys && stash "$HOME/.master_keys" "master_keys"

    # never carry sockets or agent junk
    find "$WORK/bundle" \( -type s -o -name '*.sock' \) -delete 2>/dev/null
    rm -rf "$WORK/bundle/ssh/agent"
    find "$WORK/bundle" -mindepth 1 -type d -empty -delete 2>/dev/null
    (cd "$WORK/bundle" && find . -type f | sort) >"$WORK/bundle/MANIFEST"

    if [[ -n "${AGE_RECIPIENT:-}" ]]; then
        tar -C "$WORK/bundle" -czf - . | age -r "$AGE_RECIPIENT" -o "$out" || die "encryption failed"
    else
        printf '\n  %s  choose a passphrase — you need it on the new machine%s\n' "$D" "$N"
        tar -C "$WORK/bundle" -czf - . | age -p -o "$out" || die "encryption failed"
    fi
    chmod 600 "$out"
    printf '\n  %s✓ %s%s  %s(%s)%s\n' "$G$B" "$out" "$N" "$D" "$(du -h "$out" | cut -f1 | tr -d ' ')" "$N"
    printf '  %s  copy it to the new machine (USB / AirDrop), run: just secrets-import <file>, then delete it%s\n\n' "$D" "$N"
}

place() { # place <name-in-bundle> <dest> <mode>
    local src="$WORK/bundle/$1" dst="$2" mode="$3"
    [[ -e "$src" ]] || { skip "$1 ${D}(not in the bundle)${N}"; return 0; }
    mkdir -p "$(dirname "$dst")"
    if [[ -e "$dst" ]] && ! diff -rq "$src" "$dst" >/dev/null 2>&1; then
        mv "$dst" "$dst.bak-$(date +%Y%m%d-%H%M%S)" && warn "existing ${dst/#$HOME/~} kept as .bak-*"
    fi
    rm -rf "$dst"
    cp -Rp "$src" "$dst"
    chmod "$mode" "$dst"
    ok "$1 ${D}→ ${dst/#$HOME/~}${N}"
}

cmd_import() {
    local file="${1:-}"
    [[ -f "$file" ]] || die "usage: secrets.sh import <secrets-….tar.gz.age>"
    printf '\n  %sImporting secrets from %s%s\n\n' "$B" "$(basename "$file")" "$N"
    mkdir -p "$WORK/bundle"
    if [[ -n "${AGE_IDENTITY:-}" ]]; then
        age -d -i "$AGE_IDENTITY" "$file" | tar -C "$WORK/bundle" -xzf - || die "decryption failed"
    else
        age -d "$file" | tar -C "$WORK/bundle" -xzf - || die "decryption failed (wrong passphrase?)"
    fi

    # ssh: directory 700, private keys 600, the rest 644
    if [[ -d "$WORK/bundle/ssh" ]]; then
        place "ssh" "$HOME/.ssh" 700
        find "$HOME/.ssh" -type f -exec chmod 600 {} \;
        find "$HOME/.ssh" -type f \( -name '*.pub' -o -name 'known_hosts*' \) -exec chmod 644 {} \;
    fi
    place "age/keys.txt" "$AGE_KEYS" 600
    place "master_keys" "$HOME/.master_keys" 700
    [[ -d "$HOME/.master_keys" ]] && chmod 600 "$HOME/.master_keys/"* 2>/dev/null

    if [[ -f "$WORK/bundle/gpg/secret.asc" ]]; then
        command -v gpg >/dev/null || die "gpg is not installed — run the bootstrap's Homebrew step first"
        mkdir -p "$HOME/.gnupg" && chmod 700 "$HOME/.gnupg"
        gpg --batch --import "$WORK/bundle/gpg/public.asc" 2>/dev/null
        gpg --batch --import "$WORK/bundle/gpg/secret.asc" 2>/dev/null || warn "gpg secret key import reported problems"
        gpg --import-ownertrust "$WORK/bundle/gpg/ownertrust.txt" 2>/dev/null
        ok "gpg ($(gpg --list-secret-keys --with-colons 2>/dev/null | grep -c '^sec') secret keys in the keyring)"
    else
        skip "gpg (not in the bundle)"
    fi
    if compgen -G "$WORK/bundle/wireguard/*.conf" >/dev/null; then
        # wg-quick configs for hop's WireGuard plugin: root-owned, 600, existing ones kept aside
        printf '  %s  sudo installs the tunnels into /etc/wireguard%s\n' "$D" "$N"
        local f n=0 bak
        bak="/etc/wireguard/backup-$(date +%Y%m%d%H%M%S)"
        sudo install -d -m 755 -o root -g wheel /etc/wireguard
        for f in "$WORK/bundle/wireguard/"*.conf; do
            if sudo test -e "/etc/wireguard/${f##*/}"; then
                sudo install -d -m 700 -o root -g wheel "$bak" && sudo mv "/etc/wireguard/${f##*/}" "$bak/"
            fi
            sudo install -m 600 -o root -g wheel "$f" /etc/wireguard/ && n=$((n + 1))
        done
        ok "wireguard ($n tunnels in /etc/wireguard)"
        warn "wireguard: run 'hop wg helper install' to toggle them without a password"
    else
        skip "wireguard (not in the bundle)"
    fi

    if compgen -G "$WORK/bundle/certs/*.p12" >/dev/null; then
        local p12 failed=()
        for p12 in "$WORK/bundle/certs/"*.p12; do
            # -A: apps may use the key without asking (browsers, proXSign)
            security import "$p12" -k "$HOME/Library/Keychains/login.keychain-db" -f pkcs12 \
                -P "$(cat "$WORK/bundle/certs/password")" -A >/dev/null 2>&1 || failed+=("$p12")
        done
        if (( ${#failed[@]} == 0 )); then
            ok "certs → login keychain ($(ls "$WORK/bundle/certs/"*.p12 | wc -l | tr -d ' ') with private keys)"
        else
            mkdir -p "$HOME/Desktop/certs-import" && chmod 700 "$HOME/Desktop/certs-import"
            cp "${failed[@]}" "$WORK/bundle/certs/password" "$HOME/Desktop/certs-import/"
            warn "${#failed[@]} certs did not import — open them from ~/Desktop/certs-import (password in the file next to them), then delete the folder"
        fi
    else
        skip "certs (not in the bundle)"
    fi

    if [[ -f "$AGE_KEYS" ]] && command -v sops >/dev/null; then
        bash "$DOTFILES/scripts/env.sh" decrypt || warn "the .env files did not decrypt — run: just decrypt"
    else
        warn "sops or the age key missing — decrypt the .env files later: just decrypt"
    fi
    printf '\n  %s✓ done%s %s— delete %s now%s\n\n' "$G$B" "$N" "$D" "$file" "$N"
}

cmd_list() {
    local file="${1:-}" p12 pw has
    [[ -f "$file" ]] || die "usage: secrets.sh list <secrets-….tar.gz.age>"
    mkdir -p "$WORK/bundle"
    if [[ -n "${AGE_IDENTITY:-}" ]]; then age -d -i "$AGE_IDENTITY" "$file"; else age -d "$file"; fi \
        | tar -C "$WORK/bundle" -xzf - || die "decryption failed (wrong passphrase?)"
    printf '\n  %sFiles%s\n' "$B" "$N"
    sed 's#^\./#    #' "$WORK/bundle/MANIFEST"
    if compgen -G "$WORK/bundle/certs/*.p12" >/dev/null; then
        printf '\n  %sCertificates%s\n' "$B" "$N"
        pw="$(cat "$WORK/bundle/certs/password")"
        for p12 in "$WORK/bundle/certs/"*.p12; do
            has="no private key"
            openssl pkcs12 -in "$p12" -passin "pass:$pw" -nocerts -nodes 2>/dev/null | grep -q 'PRIVATE KEY' && has="private key ✓"
            openssl pkcs12 -in "$p12" -passin "pass:$pw" -nokeys 2>/dev/null | openssl x509 -noout -subject -issuer -enddate -nameopt utf8,sep_comma_plus,space_eq 2>/dev/null \
                | awk -v has="$has" -F'CN = ' '/^subject/{split($2,a,/[,+]/);s=a[1]} /^issuer/{split($2,a,/[,+]/);i=a[1]} /^notAfter/{sub(/notAfter=/,"");e=$0} END{printf "    %-22s ← %-14s until %s  (%s)\n", s, i, e, has}'
        done
    fi
    if compgen -G "$WORK/bundle/wireguard/*.conf" >/dev/null; then
        printf '\n  %sWireGuard tunnels%s\n' "$B" "$N"
        for p12 in "$WORK/bundle/wireguard/"*.conf; do
            printf '    %-14s %s\n' "$(basename "$p12" .conf)" "$(grep -m1 -i '^Endpoint' "$p12" | sed 's/^[^=]*= *//')"
        done
    fi
    if [[ -f "$WORK/bundle/gpg/secret.asc" ]]; then
        printf '\n  %sGPG secret keys%s\n' "$B" "$N"
        gpg --show-keys "$WORK/bundle/gpg/secret.asc" 2>/dev/null | grep -E '^(sec|uid)' | sed 's/^/    /' 
    fi
    printf '\n'
}

case "${1:-}" in
    export) shift; cmd_export "$@" ;;
    list)   shift; cmd_list "$@" ;;
    gpg)    shift; SECRETS_ONLY=gpg SECRETS_NAME=gpg cmd_export "$@" ;;
    import) shift; cmd_import "$@" ;;
    *) sed -n '3,27p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
