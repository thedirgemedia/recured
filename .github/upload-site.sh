#!/usr/bin/env bash
# Replaces one file, index.html in FTP_DIR, with the newest build in this repository.
# It never deletes anything, and stops unless the index.html already there is a recured
# build, so a wrong FTP_DIR cannot overwrite another page of the site.
set -euo pipefail
export LC_ALL=C

fail() { echo "::error::$*"; exit 1; }

for v in FTP_HOST FTP_USER FTP_PASSWORD FTP_DIR; do
  [ -n "${!v:-}" ] || fail "The repository secret $v is missing."
done

# Newest by name: recured-YYYY-MM-DD<letter>.html sorts by date, then letter.
new=$(printf '%s\n' recured-????-??-??[a-z].html | sort | tail -n 1)
[ -s "$new" ] || fail "No recured build found."
name=${new#recured-}; name=${name%.html}
grep -qF "const BUILD = 'recured $name'" "$new" || fail "BUILD inside $new does not match its file name."

dir=${FTP_DIR#/}; dir=${dir%/}
url="ftp://$FTP_HOST/${dir:+$dir/}"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# The login goes to curl on stdin, so it is never on a command line.
# --ssl-reqd: explicit FTPS, and no login at all if the server will not encrypt.
ftp() {
  local login="$FTP_USER:$FTP_PASSWORD"
  login=${login//\\/\\\\}; login=${login//\"/\\\"}
  printf 'user = "%s"\n' "$login" |
    curl -K - --ssl-reqd --silent --show-error --connect-timeout 30 --max-time 240 "$@"
}

# After a certificate mismatch: the names that would match. Sends no login.
show_names() {
  local host=${FTP_HOST%%:*} port=21 ip
  [ "$host" = "$FTP_HOST" ] || port=${FTP_HOST##*:}
  echo "Names on the server's certificate:"
  timeout 20 openssl s_client -starttls ftp -connect "$host:$port" </dev/null 2>/dev/null |
    openssl x509 -noout -subject -issuer -ext subjectAltName 2>/dev/null || echo "  (could not read it)"
  ip=$(getent ahostsv4 "$host" | awk 'NR == 1 { print $1 }') || true
  echo "The server's address is also known as: $(getent hosts "${ip:-none}" | awk '{ print $2 }' || true)"
}

# After a wrong FTP_DIR: look for the folder that holds a recured build, at most two
# levels down. This log is public, so it names only a folder that matches.
names() {
  ftp --list-only "ftp://$FTP_HOST/$1" 2>/dev/null | tr -d '\r' |
    grep -E '^[A-Za-z0-9_][A-Za-z0-9._-]*$' | sed "s|^|$1|" || true
}
find_folder() {
  local dir found=0
  [ "${CHECK_ONLY:-false}" = true ] || return 0
  while read -r dir; do
    if ftp -o "$tmp/try.html" "ftp://$FTP_HOST/$dir/index.html" 2>/dev/null &&
      [ -n "$(build_of "$tmp/try.html")" ]; then
      echo "A recured build is in this folder: $dir"; found=1
    fi
  done < <({ echo .; echo public_html/recured; names "" | sed 's|$|/recured|'; names public_html/ | sed 's|$|/recured|'
    echo recured; } | awk '!seen[$0]++' | head -n 50)
  [ $found = 1 ] || echo "The login works, but no folder with a recured build was found."
}

download() {
  local code=0
  ftp -o "$1" "${url}index.html" || code=$?
  case $code in
    0) ;;
    9) find_folder; fail "The folder in FTP_DIR was not found on the server." ;;
    60) show_names; fail "The server's certificate does not match FTP_HOST. Use the server name your host gives for FTPS." ;;
    64) fail "The server refused an encrypted connection." ;;
    67) fail "The server refused the user name or password." ;;
    78) fail "There is no index.html in FTP_DIR, so nothing was uploaded. Check the folder." ;;
    *) fail "Could not read the live page (curl error $code)." ;;
  esac
}

build_of() { sed -n "s/^const BUILD = 'recured \([^']*\)'.*/\1/p" "$1" | head -n 1; }

download "$tmp/live.html"
live=$(build_of "$tmp/live.html")
[ -n "$live" ] || fail "The index.html in FTP_DIR is not a recured build, so it was left alone. Check the folder."
echo "On the site now: $live. Newest build here: $name."

if [ "${CHECK_ONLY:-false}" = true ]; then
  echo "Check only: the login and folder work, and nothing was uploaded."
  exit 0
fi
if cmp -s "$new" "$tmp/live.html"; then
  echo "The site already has this build."
  exit 0
fi

# Upload beside the live page, then rename over it, so visitors never get half a file.
ftp -T "$new" "${url}recured-upload.tmp" -Q '-RNFR recured-upload.tmp' -Q '-RNTO index.html' ||
  fail "The upload failed. The site should still have $live."

download "$tmp/after.html"
cmp -s "$new" "$tmp/after.html" || fail "The page on the server does not match $new after the upload."
echo "Uploaded: the site now has $name."
