#!/usr/bin/env bash
set -e
RUN_ID="${1:-47982498129}"
OUT="${2:-C:/Users/dev0admin/Documents/Qoder/2026-12-07/eede046e/ios-build-repo/dist}"
TOK=$(cat /tmp/gh_token.txt)
mkdir -p "$OUT"
art=$(curl -sS --max-time 20 -H "Authorization: Bearer $TOK" "https://api.github.com/repos/gwwanghao/rounddisplay-ios/actions/runs/$RUN_ID/artifacts")
echo "$art" | grep -o '"archive_download_url": "[^"]*"' | head -3
url=$(echo "$art" | grep -o '"archive_download_url": "[^"]*"' | head -1 | cut -d'"' -f4)
[ -n "$url" ] || { echo "no artifact"; exit 1; }
curl -sSL --max-time 600 -H "Authorization: Bearer $TOK" -H "Accept: application/vnd.github+json" -o "$OUT/artifact.zip" "$url"
cd "$OUT"
unzip -oq artifact.zip
find . -name '*.ipa' -maxdepth 3 | head -5
ls -la
