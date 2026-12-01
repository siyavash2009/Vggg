#!/usr/bin/env bash
#
# CloudEncode batch runner: encodes every video listed in input/*.m3u8 and input/*.txt.
#
# An input file holds URL line(s) plus optional shared lines:
#     https://ha.vixolity.com/vs/tt0460681/s3/e04     <- one or more URLs
#     https://ha.vixolity.com/vs/tt0460681/s3/e05
#     User-Agent: Mozilla/5.0                         <- HTTP header(s), apply to every URL
#                                                        (Referer is automatically the link itself)
#     Audio-Language: tr                              <- audio track language, applies to every URL
#
# Output name:
#   * .m3u8 file with ONE URL      -> the file name      (S01.E41.m3u8 -> S01.E41.<ext>)
#   * several URLs, or any .txt    -> derived per URL    (.../tt0460681/s3/e04 -> S03.E04.<ext>)
# A video that fails does not stop the others; the exit code is 1 if any failed.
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
files=("$INPUT_DIR"/*.m3u8 "$INPUT_DIR"/*.txt)
shopt -u nocaseglob
set -f

if (( ${#files[@]} == 0 )); then
  echo "::error title=CloudEncode::No .m3u8 or .txt files found in input/." >&2
  exit 2
fi

JOB_DIR=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cloudencode-jobs.XXXXXX")
trap 'rm -rf -- "$JOB_DIR"' EXIT
mkdir -p -- "$OUTPUT_DIR" "$REPORT_ROOT"

trim() { local v=$1; v=${v#"${v%%[![:space:]]*}"}; v=${v%"${v##*[![:space:]]}"}; printf '%s' "$v"; }
safe_name() {   # keep letters, digits, dot, dash, underscore, space; no leading dots
  local n; n=$(printf '%s' "$1" | tr -c 'A-Za-z0-9._ -' '_')
  n=${n#"${n%%[!.]*}"}
  [[ -n $n ]] || n=video
  printf '%s' "$n"
}
# https://host/vs/tt0460681/s3/e04  ->  NAME_OUT="S03.E04", SHOW_ID="tt0460681"
# (sets globals; do not call inside $(...) or SHOW_ID is lost)
SHOW_ID=''; NAME_OUT=''
name_from_url() {
  local u=${1%%[?#]*} seg
  u=${u%/}
  SHOW_ID=''
  if [[ ${u,,} =~ /([^/]+)/s([0-9]+)/e([0-9]+)$ ]]; then
    SHOW_ID=${BASH_REMATCH[1]}
    printf -v NAME_OUT 'S%02d.E%02d' "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[3]}))"
    return
  fi
  seg=${u##*/}; seg=${seg%.*}
  [[ -n $seg ]] || seg=${u#*://}
  NAME_OUT=$(safe_name "$seg")
}

# ---- Step 1: expand every input file into jobs (name | label | job file) ---------------
declare -a job_name=() job_label=() job_file=() job_sid=() skipped=() failed=()
n_jobs=0

for f in "${files[@]}"; do
  base=$(basename -- "$f")
  declare -a urls=() extra=()
  urls=(); extra=()
  lineno=0
  while IFS= read -r line || [[ -n $line ]]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    if (( lineno == 1 )); then line=${line#$'\xEF\xBB\xBF'}; fi
    line=$(trim "$line")
    if [[ -z $line || $line == \#* ]]; then continue; fi
    if [[ ${line,,} == http://* || ${line,,} == https://* ]]; then urls+=("$line"); else extra+=("$line"); fi
  done < "$f"

  if (( ${#urls[@]} == 0 )); then
    echo "[batch] SKIPPED $base (no URL inside)"
    skipped+=("$base")
    continue
  fi

  by_file_name=0
  if [[ ${base,,} == *.m3u8 && ${#urls[@]} -eq 1 ]]; then by_file_name=1; fi

  i=0
  for u in "${urls[@]}"; do
    i=$((i + 1))
    n_jobs=$((n_jobs + 1))
    if (( by_file_name )); then
      name=$(safe_name "${base%.*}")
      label=$base
      sid=''
    else
      name_from_url "$u"; name=$NAME_OUT; sid=$SHOW_ID
      label="$base (URL $i)"
    fi
    jf=$JOB_DIR/job-$n_jobs.m3u8
    # Referer defaults to the link itself; write your own "Referer: ..." to override it,
    # or "Referer: none" to send no Referer at all.
    has_ref=0; lines=()
    for e in "${extra[@]:-}"; do
      [[ -n $e ]] || continue
      if [[ ${e,,} =~ ^referer[[:space:]]*:[[:space:]]*none[[:space:]]*$ ]]; then has_ref=1; continue; fi
      if [[ ${e,,} =~ ^referer[[:space:]]*: ]]; then has_ref=1; fi
      lines+=("$e")
    done
    if (( ! has_ref )); then lines+=("Referer: $u"); fi
    { printf '%s\n' "$u"; if (( ${#lines[@]} > 0 )); then printf '%s\n' "${lines[@]}"; fi; } > "$jf"
    job_name+=("$name"); job_label+=("$label"); job_file+=("$jf")
    job_sid+=("$sid")
  done
done

if (( n_jobs == 0 )); then
  echo "::error title=CloudEncode::Every file in input/ is empty (no URL). Nothing to encode."
  exit 2
fi

# ---- Step 2: resolve duplicate names (e.g. two shows with the same S03.E04) --------------
declare -A count=()
for n in "${job_name[@]}"; do k=${n,,}; count[$k]=$(( ${count[$k]:-0} + 1 )); done
declare -A used=()
for (( j = 0; j < n_jobs; j++ )); do
  n=${job_name[j]}
  if (( ${count[${n,,}]} > 1 )) && [[ -n ${job_sid[j]:-} ]]; then
    n=$(safe_name "${job_sid[j]}.$n")
  fi
  k=${n,,}
  if [[ -n ${used[$k]:-} ]]; then
    echo "::error title=CloudEncode::${job_label[j]} maps to the same output name as another video ($n)." >&2
    job_name[j]=''
    continue
  fi
  used[$k]=1
  job_name[j]=$n
done

# ---- Step 3: encode ----------------------------------------------------------------------
declare -a ok=()
for (( j = 0; j < n_jobs; j++ )); do
  name=${job_name[j]}
  if [[ -z $name ]]; then failed+=("${job_label[j]} (duplicate output name)"); continue; fi
  echo
  echo "[batch] ===== ${job_label[j]} -> $name ====="
  rc=0
  CLOUDENCODE_URL_FILE=${job_file[j]} \
  CLOUDENCODE_SOURCE_LABEL=${job_label[j]} \
  CLOUDENCODE_OUTPUT_NAME=$name \
  CLOUDENCODE_OUTPUT_DIR=$OUTPUT_DIR \
  CLOUDENCODE_REPORT_DIR=$REPORT_ROOT/$name \
    bash "$SCRIPT_DIR/encode.sh" || rc=$?
  if (( rc == 0 )); then ok+=("$name"); else failed+=("$name (exit $rc)"); fi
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
  echo "::error title=CloudEncode::${#failed[@]} video(s) failed. See the logs/report artifact."
  exit 1
fi
