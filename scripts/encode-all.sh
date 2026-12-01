#!/usr/bin/env bash
#
# CloudEncode batch runner: encodes every input/*.m3u8 file, one after another.
#   input/S01.E41.m3u8  ->  output/S01.E41.mkv   (report: reports/S01.E41/)
# Each file holds: the M3U8 URL on its first line, then optional "Name: value" headers.
# A file that fails does not stop the others; the exit code is 1 if any file failed.
# Files with no URL (only comments / blank lines) are skipped.

set -Eeuo pipefail
set -f

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
INPUT_DIR=${CLOUDENCODE_INPUT_DIR:-$ROOT_DIR/input}
OUTPUT_DIR=${CLOUDENCODE_OUTPUT_DIR:-$ROOT_DIR/output}
REPORT_ROOT=${CLOUDENCODE_REPORT_DIR:-$ROOT_DIR/reports}

set +f                                   # globbing is needed just for this one line
shopt -s nullglob nocaseglob
files=("$INPUT_DIR"/*.m3u8)
shopt -u nocaseglob
set -f

if (( ${#files[@]} == 0 )); then
  echo "::error title=CloudEncode::No .m3u8 files found in input/. Add files like input/S01.E41.m3u8" >&2
  exit 2
fi

mkdir -p -- "$OUTPUT_DIR" "$REPORT_ROOT"
declare -a ok=() failed=() skipped=() seen=()

for f in "${files[@]}"; do
  base=$(basename -- "$f")
  name=${base%.*}
  # Safe file name: keep letters, digits, dot, dash, underscore, space; replace the rest.
  safe=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._ -' '_')
  safe=${safe#"${safe%%[!.]*}"}            # no leading dots (hidden files)
  [[ -n $safe ]] || safe=video

  # Skip files without a URL (e.g. the template).
  if ! awk '{ sub(/\r$/, ""); sub(/^[ \t]+/, "") } $0 != "" && $0 !~ /^#/ { found = 1 } END { exit !found }' "$f"; then
    echo "[batch] SKIPPED $base (no URL inside)"
    skipped+=("$base")
    continue
  fi

  # Two inputs that map to the same output name would overwrite each other.
  for s in "${seen[@]:-}"; do
    if [[ ${s,,} == "${safe,,}" ]]; then
      echo "::error title=CloudEncode::$base maps to the same output name as another file ($safe)." >&2
      failed+=("$base")
      continue 2
    fi
  done
  seen+=("$safe")

  echo
  echo "[batch] ===== $base -> $safe ====="
  rc=0
  CLOUDENCODE_URL_FILE=$f \
  CLOUDENCODE_OUTPUT_NAME=$safe \
  CLOUDENCODE_OUTPUT_DIR=$OUTPUT_DIR \
  CLOUDENCODE_REPORT_DIR=$REPORT_ROOT/$safe \
    bash "$SCRIPT_DIR/encode.sh" || rc=$?
  if (( rc == 0 )); then ok+=("$base"); else failed+=("$base (exit $rc)"); fi
done

echo
echo "[batch] ===== SUMMARY ====="
echo "[batch] OK:      ${#ok[@]}"
for x in "${ok[@]:-}"; do [[ -n $x ]] && echo "[batch]   + $x"; done
echo "[batch] FAILED:  ${#failed[@]}"
for x in "${failed[@]:-}"; do [[ -n $x ]] && echo "[batch]   - $x"; done
echo "[batch] SKIPPED: ${#skipped[@]}"

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  {
    echo '### CloudEncode batch summary'
    echo
    echo "- OK: ${#ok[@]}"
    for x in "${ok[@]:-}"; do [[ -n $x ]] && echo "  - $x"; done
    echo "- FAILED: ${#failed[@]}"
    for x in "${failed[@]:-}"; do [[ -n $x ]] && echo "  - $x"; done
    echo "- Skipped (no URL): ${#skipped[@]}"
  } >> "$GITHUB_STEP_SUMMARY"
fi

if (( ${#failed[@]} > 0 )); then
  echo "::error title=CloudEncode::${#failed[@]} file(s) failed. See the logs/report artifact."
  exit 1
fi
if (( ${#ok[@]} == 0 )); then
  echo "::error title=CloudEncode::Every file in input/ is empty (no URL). Nothing to encode."
  exit 2
fi
