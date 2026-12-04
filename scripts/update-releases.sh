#!/bin/sh
set -eu

profile="https://soundcloud.com/gh0styyx"

for cmd in yt-dlp jq python3; do
  command -v "$cmd" >/dev/null 2>&1 || {
    printf 'error: install %s first\n' "$cmd" >&2
    exit 1
  }
done

mkdir -p data content

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM

metadata_file="$tmpdir/profile.json"
releases_file="$tmpdir/releases.jsonl"

yt-dlp --yes-playlist --dump-single-json "$profile" > "$metadata_file"
: > "$releases_file"

toml_quote() {
  jq -Rn --arg value "$1" '$value'
}

scrape_bandcamp_url() {
  python3 - "$1" <<'PY'
import json
import re
import sys
from urllib.parse import urlparse
from urllib.request import Request, urlopen

url = sys.argv[1]
request = Request(
    url,
    headers={
        "User-Agent": "Mozilla/5.0 (compatible; release-metadata-fetcher/1.0)"
    },
)

try:
    with urlopen(request, timeout=20) as response:
        html = response.read().decode("utf-8", errors="replace")
except Exception:
    sys.exit(0)

marker = re.search(r"window\.__sc_hydration\s*=\s*", html)
if not marker:
    sys.exit(0)

decoder = json.JSONDecoder()
try:
    data, _ = decoder.raw_decode(html[marker.end():].lstrip())
except json.JSONDecodeError:
    sys.exit(0)

def find_bandcamp_purchase_urls(value):
    if isinstance(value, dict):
        for key, child in value.items():
            if key == "purchase_url" and isinstance(child, str):
                host = (urlparse(child).hostname or "").lower()
                if host == "bandcamp.com" or host.endswith(".bandcamp.com"):
                    yield child
            yield from find_bandcamp_purchase_urls(child)
    elif isinstance(value, list):
        for child in value:
            yield from find_bandcamp_purchase_urls(child)

for purchase_url in find_bandcamp_purchase_urls(data):
    print(purchase_url)
    break
PY
}

jq -c '.entries[]? | select(.)' "$metadata_file" |
while IFS= read -r entry; do
  entry_file="$tmpdir/entry.json"
  printf '%s\n' "$entry" > "$entry_file"

  track_id=$(jq -r '.id // empty' "$entry_file" |
    sed 's/[^a-zA-Z0-9_-]//g')
  [ -n "$track_id" ] || continue

  track_url=$(jq -r '.webpage_url // .url // empty' "$entry_file")
  [ -n "$track_url" ] || {
    printf 'warning: no track URL for %s; skipping\n' "$track_id" >&2
    continue
  }

  track_json="$tmpdir/track.json"
  if ! yt-dlp --no-warnings --skip-download --dump-single-json \
      "$track_url" > "$track_json"; then
    printf 'warning: could not fetch full metadata for %s; skipping\n' "$track_id" >&2
    continue
  fi

  title=$(jq -r '.title // "untitled"' "$track_json")
  track_url=$(jq -r '.webpage_url // .original_url // empty' "$track_json")
  date=$(jq -r '.release_date // .upload_date // empty' "$track_json")
  description=$(jq -r '.description // empty' "$track_json")
  genre=$(jq -r '.genre // empty' "$track_json")

  if printf '%s' "$date" | grep -Eq '^[0-9]{8}$'; then
    date=$(printf '%s' "$date" |
      sed 's/^\(....\)\(..\)\(..\)$/\1-\2-\3/')
  fi

  artwork=$(jq -r '
    .thumbnail //
    (
      [.thumbnails[]?]
      | sort_by((.width // 0) * (.height // 0))
      | last
      | .url // empty
    ) //
    empty
  ' "$track_json")

  purchase_url=""
  if [ -n "$track_url" ]; then
    purchase_url=$(scrape_bandcamp_url "$track_url" || :)
  fi

  page="releases/$track_id/"
  content_file="content/release-$track_id.md"

  {
    printf '%s\n' '+++'
    printf 'title = %s\n' "$(toml_quote "$title")"
    printf 'path = %s\n' "$(toml_quote "releases/$track_id")"
    printf '%s\n' 'template = "song.html"'
    printf '\n%s\n' '[extra]'
    printf 'artwork = %s\n' "$(toml_quote "$artwork")"
    printf 'genre = %s\n' "$(toml_quote "$genre")"
    printf 'release_date = %s\n' "$(toml_quote "$date")"
    printf 'description = %s\n' "$(toml_quote "$description")"
    printf '\n%s\n' '[extra.platforms]'

    if [ -n "$track_url" ]; then
      printf 'soundcloud = %s\n' "$(toml_quote "$track_url")"
    fi

    if [ -n "$purchase_url" ]; then
      printf 'bandcamp = %s\n' "$(toml_quote "$purchase_url")"
    fi

    printf '%s\n' '+++' ''
  } > "$content_file"

  jq -n \
    --arg id "$track_id" \
    --arg title "$title" \
    --arg url "$track_url" \
    --arg date "$date" \
    --arg genre "$genre" \
    --arg artwork "$artwork" \
    --arg description "$description" \
    --arg page "$page" \
    '{
      id: $id,
      title: $title,
      url: $url,
      date: $date,
      genre: $genre,
      artwork: $artwork,
      description: $description,
      page: $page
    }' >> "$releases_file"
done

if [ -s "$releases_file" ]; then
  jq -s '.' "$releases_file" > data/releases.json
else
  printf '%s\n' '[]' > data/releases.json
fi

count=$(jq 'length' data/releases.json)
printf 'generated %s release pages\n' "$count"

