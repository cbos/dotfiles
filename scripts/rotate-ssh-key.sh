#!/usr/bin/env bash
# Replace an old SSH key with a new (Bitwarden) key on one or more servers.
# Handles both ~/.ssh/authorized_keys and ~/.ssh/authorized_keys.d/.
#
# Usage: ./rotate-ssh-key.sh myserver otherserver user@1.2.3.4
#
# Before running: update ~/.ssh/config so these hosts already point at the new
# key (IdentityFile ~/.ssh/bw_server.pub, IdentitiesOnly yes), and make sure
# Bitwarden is unlocked.

set -euo pipefail

NEW_PUB=~/.ssh/bw_server.pub     # new key (public part; private key lives in Bitwarden)
OLD_PRIV=~/.ssh/id_rsa        # old key (private key file on disk)
KEY_NAME=bitwarden-cb        # file name used inside authorized_keys.d

NEW_KEY=$(head -n1 "$NEW_PUB")
OLD_BLOB=$(awk '{print $2}' "${OLD_PRIV}.pub")   # the unique base64 part of the old key

case "$NEW_KEY" in *"'"*) echo "New key comment contains a single quote; please remove it." >&2; exit 1;; esac

for host in "$@"; do
  echo "=== $host"

  # 1. Add the new key, logging in with the old one.
  #    Goes into authorized_keys.d/$KEY_NAME if that folder exists, else authorized_keys.
  ssh -o IdentityFile="$OLD_PRIV" "$host" sh -s -- "'$NEW_KEY'" "'$KEY_NAME'" <<'REMOTE'
set -eu
key=$1; name=$2
umask 077
mkdir -p ~/.ssh
if [ -d ~/.ssh/authorized_keys.d ]; then
  dest=~/.ssh/authorized_keys.d/$name
else
  dest=~/.ssh/authorized_keys
fi
if [ -f "$dest" ] && grep -qF "$key" "$dest"; then
  echo "new key already present in $dest"
else
  # make sure we don't glue our key onto a last line without a newline
  if [ -s "$dest" ] && [ -n "$(tail -c1 "$dest")" ]; then echo >> "$dest"; fi
  printf '%s\n' "$key" >> "$dest"
  echo "new key added to $dest"
fi
chmod 600 "$dest"
if command -v restorecon >/dev/null 2>&1; then restorecon -R ~/.ssh || true; fi
REMOTE

  # 2. Check that the new key works on its own (BatchMode = no password fallback).
  if ! ssh -o BatchMode=yes "$host" true; then
    echo "!!! New key does NOT work on $host - old key left in place." >&2
    echo "    (If it went into authorized_keys.d: sshd may not read that folder, see 'sshd -T | grep -i authorizedkeys'.)" >&2
    continue
  fi

  # 3. Remove the old key from authorized_keys, authorized_keys2 and every file in authorized_keys.d.
  #    Backups go to a separate folder: a backup inside authorized_keys.d would still be read by sshd!
  ssh "$host" sh -s -- "'$OLD_BLOB'" <<'REMOTE'
set -eu
blob=$1
bak=~/.ssh/key-rotation-backup-$(date +%Y%m%d-%H%M%S)
found=0
for f in ~/.ssh/authorized_keys ~/.ssh/authorized_keys2 ~/.ssh/authorized_keys.d/*; do
  [ -f "$f" ] || continue
  grep -qF "$blob" "$f" || continue
  found=1
  mkdir -p "$bak"; chmod 700 "$bak"
  case "$f" in
    */authorized_keys.d/*) b="$bak/d_$(basename "$f")" ;;
    *)                     b="$bak/$(basename "$f")" ;;
  esac
  cp -p "$f" "$b"
  grep -vF "$blob" "$b" > "$f" || true
  case "$f" in
    */authorized_keys.d/*)
      if [ ! -s "$f" ]; then rm -f "$f"; echo "deleted $f (it only held the old key)"; continue; fi ;;
  esac
  echo "old key removed from $f"
done
if [ "$found" = 1 ]; then echo "backups in $bak"; else echo "old key not found in any authorized_keys file"; fi
REMOTE

  # 4. Confirm the old key is now rejected (catches keys stored in places we didn't look).
  if ssh -o IdentityAgent=none -o IdentitiesOnly=yes -i "$OLD_PRIV" \
         -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
         "$host" true 2>/dev/null; then
    echo "!!! Old key is STILL accepted on $host - check 'sudo sshd -T | grep -i authorizedkeys' for other key locations." >&2
  else
    echo "--- $host done: new key works, old key rejected"
  fi
done
