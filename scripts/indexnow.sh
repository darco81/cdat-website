#!/usr/bin/env bash
# Zgłasza adresy z mapy witryny do IndexNow po wdrożeniu produkcji.
# Użycie: scripts/indexnow.sh <host> [katalog_z_kluczem] (domyślnie dist).
# Zgłoszenie nie przerywa wdrożenia w razie błędu.
set -uo pipefail

host="${1:-}"
dir="${2:-dist}"
if [[ -z "$host" ]]; then
  echo "Użycie: $0 <host> [katalog_z_kluczem]" >&2
  exit 0
fi

key=
for file in "$dir"/*.txt; do
  filename="${file##*/}"
  if [[ -f "$file" && "$filename" =~ ^([0-9a-f]{32})\.txt$ ]]; then
    key="${BASH_REMATCH[1]}"
    break
  fi
done
if [[ -z "$key" ]]; then
  echo "IndexNow: brak pliku klucza w $dir, pomijam" >&2
  exit 0
fi

# XML parser obsługuje przestrzenie nazw i dekoduje encje w adresach.
sitemap_locations() {
  local xml
  # Najpierw przez lokalny nginx na VPS (Cloudflare odrzuca curl z serwera kodem 403), potem publicznie.
  local u="$1" h
  h=$(printf '%s' "$u" | sed -E 's#^https?://([^/]+).*#\1#')
  xml=$(curl -fsSL --max-time 15 --resolve "$h:443:127.0.0.1" "$u" 2>/dev/null) \
    || xml=$(curl -fsSL --max-time 15 -A 'Mozilla/5.0 (compatible; IndexNowSubmitter/1.0)' "$u") || return 1
  python3 -c '
import sys
from xml.etree import ElementTree

try:
    root = ElementTree.parse(sys.stdin.buffer).getroot()
except ElementTree.ParseError as error:
    sys.exit(f"IndexNow: {error}")
root_tag, entry_tag = sys.argv[1:3]
if root.tag.rsplit("}", 1)[-1] != root_tag:
    sys.exit(1)

for loc in root.findall(f"{{*}}{entry_tag}/{{*}}loc"):
    if loc.text and loc.text.strip():
        print(loc.text.strip())
' "$2" "$3" <<< "$xml"
}

if sitemaps=$(sitemap_locations "https://$host/sitemap-index.xml" sitemapindex sitemap); then
  urls=$(
    while IFS= read -r sitemap; do
      [[ -n "$sitemap" ]] || continue
      sitemap_locations "$sitemap" urlset url ||
        echo "IndexNow $host: nie udało się odczytać $sitemap" >&2
    done <<< "$sitemaps"
  )
else
  urls=$(sitemap_locations "https://$host/sitemap.xml" urlset url) || urls=
fi

if ! batches=$(python3 -c '
import json, sys
from urllib.parse import urlsplit

host, key = sys.argv[1:3]
urls = list(dict.fromkeys(
    url for url in sys.stdin.read().splitlines()
    if urlsplit(url).scheme in ("http", "https") and urlsplit(url).netloc == host
))
for offset in range(0, len(urls), 10000):
    print(json.dumps({"host": host, "key": key, "keyLocation": f"https://{host}/{key}.txt",
                      "urlList": urls[offset:offset + 10000]}))
' "$host" "$key" <<< "$urls") || [[ -z "$batches" ]]; then
  echo "IndexNow $host: brak adresów do zgłoszenia, pomijam" >&2
  exit 0
fi

while IFS= read -r body; do
  if code=$(curl -sS --max-time 30 -o /dev/null -w '%{http_code}' \
    -H 'Content-Type: application/json; charset=utf-8' --data-binary @- \
    https://api.indexnow.org/indexnow <<< "$body") && [[ "$code" == 200 || "$code" == 202 ]]; then
    echo "IndexNow $host: zgłoszenie przyjęte (HTTP $code)"
  else
    echo "IndexNow $host: błąd zgłoszenia (HTTP ${code:-000})" >&2
  fi
done <<< "$batches"

exit 0
