#!/usr/bin/env bash
#
# CloudEncode - encode an HLS (M3U8) video with FFmpeg on a GitHub Actions runner.
#
# Reads:   one input file (CLOUDENCODE_URL_FILE), first usable line = http(s) URL;
#                              lines below it in the form "Name: value" = HTTP headers
#          config/encode.txt   FFmpeg OUTPUT options, one option per line
# Writes:  output/<name>.mkv   (or .mp4 when "-f mp4" is set in encode.txt);
#          <name> = CLOUDENCODE_OUTPUT_NAME (default "encoded"). Batch use: encode-all.sh
#          reports/encoding-report.txt
#          reports/encode.log
#
# Optional environment variables (all have defaults):
#   CLOUDENCODE_HTTP_HEADERS      custom HTTP headers, one "Name: value" per line.
#                                 Store it as a GitHub Secret, never in the repository.
#   CLOUDENCODE_MIN_FREE_MB       minimum free disk space before encoding (default 2048)
#   CLOUDENCODE_VERIFY_DECODE     1 (default) = fully decode the result to verify it, 0 = skip
#   CLOUDENCODE_SOURCE_LABEL      name shown in messages instead of the input file path
#   CLOUDENCODE_OUTPUT_NAME       output file name without extension (default "encoded")
#   CLOUDENCODE_URL_FILE, CLOUDENCODE_CONFIG_FILE, CLOUDENCODE_OUTPUT_DIR,
#   CLOUDENCODE_REPORT_DIR        override the default file locations (mainly for testing)
#
# Exit codes:
#   0 success            2 bad URL / bad configuration   3 missing tool or encoder
#   4 source unreachable 5 not enough disk space         6 FFmpeg failed
#   7 output verification failed                         1 unexpected error
#
# Security notes: nothing from encode.txt is ever passed to a shell (no eval, no
# word splitting, no globbing); every value is a single array element handed to
# FFmpeg. URLs, query strings and header values are redacted from all logs/reports.

set -Eeuo pipefail
set -f    # never expand glob patterns anywhere in this script

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  echo "CloudEncode requires bash 4.4 or newer." >&2
  exit 1
fi

readonly E_CONFIG=2 E_TOOLS=3 E_SOURCE=4 E_DISK=5 E_FFMPEG=6 E_VERIFY=7

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)

URL_FILE=${CLOUDENCODE_URL_FILE:-$ROOT_DIR/input/video.m3u8}
CONFIG_FILE=${CLOUDENCODE_CONFIG_FILE:-$ROOT_DIR/config/encode.txt}
OUTPUT_DIR=${CLOUDENCODE_OUTPUT_DIR:-$ROOT_DIR/output}
REPORT_DIR=${CLOUDENCODE_REPORT_DIR:-$ROOT_DIR/reports}
OUTPUT_NAME=${CLOUDENCODE_OUTPUT_NAME:-encoded}
MIN_FREE_MB=${CLOUDENCODE_MIN_FREE_MB:-2048}
VERIFY_DECODE=${CLOUDENCODE_VERIFY_DECODE:-1}
HTTP_HEADERS_RAW=${CLOUDENCODE_HTTP_HEADERS:-}

LOG_FILE=$REPORT_DIR/encode.log
REPORT_FILE=$REPORT_DIR/encoding-report.txt

# ---------------------------------------------------------------------------
# State (everything the report needs)
# ---------------------------------------------------------------------------
STATUS=FAILED
FAIL_CODE=1
FAIL_MSG=''
FAIL_HINT=''
LAST_LINE=0

WORK_DIR=''
SECRETS_FILE=''
FFMPEG_LOG=''
TMP_OUT=''
FINAL_OUT=''

VIDEO_URL=''
SAFE_URL='(not read yet)'
IS_M3U8=0
NOEXT_URL=0
HEADER_NAMES=''
HTTP_HEADERS_ARG=''
AUDIO_LANG=''         # "Audio-Language: tr" directive from the input file
AUDIO_INDEX=''        # stream index chosen for AUDIO_LANG
FILE_HEADERS_RAW=''   # "Name: value" lines found below the URL in input/video.m3u8

declare -a ARGS=()         # parsed encode.txt tokens
declare -a FINAL_ARGS=()   # ARGS after stream-selection rewriting (+ container)
declare -a INPUT_OPTS=()   # input options added by CloudEncode
declare -a FFMPEG_CMD=()
declare -a VARIANTS=()
declare -a VERIFY_NOTES=()
declare -A SRC=() OUT=()

CONTAINER=mkv
MUXER=matroska
EXPLICIT_FORMAT=0
NO_VIDEO=0
NO_AUDIO=0
LIMITED=0
BEST_PROGRAM=''
SELECTION_NOTE=''
ENCODER_LIST=''
FFMPEG_VERSION='n/a'
FFMPEG_STATUS='not run'
ENC_SECONDS=''
VERIFY_RESULT='not run'
FINAL_SIZE=''
SEGMENT_ERRORS=0
CLS_CODE=0 CLS_MSG='' CLS_HINT='' CLS_FILE=''

# ---------------------------------------------------------------------------
# Redaction: every line that is logged or written to a report goes through this.
#   1. sed:  URL user-info, URL query strings, Authorization/Cookie headers, Bearer tokens
#   2. awk:  literal secrets (query values, header values) collected at runtime, and
#            suppression of the very repetitive "Opening '...' for reading" lines.
# ---------------------------------------------------------------------------
read -r -d '' SED_PROG <<'EOF' || true
s#(https?://)[^/@[:space:]'"]*@#\1[REDACTED]@#g
s#(https?://[^[:space:]?'"<>]*)\?[^[:space:]'"<>]*#\1?[REDACTED]#g
s#((Authorization|Proxy-Authorization|Cookie|Set-Cookie)[[:space:]]*:)[[:space:]]*.*#\1 [REDACTED]#I
s#(Bearer|Basic)[[:space:]]+[A-Za-z0-9._~+/=-]+#\1 [REDACTED]#Ig
EOF

read -r -d '' AWK_PROG <<'EOF' || true
BEGIN {
  n = 0
  while ((getline s < secfile) > 0) { if (length(s) > 0) sec[++n] = s }
  close(secfile)
  for (i = 2; i <= n; i++) {            # longest secret first
    v = sec[i]; j = i - 1
    while (j >= 1 && length(sec[j]) < length(v)) { sec[j + 1] = sec[j]; j-- }
    sec[j + 1] = v
  }
  opening = 0
}
{
  line = $0
  for (k = 1; k <= n; k++) {
    s = sec[k]; out = ""
    while ((i = index(line, s)) > 0) {
      out = out substr(line, 1, i - 1) "[REDACTED]"
      line = substr(line, i + length(s))
    }
    line = out line
  }
  if (line ~ /Opening '[^']*' for reading/) {
    opening++
    if (opening > 10) next
  }
  print line
  fflush()
}
END {
  if (opening > 10)
    printf "[cloudencode] %d more \"Opening ... for reading\" lines were suppressed\n", opening - 10
}
EOF

redact() {
  sed -u -E -e "$SED_PROG" | awk -v secfile="$SECRETS_FILE" "$AWK_PROG"
}

# Register a literal secret: redacted everywhere from now on and masked by GitHub.
add_secret() {
  local s=$1
  if (( ${#s} >= 4 )); then
    printf '%s\n' "$s" >> "$SECRETS_FILE"
    if [[ ${GITHUB_ACTIONS:-} == true ]]; then
      printf '::add-mask::%s\n' "$s"
    fi
  fi
}

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------
gh_annotate() {   # level message
  if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    local msg=${2//$'\r'/ }
    msg=${msg//$'\n'/ }
    msg=${msg//%/%25}
    printf '::%s title=CloudEncode::%s\n' "$1" "$(printf '%s' "$msg" | redact)"
  fi
}

log()  { printf '%s\n' "$*" | redact | tee -a "$LOG_FILE"; }
info() { log "[cloudencode] $*"; }
warn() { log "[cloudencode] WARNING: $*"; gh_annotate warning "$*"; }

log_file_head() {   # file max_lines
  sed -n "1,${2}p" "$1" | redact | tee -a "$LOG_FILE"
}

fail() {   # code message [hint]
  FAIL_CODE=$1
  FAIL_MSG=$2
  FAIL_HINT=${3:-}
  log "[cloudencode] ERROR: $FAIL_MSG"
  if [[ -n $FAIL_HINT ]]; then
    log "[cloudencode] HINT: $FAIL_HINT"
  fi
  gh_annotate error "$FAIL_MSG"
  exit "$FAIL_CODE"
}

# ---------------------------------------------------------------------------
# Small formatting helpers
# ---------------------------------------------------------------------------
fmt_duration() {   # seconds -> "HH:MM:SS.mmm (N s)" or "n/a"
  awk -v s="$1" 'BEGIN {
    if (s !~ /^[0-9]+(\.[0-9]+)?$/) { print "n/a"; exit }
    h = int(s / 3600); m = int((s - h * 3600) / 60); x = s - h * 3600 - m * 60
    printf "%02d:%02d:%06.3f (%.1f s)\n", h, m, x, s
  }'
}

fmt_elapsed() {   # whole seconds -> HH:MM:SS
  if [[ $1 =~ ^[0-9]+$ ]]; then
    printf '%02d:%02d:%02d' "$(($1 / 3600))" "$(($1 % 3600 / 60))" "$(($1 % 60))"
  else
    printf 'n/a'
  fi
}

fmt_size() {   # bytes -> "12.34MiB (12939264 bytes)"
  if [[ $1 =~ ^[0-9]+$ ]]; then
    printf '%s (%s bytes)' "$(numfmt --to=iec-i --suffix=B --format='%.2f' "$1")" "$1"
  else
    printf 'n/a'
  fi
}

shq() {   # quote a single token for display only
  local s=$1 q="'"
  if [[ -n $s && $s =~ ^[A-Za-z0-9_@%+=:,./-]+$ ]]; then
    printf '%s' "$s"
  else
    printf '%s' "'${s//$q/$q\\$q$q}'"
  fi
}

format_args() {   # tokens -> one "-option value" group per line
  local tok line='' out=''
  for tok in "$@"; do
    if [[ $tok == -* && ! $tok =~ ^-[0-9] ]]; then
      if [[ -n $line ]]; then out+="$line"$'\n'; fi
      line=$(shq "$tok")
    elif [[ -n $line ]]; then
      line+=" $(shq "$tok")"
    else
      line=$(shq "$tok")
    fi
  done
  if [[ -n $line ]]; then out+="$line"$'\n'; fi
  printf '%s' "$out"
}

display_command() {   # FFMPEG_CMD with URL and headers redacted, for the report
  local tok prev='' out=''
  for tok in "${FFMPEG_CMD[@]}"; do
    if [[ $prev == -headers ]]; then
      out+=' [REDACTED]'
    elif [[ $tok == "$VIDEO_URL" ]]; then
      out+=" $(shq "$SAFE_URL")"
    else
      out+=" $(shq "$tok")"
    fi
    prev=$tok
  done
  printf '%s' "${out# }"
}

# ---------------------------------------------------------------------------
# Report + exit handling
# ---------------------------------------------------------------------------
write_report() {
  local sel_res='n/a' out_res='n/a' v
  if [[ -n ${SRC[SEL_V_WIDTH]:-} ]]; then sel_res="${SRC[SEL_V_WIDTH]}x${SRC[SEL_V_HEIGHT]:-?}"; fi
  if [[ -n ${OUT[SEL_V_WIDTH]:-} ]]; then out_res="${OUT[SEL_V_WIDTH]}x${OUT[SEL_V_HEIGHT]:-?}"; fi

  {
    echo "CloudEncode encoding report"
    echo "==========================="
    printf '%-26s %s\n' "Status:" "$STATUS"
    printf '%-26s %s\n' "Finished (UTC):" "$(date -u '+%Y-%m-%d %H:%M:%S')"
    printf '%-26s %s\n' "Source URL (redacted):" "$SAFE_URL"
    if [[ $STATUS != SUCCESS ]]; then
      echo
      echo "FAILURE"
      printf '  %-24s %s\n' "Reason:" "${FAIL_MSG:-Unexpected error near line $LAST_LINE (see encode.log)}"
      if [[ -n $FAIL_HINT ]]; then printf '  %-24s %s\n' "Hint:" "$FAIL_HINT"; fi
      printf '  %-24s %s\n' "Exit code:" "$FAIL_CODE"
    fi
    echo
    echo "SOURCE"
    printf '  %-24s %s\n' "Resolution:" "$sel_res (highest variant)"
    printf '  %-24s %s\n' "Duration:" "$(fmt_duration "${SRC[DURATION]:-}")"
    printf '  %-24s %s\n' "Video codec:" "${SRC[SEL_V_CODEC]:-n/a}"
    printf '  %-24s %s\n' "Audio codec:" "${SRC[SEL_A_CODEC]:-n/a}${SRC[SEL_A_CHANNELS]:+, ${SRC[SEL_A_CHANNELS]} ch}"
    printf '  %-24s %s\n' "Container/demuxer:" "${SRC[FORMAT_NAME]:-n/a}"
    if (( ${#VARIANTS[@]} > 0 )); then
      echo "  Video variants (program id | resolution | codec | bitrate bit/s | audio):"
      for v in "${VARIANTS[@]}"; do
        IFS='|' read -r p_id p_w p_h p_vc p_br p_ac p_ch <<< "$v"
        printf '    program %-4s %-11s %-8s %-10s %s\n' "$p_id" "${p_w}x${p_h}" "$p_vc" "$p_br" "${p_ac:-none}${p_ch:+ ${p_ch}ch}"
      done
    fi
    echo
    echo "OUTPUT"
    if [[ $STATUS == SUCCESS ]]; then
      printf '  %-24s %s\n' "File:" "${FINAL_OUT#"$ROOT_DIR"/}"
    else
      printf '  %-24s %s\n' "File:" "(none - encoding did not succeed)"
    fi
    printf '  %-24s %s\n' "Container:" "$CONTAINER"
    printf '  %-24s %s\n' "Resolution:" "$out_res"
    printf '  %-24s %s\n' "Duration:" "$(fmt_duration "${OUT[DURATION]:-}")"
    printf '  %-24s %s\n' "Video codec:" "${OUT[SEL_V_CODEC]:-n/a}${OUT[SEL_V_PROFILE]:+ (${OUT[SEL_V_PROFILE]})}${OUT[SEL_V_PIXFMT]:+, ${OUT[SEL_V_PIXFMT]}}"
    printf '  %-24s %s\n' "Audio codec:" "${OUT[SEL_A_CODEC]:-n/a}${OUT[SEL_A_CHANNELS]:+, ${OUT[SEL_A_CHANNELS]} ch}"
    printf '  %-24s %s\n' "Final file size:" "$(fmt_size "$FINAL_SIZE")"
    echo
    echo "ENCODING"
    echo "  Parameters (config/encode.txt):"
    if (( ${#ARGS[@]} > 0 )); then format_args "${ARGS[@]}" | sed 's/^/    /'; else echo "    (none)"; fi
    if [[ -n $SELECTION_NOTE ]]; then printf '  %-24s %s\n' "Stream selection:" "$SELECTION_NOTE"; fi
    if (( ${#FFMPEG_CMD[@]} > 0 )); then
      echo "  FFmpeg command (redacted):"
      echo "    $(display_command)"
    fi
    printf '  %-24s %s\n' "FFmpeg version:" "$FFMPEG_VERSION"
    printf '  %-24s %s\n' "Encoding time:" "$(fmt_elapsed "$ENC_SECONDS")"
    printf '  %-24s %s\n' "FFmpeg exit status:" "$FFMPEG_STATUS"
    echo
    echo "VERIFICATION"
    printf '  %-24s %s\n' "Result:" "$VERIFY_RESULT"
    for v in "${VERIFY_NOTES[@]}"; do echo "    $v"; done
  } | redact > "$REPORT_FILE"
}

on_exit() {
  local rc=$?
  trap - EXIT ERR INT TERM
  set +e
  if (( rc == 0 )); then
    STATUS=SUCCESS
  else
    if [[ -z $FAIL_MSG && $rc -ne 130 ]]; then FAIL_CODE=$rc; fi
    if [[ -n $TMP_OUT ]]; then rm -f -- "$TMP_OUT"; fi
  fi
  if [[ -d $REPORT_DIR && -n $SECRETS_FILE ]]; then
    write_report
    if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
      { echo '### CloudEncode report'; echo; echo '```text'; cat "$REPORT_FILE"; echo '```'; } >> "$GITHUB_STEP_SUMMARY"
    fi
    echo
    if [[ $STATUS == SUCCESS ]]; then
      info "SUCCESS: ${FINAL_OUT#"$ROOT_DIR"/} - $(fmt_size "$FINAL_SIZE"). Report: ${REPORT_FILE#"$ROOT_DIR"/}"
    else
      info "FAILED (exit code $rc) - ${FAIL_MSG:-unexpected error near line $LAST_LINE}. Report: ${REPORT_FILE#"$ROOT_DIR"/}"
    fi
  fi
  if [[ -n $WORK_DIR && -d $WORK_DIR ]]; then rm -rf -- "$WORK_DIR"; fi
  exit "$rc"
}

# ---------------------------------------------------------------------------
# Step 1: tools
# ---------------------------------------------------------------------------
check_tools() {
  local t
  local -a missing=()
  for t in ffmpeg ffprobe awk sed grep tee tr stat df mktemp date numfmt stdbuf timeout; do
    command -v "$t" > /dev/null 2>&1 || missing+=("$t")
  done
  if (( ${#missing[@]} > 0 )); then
    fail "$E_TOOLS" "Required tool(s) not found: ${missing[*]}" \
      "The GitHub workflow installs FFmpeg automatically. When running locally, install FFmpeg (with libx265) and GNU coreutils."
  fi
  FFMPEG_VERSION=$(ffmpeg -version 2>&1 | sed -n '1p')
  ENCODER_LIST=$(ffmpeg -hide_banner -encoders 2>/dev/null || true)
  if [[ -z $ENCODER_LIST ]]; then
    fail "$E_TOOLS" "Could not list FFmpeg encoders ('ffmpeg -encoders' returned nothing)" "Check the FFmpeg installation."
  fi
  info "Using $FFMPEG_VERSION"
}

encoder_exists() {
  awk -v n="$1" '$2 == n { f = 1 } END { exit !f }' <<< "$ENCODER_LIST"
}

# ---------------------------------------------------------------------------
# Step 2: URL (input/video.m3u8)
# ---------------------------------------------------------------------------
load_url() {
  local rel=${CLOUDENCODE_SOURCE_LABEL:-${URL_FILE#"$ROOT_DIR"/}} line first='' extra=0 lineno=0
  if [[ ! -e $URL_FILE ]]; then
    fail "$E_CONFIG" "URL file not found: $rel" "Create $rel and paste the M3U8 URL on its first line."
  fi
  if [[ ! -f $URL_FILE || ! -r $URL_FILE ]]; then
    fail "$E_CONFIG" "URL file is not a readable file: $rel"
  fi

  while IFS= read -r line || [[ -n $line ]]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    if (( lineno == 1 )); then line=${line#$'\xEF\xBB\xBF'}; fi   # UTF-8 BOM
    line=${line#"${line%%[![:space:]]*}"}                            # trim leading
    line=${line%"${line##*[![:space:]]}"}                            # trim trailing
    if [[ -z $line || $line == \#* ]]; then continue; fi
    if [[ -z $first ]]; then
      first=$line
    elif [[ ${line,,} =~ ^audio-language[[:space:]]*:[[:space:]]*([a-z]{2,12}([-_][a-z0-9]+)?)[[:space:]]*$ ]]; then
      AUDIO_LANG=${BASH_REMATCH[1]}           # CloudEncode directive, not an HTTP header
    elif [[ ${line,,} =~ ^audio-language[[:space:]]*: ]]; then
      fail "$E_CONFIG" "Invalid 'Audio-Language' line in $rel." \
        "Use a language code, e.g.  Audio-Language: tr"
    elif [[ ${line,,} != http://* && ${line,,} != https://* && $line =~ ^[A-Za-z0-9\!#\$%\&*+.^_\|~-]+: ]]; then
      FILE_HEADERS_RAW+="$line"$'\n'      # header line below the URL
    else
      extra=$((extra + 1))
    fi
  done < "$URL_FILE"

  if [[ -z $first ]]; then
    fail "$E_CONFIG" "No URL found in $rel (the file is empty or contains only comments)." \
      "Paste your M3U8 URL on its own line, for example: https://example.com/video/master.m3u8"
  fi
  if [[ $first =~ [[:space:][:cntrl:]] ]]; then
    fail "$E_CONFIG" "The URL in $rel contains spaces or control characters." \
      "Put exactly one URL on the line and remove any surrounding text."
  fi
  local lower=${first,,}
  if [[ $lower != http://* && $lower != https://* ]]; then
    fail "$E_CONFIG" "The URL in $rel must start with http:// or https://" \
      "Other schemes (file:, ftp:, rtmp:, ...) are not accepted."
  fi

  local scheme=${first%%://*} rest=${first#*://} userinfo='' query=''
  rest=${rest%%#*}                                  # fragments are never sent to a server
  local authority=${rest%%[/?]*}
  local remainder=${rest#"$authority"}
  local hostport=${authority##*@}
  if [[ $authority == *@* ]]; then userinfo=${authority%@*}; fi
  local re_host='^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9_]([A-Za-z0-9_.-]*[A-Za-z0-9_])?)(:[0-9]{1,5})?$'
  if [[ ! $hostport =~ $re_host ]]; then
    fail "$E_CONFIG" "The URL in $rel has an invalid or missing host name." \
      "Use the form https://host/path/playlist.m3u8 (host names must be ASCII; use the xn-- form for IDN domains)."
  fi
  local path=${remainder%%\?*}
  if [[ $remainder == *\?* ]]; then query=${remainder#*\?}; fi

  # Safe-to-print version of the URL, plus secrets to scrub from every log line.
  SAFE_URL="${scheme,,}://"
  if [[ -n $userinfo ]]; then SAFE_URL+='[REDACTED]@'; fi
  SAFE_URL+="$hostport$path"
  if [[ -n $query ]]; then SAFE_URL+='?[REDACTED]'; fi
  if [[ -n $userinfo ]]; then
    add_secret "$userinfo"
    if [[ $userinfo == *:* ]]; then add_secret "${userinfo#*:}"; fi
  fi
  if [[ -n $query ]]; then
    add_secret "$query"
    local p v
    local IFS='&'
    for p in $query; do
      if [[ $p == *=* ]]; then v=${p#*=}; add_secret "$v"; fi
    done
  fi

  VIDEO_URL=${first%%#*}
  local last=${path%/}; last=${last##*/}
  if [[ ${path,,} == *.m3u8 ]]; then
    IS_M3U8=1
  elif [[ $last != *.* ]]; then
    IS_M3U8=1     # no file extension (e.g. https://host/vs/id/s3/e01): API-style HLS playlist
    NOEXT_URL=1
  fi

  info "Source URL: $SAFE_URL"
  if [[ -n $AUDIO_LANG ]]; then info "Requested audio language: $AUDIO_LANG"; fi
  if (( NOEXT_URL )); then
    info "The URL has no file extension - treating it as an HLS playlist."
  elif (( ! IS_M3U8 )); then
    warn "The URL path does not end in .m3u8 - continuing anyway (FFmpeg detects the format itself)."
  fi
  if (( extra > 0 )); then
    warn "$extra additional non-comment line(s) in $rel were ignored; only the first URL is used."
  fi
}

# Optional custom HTTP headers: lines below the URL in input/video.m3u8, plus the
# CLOUDENCODE_HTTP_HEADERS secret (both are used; the secret is added last).
parse_headers() {   # raw_text source_label
  local raw=$1 label=$2 line name value
  local n=0 names=''
  if [[ -z ${raw//[[:space:]]/} ]]; then return 0; fi
  local re_hdr='^[A-Za-z0-9!#$%&*+.^_|~-]+:'
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    if [[ -z $line || $line == \#* ]]; then continue; fi
    if [[ ! $line =~ $re_hdr || $line == *[[:cntrl:]]* ]]; then
      # Never echo the offending line: it may contain a secret itself.
      fail "$E_CONFIG" "Invalid header line in $label (header line $((n + 1)))." \
        "Use one header per line in the form 'Name: value', e.g. 'Referer: https://example.com/'."
    fi
    name=${line%%:*}
    value=${line#*:}
    value=${value#"${value%%[![:space:]]*}"}
    if [[ -z $value ]]; then
      fail "$E_CONFIG" "Header '$name' in $label has an empty value."
    fi
    add_secret "$value"
    local w
    for w in $value; do
      if (( ${#w} >= 8 )); then add_secret "$w"; fi
    done
    HTTP_HEADERS_ARG+="$name: $value"$'\r\n'
    HEADER_NAMES+="${HEADER_NAMES:+, }$name"
    names+="${names:+, }$name"
    n=$((n + 1))
  done <<< "$raw"
  if (( n > 0 )); then info "Using $n custom HTTP header(s) from $label: $names (values hidden)"; fi
}

load_headers() {
  parse_headers "$FILE_HEADERS_RAW" "${CLOUDENCODE_SOURCE_LABEL:-${URL_FILE#"$ROOT_DIR"/}}"
  parse_headers "$HTTP_HEADERS_RAW" "the CLOUDENCODE_HTTP_HEADERS secret"
}

# ---------------------------------------------------------------------------
# Step 3: encoding arguments (config/encode.txt)
# ---------------------------------------------------------------------------
# Shell-like tokenizer WITHOUT any expansion:
#   whitespace separates tokens; "double" and 'single' quotes group text;
#   backslash escapes the next character outside quotes (and \" \\ inside double quotes);
#   an unquoted # at the start of a token starts a comment. $ ` * ? are plain characters.
tokenize_line() {   # line lineno   -> appends to ARGS
  local line=$1 lineno=$2 len=${#1} i ch nxt cur='' in_tok=0 quote=''
  for (( i = 0; i < len; i++ )); do
    ch=${line:i:1}
    if [[ -n $quote ]]; then
      if [[ $ch == "$quote" ]]; then
        quote=''
      elif [[ $quote == '"' && $ch == '\' && $((i + 1)) -lt $len ]]; then
        nxt=${line:i+1:1}
        if [[ $nxt == '"' || $nxt == '\' ]]; then cur+=$nxt; i=$((i + 1)); else cur+=$ch; fi
      else
        cur+=$ch
      fi
      continue
    fi
    case $ch in
      '"' | "'") quote=$ch; in_tok=1 ;;
      '\')
        if (( i + 1 < len )); then i=$((i + 1)); cur+=${line:i:1}; else cur+=$ch; fi
        in_tok=1 ;;
      ' ' | $'\t')
        if (( in_tok )); then ARGS+=("$cur"); cur=''; in_tok=0; fi ;;
      '#')
        if (( in_tok )); then cur+=$ch; else break; fi ;;
      *) cur+=$ch; in_tok=1 ;;
    esac
  done
  if [[ -n $quote ]]; then
    fail "$E_CONFIG" "config/encode.txt line $lineno: unterminated $quote quote." \
      "Close the quote, e.g. -metadata title=\"My Video\"."
  fi
  if (( in_tok )); then ARGS+=("$cur"); fi
}

load_config() {
  local rel=${CONFIG_FILE#"$ROOT_DIR"/} line lineno=0
  if [[ ! -e $CONFIG_FILE ]]; then
    fail "$E_CONFIG" "Encoding configuration not found: $rel" "Create $rel with one FFmpeg option per line."
  fi
  if [[ ! -f $CONFIG_FILE || ! -r $CONFIG_FILE ]]; then
    fail "$E_CONFIG" "Encoding configuration is not a readable file: $rel"
  fi
  ARGS=()
  while IFS= read -r line || [[ -n $line ]]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    if (( lineno == 1 )); then line=${line#$'\xEF\xBB\xBF'}; fi
    tokenize_line "$line" "$lineno"
  done < "$CONFIG_FILE"
}

# Boolean FFmpeg flags that never take a value (used to catch stray file names).
readonly BOOL_FLAGS=" an vn sn dn shortest y n nostdin stdin nostats stats hide_banner copyts start_at_zero xerror "

validate_args() {
  local n=${#ARGS[@]} i tok name expecting=0 prev=''
  local rel=${CONFIG_FILE#"$ROOT_DIR"/}
  if (( n == 0 )); then
    fail "$E_CONFIG" "$rel contains no FFmpeg arguments." \
      "Add at least the default profile (see the README), or '-c copy' to remux without re-encoding."
  fi
  for (( i = 0; i < n; i++ )); do
    tok=${ARGS[i]}
    if (( expecting )) && [[ ! $tok =~ ^-[A-Za-z] ]]; then
      expecting=0; prev=$tok; continue          # this token is the value of the previous option
    fi
    expecting=0
    if [[ $tok =~ ^-[A-Za-z] ]]; then
      name=${tok#-}
      if [[ $name == i || $name == i:* ]]; then
        fail "$E_CONFIG" "$rel must not contain '-i': the input is taken from the files in input/." \
          "Remove the '-i ...' line (and any input or output file names)."
      fi
      if [[ $BOOL_FLAGS != *" $name "* ]]; then expecting=1; fi
      prev=$tok
    else
      fail "$E_CONFIG" "$rel: unexpected argument '$tok'${prev:+ after '$prev'}." \
        "Only FFmpeg options belong in this file. Do not add 'ffmpeg', input URLs/files or output file names; each value must follow its option (e.g. '-crf 24')."
    fi
  done
}

# Detect options that influence what CloudEncode must do or check.
detect_options() {
  local n=${#ARGS[@]} i tok fmt=''
  for (( i = 0; i < n; i++ )); do
    tok=${ARGS[i]}
    case $tok in
      -f)       if (( i + 1 < n )); then fmt=${ARGS[i+1]}; EXPLICIT_FORMAT=1; fi ;;
      -an)      NO_AUDIO=1 ;;
      -vn)      NO_VIDEO=1 ;;
      -t | -to | -ss | -sseof | -frames | -frames:* | -vframes | -fs | -shortest) LIMITED=1 ;;
    esac
  done
  case ${fmt,,} in
    '' | matroska | mkv) CONTAINER=mkv; MUXER=matroska ;;
    mp4)                 CONTAINER=mp4; MUXER=mp4 ;;
    adts | aac)          CONTAINER=aac; MUXER=adts ;;   # audio-only AAC stream (.aac)
    *) fail "$E_CONFIG" "Unsupported output container '-f $fmt'." \
         "CloudEncode writes MKV (default), MP4 or raw AAC (-f adts). Use '-f matroska', '-f mp4' or '-f adts', or remove the '-f' line." ;;
  esac
}

# Every explicit encoder in encode.txt must exist in this FFmpeg build.
check_encoders() {
  local n=${#ARGS[@]} i tok val
  for (( i = 0; i < n - 1; i++ )); do
    tok=${ARGS[i]}
    if [[ $tok =~ ^-(c|codec)(:[^[:space:]]+)?$ || $tok =~ ^-[vasd]codec$ ]]; then
      val=${ARGS[i+1]}
      if [[ $val != copy ]] && ! encoder_exists "$val"; then
        fail "$E_TOOLS" "FFmpeg encoder '$val' (from '$tok') is not available in this FFmpeg build." \
          "Check the spelling (run 'ffmpeg -encoders' to list encoders) or choose another codec, e.g. libx265, libx264, aac, libopus, copy."
      fi
    fi
  done
}

# ---------------------------------------------------------------------------
# Step 4: inspect the source
# ---------------------------------------------------------------------------
build_input_opts() {
  INPUT_OPTS=(-protocol_whitelist "http,https,tcp,tls,crypto,data" -rw_timeout 30000000)
  if (( IS_M3U8 )); then
    # Real-world HLS often uses unusual segment extensions (.jpg, .txt ...) and flaky CDNs.
    INPUT_OPTS+=(-allowed_extensions ALL -seg_max_retry 3)
  fi
  if [[ -n $HTTP_HEADERS_ARG ]]; then
    INPUT_OPTS+=(-headers "$HTTP_HEADERS_ARG")
  fi
}

# Turn ffprobe/ffmpeg error text into a clear failure (sets CLS_CODE / CLS_MSG / CLS_HINT).
has_pat() { grep -qiE -- "$1" "$CLS_FILE"; }
classify_failure() {   # file stage(probe|encode)
  CLS_FILE=$1
  local stage=$2
  CLS_CODE=$E_FFMPEG
  CLS_MSG=''
  CLS_HINT=''
  if has_pat 'No space left on device'; then
    CLS_CODE=$E_DISK; CLS_MSG='The runner ran out of disk space'
    CLS_HINT='Lower the output size (higher -crf, lower bitrate), trim with -t, or encode a shorter video.'
  elif [[ $stage == encode ]] && has_pat 'Unknown encoder|Encoder .* not found'; then
    CLS_CODE=$E_TOOLS; CLS_MSG='Unsupported FFmpeg encoder'
    CLS_HINT="Run 'ffmpeg -encoders' to see what this FFmpeg build supports and fix the codec name in config/encode.txt."
  elif [[ $stage == encode ]] && has_pat 'Unrecognized option|Option .* not found|Error (splitting|parsing)|Error setting option|Failed to set value|Unable to parse option|Missing argument for option|Invalid stream specifier|Stream map .* matches no streams|Output file .* does not contain any stream|Unable to choose an output format|No such filter|Error (initializing|reinitializing|opening) .*filter|Error applying (encoder )?options|Could not write header|not currently supported in container|Option .* cannot be applied|Invalid argument'; then
    CLS_CODE=$E_CONFIG; CLS_MSG='Invalid FFmpeg encoding configuration (config/encode.txt)'
    CLS_HINT='FFmpeg rejected the options - see the FFmpeg error lines above. Check option names, values, -map specifiers and filter syntax.'
  elif has_pat 'Name or service not known|Temporary failure in name resolution|Failed to resolve hostname|Could not resolve|nodename nor servname'; then
    CLS_CODE=$E_SOURCE; CLS_MSG='Network failure: the host name could not be resolved'
    CLS_HINT='Check the host name in the URL inside the input file for typos.'
  elif has_pat 'Server returned (401|403)|HTTP error (401|403)|403 Forbidden|401 Unauthorized'; then
    CLS_CODE=$E_SOURCE; CLS_MSG='Access denied by the server (HTTP 401/403)'
    CLS_HINT='The URL may have expired, be IP/geo-restricted, or need headers (Referer, User-Agent, Cookie). Add headers through the CLOUDENCODE_HTTP_HEADERS repository secret. CloudEncode does not bypass access restrictions.'
  elif has_pat 'Server returned 404|HTTP error 404|404 Not Found'; then
    CLS_CODE=$E_SOURCE; CLS_MSG='Playlist or segment not found (HTTP 404)'
    CLS_HINT='Check the URL; signed URLs expire and segments can be removed.'
  elif has_pat 'Server returned [45][0-9][0-9]|HTTP error [45][0-9][0-9]'; then
    CLS_CODE=$E_SOURCE; CLS_MSG='The server returned an HTTP error'
    CLS_HINT='See the FFmpeg lines above for the status code; retry later if it is a 5xx error.'
  elif has_pat 'Connection refused|Connection timed out|Network is unreachable|Connection reset|Operation timed out|timed out|Input/output error|Error in the pull function|TLS|SSL'; then
    CLS_CODE=$E_SOURCE; CLS_MSG='Network failure: the server could not be reached or the connection dropped'
    CLS_HINT='GitHub-hosted runners can only reach the public internet. Check the URL and retry.'
  elif has_pat 'Failed to open segment|Failed to reload playlist|Error when loading first segment'; then
    CLS_CODE=$E_SOURCE; CLS_MSG='HLS segments are unavailable'
    CLS_HINT='Segments could not be downloaded (expired token, removed segments or CDN errors). Get a fresh URL and re-run.'
  elif has_pat 'blocked for security reasons|not a common multimedia extension'; then
    CLS_CODE=$E_SOURCE; CLS_MSG='FFmpeg blocked a segment because of its file extension'
    CLS_HINT='Make sure the URL path ends in .m3u8 so CloudEncode can relax the extension check.'
  elif has_pat 'Invalid data found when processing input|Error opening input|moov atom not found|could not find codec parameters'; then
    CLS_CODE=$E_SOURCE; CLS_MSG='The source is not a valid HLS playlist or media file'
    CLS_HINT='Open the URL in a browser: a playlist is a text file starting with #EXTM3U.'
  fi
  if [[ -z $CLS_MSG ]]; then
    if [[ $stage == probe ]]; then
      CLS_CODE=$E_SOURCE; CLS_MSG='Could not read the source with ffprobe'
      CLS_HINT='See the ffprobe output above.'
    else
      CLS_CODE=$E_FFMPEG; CLS_MSG='FFmpeg encoding failed'
      CLS_HINT='See the FFmpeg output in encode.log (last lines are the most relevant).'
    fi
  fi
}

# Parses `ffprobe -of flat` output into KEY=VALUE lines (see load_kv).
read -r -d '' ANALYZE_AWK <<'EOF' || true
function unq(s) { sub(/^"/, "", s); sub(/"$/, "", s); return s }
function setstream(scope, idx, field, val,   k) {
  k = scope SUBSEP idx
  seen[k] = 1
  if (idx + 0 > maxidx[scope]) maxidx[scope] = idx + 0
  if (field == "codec_type") type[k] = val
  else if (field == "codec_name") codec[k] = val
  else if (field == "width") w[k] = val
  else if (field == "height") h[k] = val
  else if (field == "bit_rate") br[k] = val
  else if (field == "channels") ch[k] = val
  else if (field == "pix_fmt") pf[k] = val
  else if (field == "profile") pr[k] = val
  else if (field == "disposition.attached_pic") pic[k] = val
}
function firstidx(scope, want,   i, k) {
  for (i = 0; i <= maxidx[scope]; i++) {
    k = scope SUBSEP i
    if (!(k in seen)) continue
    if (type[k] == want && !(want == "video" && pic[k] == 1)) return i
  }
  return -1
}
{
  eq = index($0, "=")
  if (eq == 0) next
  key = substr($0, 1, eq - 1)
  val = unq(substr($0, eq + 1))
  if (key == "format.duration") dur = val
  else if (key == "format.format_name") fmt = val
  else if (key == "format.size") size = val
  else if (match(key, /^programs\.program\.[0-9]+\./)) {
    split(key, p, ".")
    n = p[3] + 0
    rest = substr(key, RLENGTH + 1)
    if (n > maxp) maxp = n
    if (rest == "program_id") pid[n] = val
    else if (rest == "tags.variant_bitrate") vbr[n] = val
    else if (match(rest, /^streams\.stream\.[0-9]+\./)) {
      split(rest, q, ".")
      setstream("p" n, q[3] + 0, substr(rest, RLENGTH + 1), val)
    }
  } else if (match(key, /^streams\.stream\.[0-9]+\./)) {
    split(key, q, ".")
    setstream("top", q[3] + 0, substr(key, RLENGTH + 1), val)
  }
}
END {
  for (i = 0; i <= maxidx["top"]; i++) {
    k = "top" SUBSEP i
    if (!(k in seen)) continue
    if (type[k] == "video" && pic[k] != 1) nv++
    else if (type[k] == "audio") na++
    else if (type[k] == "subtitle") ns++
  }
  best = -1; bestpix = -1; bestbr = -1; nvp = 0
  for (n = 0; n <= maxp; n++) {
    sc = "p" n
    vi = firstidx(sc, "video")
    if (vi < 0) continue
    nvp++
    k = sc SUBSEP vi
    pix = w[k] * h[k]
    if (br[k] ~ /^[0-9]+$/) b = br[k] + 0
    else if (vbr[n] ~ /^[0-9]+$/) b = vbr[n] + 0
    else b = 0
    ai = firstidx(sc, "audio"); ak = sc SUBSEP ai
    printf "VARIANT|%s|%s|%s|%s|%d|%s|%s\n", (n in pid ? pid[n] : n), w[k], h[k], codec[k], b, (ai >= 0 ? codec[ak] : ""), (ai >= 0 ? ch[ak] : "")
    if (pix > bestpix || (pix == bestpix && b > bestbr)) { best = n; bestpix = pix; bestbr = b }
  }
  sel = (best >= 0) ? "p" best : "top"
  vi = firstidx(sel, "video"); ai = firstidx(sel, "audio")
  if (vi >= 0) {
    k = sel SUBSEP vi
    print "SEL_V_CODEC=" codec[k]; print "SEL_V_WIDTH=" w[k]; print "SEL_V_HEIGHT=" h[k]
    print "SEL_V_PIXFMT=" pf[k]; print "SEL_V_PROFILE=" pr[k]
  }
  if (ai >= 0) {
    k = sel SUBSEP ai
    print "SEL_A_CODEC=" codec[k]; print "SEL_A_CHANNELS=" ch[k]
  }
  print "BEST_PROGRAM=" ((nvp >= 2 && best >= 0) ? (best in pid ? pid[best] : best) : "")
  print "VIDEO_PROGRAMS=" nvp + 0
  print "NB_VIDEO=" nv + 0; print "NB_AUDIO=" na + 0; print "NB_SUB=" ns + 0
  print "DURATION=" dur; print "FORMAT_NAME=" fmt; print "SIZE=" size
}
EOF

load_kv() {   # file array_name
  local -n _kv=$2
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    case $line in
      VARIANT\|*) if [[ $2 == SRC ]]; then VARIANTS+=("${line#VARIANT|}"); fi ;;
      [A-Z_]*=*)  _kv[${line%%=*}]=${line#*=} ;;
    esac
  done < "$1"
}

probe_source() {
  local flat=$WORK_DIR/source.flat err=$WORK_DIR/source.err rc=0
  info "Inspecting the source with ffprobe (this downloads a small part of each variant)..."
  timeout 900 ffprobe -v error -hide_banner "${INPUT_OPTS[@]}" \
    -show_format -show_streams -show_programs -of flat "$VIDEO_URL" > "$flat" 2> "$err" || rc=$?
  if (( rc == 124 )); then echo 'ffprobe timed out after 900 s (connection timed out)' >> "$err"; fi
  if (( rc != 0 )); then
    log '--- ffprobe output ---'
    log_file_head "$err" 40
    classify_failure "$err" probe
    fail "$E_SOURCE" "$CLS_MSG" "$CLS_HINT"
  fi
  if [[ -s $err ]]; then log_file_head "$err" 20; fi

  awk "$ANALYZE_AWK" "$flat" > "$WORK_DIR/source.kv"
  load_kv "$WORK_DIR/source.kv" SRC

  if (( ! NO_VIDEO )) && [[ -z ${SRC[SEL_V_WIDTH]:-} ]]; then
    fail "$E_SOURCE" "No video stream was found in the source." \
      "Check that the URL points to a video playlist. If you really want audio only, add '-vn' to config/encode.txt."
  fi

  info "Source format: ${SRC[FORMAT_NAME]:-n/a}"
  info "Source resolution (highest variant): ${SRC[SEL_V_WIDTH]:-n/a}x${SRC[SEL_V_HEIGHT]:-n/a}, video codec: ${SRC[SEL_V_CODEC]:-n/a}, audio: ${SRC[SEL_A_CODEC]:-none}"
  info "Source duration: $(fmt_duration "${SRC[DURATION]:-}")"
  if [[ ! ${SRC[DURATION]:-} =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    warn "The source duration is unknown (live stream?). The encode runs until the stream ends; add '-t SECONDS' to config/encode.txt to limit it."
  fi
  local v p_id p_w p_h p_vc p_br p_ac p_ch
  if (( ${#VARIANTS[@]} > 1 )); then
    info "Video variants found: ${#VARIANTS[@]}"
    for v in "${VARIANTS[@]}"; do
      IFS='|' read -r p_id p_w p_h p_vc p_br p_ac p_ch <<< "$v"
      info "  program $p_id: ${p_w}x${p_h} $p_vc, ${p_br} bit/s"
    done
  fi
  BEST_PROGRAM=${SRC[BEST_PROGRAM]:-}
}

# Language aliases (ISO 639-1 / 639-2 / English name) so "tr" also finds "tur" or "Turkish".
declare -A LANG_GROUP=()
init_lang_groups() {
  local g t first
  for g in "tr tur turkish" "en eng english" "fa fas per persian farsi" "ar ara arabic" \
           "de deu ger german" "fr fra fre french" "ru rus russian" "es spa spanish" \
           "it ita italian" "ja jpn japanese" "ko kor korean" "zh zho chi chinese" \
           "hi hin hindi" "pt por portuguese" "ku kur kurdish" "az aze azerbaijani"; do
    first=${g%% *}
    for t in $g; do LANG_GROUP[$t]=$first; done
  done
}
lang_key() {   # normalise a language tag: lower case, strip region ("tr-TR" -> "tr"), alias group
  local l=${1,,}
  l=${l%%[-_]*}
  printf '%s' "${LANG_GROUP[$l]:-$l}"
}

# Pick the audio stream whose language tag matches Audio-Language (reads the ffprobe output
# of probe_source; no extra download). Sets AUDIO_INDEX.
pick_audio_language() {
  [[ -n $AUDIO_LANG ]] || return 0
  local flat=$WORK_DIR/source.flat want idx type lang title key
  local -A a_type=() a_lang=() a_title=()
  local -a order=()
  init_lang_groups
  want=$(lang_key "$AUDIO_LANG")
  while IFS= read -r key; do
    idx=${key#streams.stream.}; idx=${idx%%.*}
    case $key in
      *.codec_type=*)    type=${key#*=}; type=${type//\"/}; a_type[$idx]=$type ;;
      *.tags.language=*) lang=${key#*=};  lang=${lang//\"/}; a_lang[$idx]=$lang ;;
      *.tags.title=*)    title=${key#*=}; title=${title//\"/}; a_title[$idx]=$title ;;
    esac
    if [[ ! " ${order[*]:-} " == *" $idx "* ]]; then order+=("$idx"); fi
  done < <(grep -E '^streams\.stream\.[0-9]+\.(codec_type|tags\.language|tags\.title)=' "$flat" || true)

  local avail='' found='' n_audio=0 n_tagged=0
  for idx in "${order[@]:-}"; do
    [[ ${a_type[$idx]:-} == audio ]] || continue
    n_audio=$((n_audio + 1))
    if [[ -n ${a_lang[$idx]:-} ]]; then n_tagged=$((n_tagged + 1)); fi
    avail+="${avail:+, }#$idx=${a_lang[$idx]:-no tag}${a_title[$idx]:+ (${a_title[$idx]})}"
    if [[ -z $found && -n ${a_lang[$idx]:-} && $(lang_key "${a_lang[$idx]}") == "$want" ]]; then
      found=$idx
    fi
  done
  if [[ -z $found ]] && (( n_tagged == 0 )); then
    fail "$E_CONFIG" "'Audio-Language: $AUDIO_LANG' is set, but this URL is a single file/stream, not a master playlist with language tracks (audio streams found: $n_audio, none with a language tag)." \
      "Put the MASTER playlist link on the first line (the one that lists all audio languages) - CloudEncode finds the right audio inside it. If you really want this exact file, delete the Audio-Language line."
  fi
  if [[ -z $found ]]; then
    fail "$E_SOURCE" "No audio stream with language '$AUDIO_LANG' was found in the source." \
      "Audio streams in the source: ${avail:-none}. Use the master playlist URL (not a single variant) and a language code that appears in that list."
  fi
  AUDIO_INDEX=$found
  info "Audio selection: language '$AUDIO_LANG' -> stream #$AUDIO_INDEX (${a_lang[$found]}${a_title[$found]:+, ${a_title[$found]}}); available: $avail"
}

# For master playlists, make relative stream specifiers in -map ("0:v:0", "0:a:0?", "0")
# refer to the highest-resolution variant. Absolute indexes (0:3) and program
# specifiers (0:p:1:v:0) are left untouched, so users can always override.
scope_map_spec() {
  local spec=$1 neg='' opt=''
  if [[ $spec == -* ]]; then neg='-'; spec=${spec#-}; fi
  if [[ $spec == *\? ]]; then opt='?'; spec=${spec%\?}; fi
  case $spec in
    0)
      printf '%s0:p:%s%s' "$neg" "$BEST_PROGRAM" "$opt" ;;
    0:[vVasdt] | 0:[vVasdt]:* | 0:m:*)
      printf '%s0:p:%s:%s%s' "$neg" "$BEST_PROGRAM" "${spec#0:}" "$opt" ;;
    *)
      printf '%s' "$1" ;;
  esac
}

select_streams() {
  local n=${#ARGS[@]} i=0 tok new rewritten=0 maps=0 has_vmap=0
  FINAL_ARGS=()
  while (( i < n )); do
    tok=${ARGS[i]}
    if [[ $tok == -map && $((i + 1)) -lt $n ]]; then
      if [[ -n $AUDIO_INDEX && ${ARGS[i+1]%\?} =~ ^0:(p:[0-9]+:)?a(:.*)?$ ]]; then
        i=$((i + 2)); continue        # replaced by the Audio-Language selection below
      fi
      if [[ ${ARGS[i+1]} =~ ^0:(p:[0-9]+:)?[vV] ]]; then has_vmap=1; fi
      maps=$((maps + 1))
      if [[ -n $BEST_PROGRAM ]]; then
        new=$(scope_map_spec "${ARGS[i+1]}")
        if [[ $new != "${ARGS[i+1]}" ]]; then
          rewritten=$((rewritten + 1))
          info "Stream selection: -map ${ARGS[i+1]}  ->  -map $new"
        fi
        FINAL_ARGS+=(-map "$new")
      else
        FINAL_ARGS+=(-map "${ARGS[i+1]}")
      fi
      i=$((i + 2))
      continue
    fi
    FINAL_ARGS+=("$tok")
    i=$((i + 1))
  done

  if [[ -n $AUDIO_INDEX ]]; then
    if (( ! NO_VIDEO && ! has_vmap )); then
      # An explicit audio -map switches FFmpeg's automatic selection off: map the video too.
      if [[ -n $BEST_PROGRAM ]]; then FINAL_ARGS+=(-map "0:p:$BEST_PROGRAM:v:0"); else FINAL_ARGS+=(-map "0:v:0"); fi
      maps=$((maps + 1))
    fi
    FINAL_ARGS+=(-map "0:$AUDIO_INDEX")
    maps=$((maps + 1))
    rewritten=$((rewritten + 1))
  fi

  if [[ -z $BEST_PROGRAM ]]; then
    if (( ${SRC[VIDEO_PROGRAMS]:-0} <= 1 )); then
      SELECTION_NOTE='single video stream/variant - no variant selection needed'
    fi
  elif (( maps == 0 )); then
    SELECTION_NOTE="master playlist with ${#VARIANTS[@]} variants, no -map in encode.txt: FFmpeg's automatic choice (highest resolution video) applies"
  elif (( rewritten > 0 )); then
    SELECTION_NOTE="highest variant is program $BEST_PROGRAM (${SRC[SEL_V_WIDTH]}x${SRC[SEL_V_HEIGHT]}); $rewritten -map option(s) were pointed at it"
  else
    SELECTION_NOTE='your -map options use explicit indexes/programs, so no automatic variant selection was applied'
  fi
  if [[ -n $SELECTION_NOTE ]]; then info "Stream selection: $SELECTION_NOTE"; fi
}

check_disk() {
  local avail_kb
  avail_kb=$(df -Pk "$OUTPUT_DIR" | awk 'NR == 2 { print $4 }')
  if [[ ! $avail_kb =~ ^[0-9]+$ ]]; then
    warn "Could not determine free disk space; continuing."
    return 0
  fi
  info "Free disk space: $((avail_kb / 1024)) MiB (minimum required: $MIN_FREE_MB MiB)"
  if (( avail_kb < MIN_FREE_MB * 1024 )); then
    fail "$E_DISK" "Insufficient disk space: $((avail_kb / 1024)) MiB free, at least $MIN_FREE_MB MiB required." \
      "Free up space on the runner or lower CLOUDENCODE_MIN_FREE_MB if you are sure the output is small."
  fi
}

# ---------------------------------------------------------------------------
# Step 5: encode
# ---------------------------------------------------------------------------
run_ffmpeg() {
  local start end
  local -a st=()
  FINAL_OUT=$OUTPUT_DIR/$OUTPUT_NAME.$CONTAINER
  TMP_OUT=$OUTPUT_DIR/.$OUTPUT_NAME.$CONTAINER.partial
  rm -f -- "$OUTPUT_DIR/$OUTPUT_NAME.mkv" "$OUTPUT_DIR/$OUTPUT_NAME.mp4" "$OUTPUT_DIR/$OUTPUT_NAME.aac" "$TMP_OUT"

  if (( ! EXPLICIT_FORMAT )); then FINAL_ARGS+=(-f "$MUXER"); fi
  FFMPEG_CMD=(ffmpeg -hide_banner -nostdin -y -loglevel info -stats -stats_period 30
              "${INPUT_OPTS[@]}" -i "$VIDEO_URL" "${FINAL_ARGS[@]}" "$TMP_OUT")

  info "FFmpeg command: $(display_command)"
  info "Encoding started (progress is printed every 30 s)..."
  FFMPEG_LOG=$WORK_DIR/ffmpeg.log
  : > "$FFMPEG_LOG"
  start=$(date +%s)

  # The pipeline status must be inspected, so disable errexit/ERR trap around it.
  trap - ERR
  set +e
  "${FFMPEG_CMD[@]}" 2>&1 | stdbuf -oL tr '\r' '\n' | redact | tee -a "$LOG_FILE" "$FFMPEG_LOG"
  st=("${PIPESTATUS[@]}")
  set -e
  trap 'LAST_LINE=$LINENO' ERR

  end=$(date +%s)
  ENC_SECONDS=$((end - start))
  FFMPEG_STATUS=${st[0]}
  info "FFmpeg finished with exit status $FFMPEG_STATUS after $(fmt_elapsed "$ENC_SECONDS")"

  if (( FFMPEG_STATUS != 0 )); then
    classify_failure "$FFMPEG_LOG" encode
    fail "$CLS_CODE" "$CLS_MSG - FFmpeg exit status $FFMPEG_STATUS" "$CLS_HINT"
  fi
}

# ---------------------------------------------------------------------------
# Step 6: verify the result
# ---------------------------------------------------------------------------
verify_output() {
  local ok=1 err=$WORK_DIR/verify.err flat=$WORK_DIR/output.flat size rc=0

  note_ok()   { VERIFY_NOTES+=("[ok]   $1"); }
  note_fail() { VERIFY_NOTES+=("[FAIL] $1"); ok=0; }

  # 1. file exists and is not empty
  if [[ -s $TMP_OUT ]]; then
    size=$(stat -c %s -- "$TMP_OUT")
    FINAL_SIZE=$size
    note_ok "output file exists: $(fmt_size "$size")"
  else
    note_fail "output file is missing or empty"
  fi

  # 2. no HLS segment problems were logged (FFmpeg skips bad segments and still exits 0)
  SEGMENT_ERRORS=$(grep -Eic 'Failed to open segment|Failed to reload playlist|Error when loading first segment' "$FFMPEG_LOG" || true)
  if (( SEGMENT_ERRORS == 0 )); then
    note_ok 'no unavailable HLS segments reported by FFmpeg'
  else
    note_fail "FFmpeg reported $SEGMENT_ERRORS unavailable HLS segment/playlist error(s); the video would contain gaps"
  fi

  # 3. ffprobe can read it, and it has the expected streams
  if (( ok )) && ffprobe -v error -show_format -show_streams -of flat "$TMP_OUT" > "$flat" 2> "$err"; then
    awk "$ANALYZE_AWK" "$flat" > "$WORK_DIR/output.kv"
    load_kv "$WORK_DIR/output.kv" OUT
    if [[ $CONTAINER == aac ]]; then
      # Raw ADTS has no duration header (ffprobe only guesses from the file size), so
      # measure it exactly from the packet timestamps instead.
      local pkt_dur
      pkt_dur=$(ffprobe -v error -select_streams a:0 -show_entries packet=pts_time,duration_time -of csv=p=0 "$TMP_OUT" 2> /dev/null \
        | awk -F, '$1 != "N/A" && $1 != "" { p = $1 } $2 != "N/A" && $2 != "" { d = $2 } END { if (p != "") printf "%.3f", p + d }') || true
      if [[ $pkt_dur =~ ^[0-9]+(\.[0-9]+)?$ ]]; then OUT[DURATION]=$pkt_dur; fi
    fi
    note_ok "ffprobe can read the output (format: ${OUT[FORMAT_NAME]:-?})"
    if (( NO_VIDEO )); then
      note_ok "video not required ('-vn' is set)"
    elif (( ${OUT[NB_VIDEO]:-0} >= 1 )); then
      note_ok "video stream present: ${OUT[SEL_V_CODEC]:-?} ${OUT[SEL_V_WIDTH]:-?}x${OUT[SEL_V_HEIGHT]:-?}"
    else
      note_fail 'the output has no video stream'
    fi
    if (( NO_AUDIO )); then
      note_ok "audio not required ('-an' is set)"
    elif (( ${OUT[NB_AUDIO]:-0} >= 1 )); then
      note_ok "audio stream present: ${OUT[SEL_A_CODEC]:-?}"
    elif [[ -n ${SRC[SEL_A_CODEC]:-} ]]; then
      note_ok 'WARNING: the output has no audio stream although the source has audio (check your -map options)'
      warn 'The output has no audio stream although the source has audio. Check the -map options in config/encode.txt.'
    fi
  elif (( ok )); then
    note_fail "ffprobe cannot read the output file: $(head -n 3 "$err" | tr '\n' ' ')"
  fi

  # 4. duration roughly matches the source (skipped when trimming options are used)
  if (( ok )) && [[ ${OUT[DURATION]:-} =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    if (( LIMITED )); then
      note_ok "duration ${OUT[DURATION]} s (comparison skipped: -t/-ss/-to/-frames/-shortest is set)"
    elif [[ ${SRC[DURATION]:-} =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
      if awk -v o="${OUT[DURATION]}" -v s="${SRC[DURATION]}" 'BEGIN { t = s * 0.01; if (t < 2) t = 2; exit !(o >= s - t) }'; then
        note_ok "duration ${OUT[DURATION]} s matches the source (${SRC[DURATION]} s)"
      else
        note_fail "duration ${OUT[DURATION]} s is shorter than the source (${SRC[DURATION]} s)"
      fi
    else
      note_ok "duration ${OUT[DURATION]} s (source duration unknown, comparison skipped)"
    fi
  elif (( ok )); then
    note_fail 'the output has no readable duration'
  fi

  # 5. full decode pass: catches truncated or corrupt files
  if (( ok )) && [[ $VERIFY_DECODE == 1 ]]; then
    info 'Verifying the output by decoding it completely...'
    rc=0
    ffmpeg -nostdin -v error -xerror -i "$TMP_OUT" -map '0:v?' -map '0:a?' -f null - 2> "$err" || rc=$?
    if (( rc == 0 )); then
      note_ok 'full decode pass finished without errors'
    else
      note_fail "decode pass failed: $(head -n 3 "$err" | tr '\n' ' ')"
    fi
  elif (( ok )); then
    note_ok 'full decode pass skipped (CLOUDENCODE_VERIFY_DECODE=0)'
  fi

  local line
  for line in "${VERIFY_NOTES[@]}"; do info "verify: $line"; done

  if (( ok )); then
    VERIFY_RESULT=PASSED
    mv -f -- "$TMP_OUT" "$FINAL_OUT"
    TMP_OUT=''
  else
    VERIFY_RESULT=FAILED
    if (( SEGMENT_ERRORS > 0 )); then
      fail "$E_SOURCE" "HLS segments are unavailable: FFmpeg reported $SEGMENT_ERRORS segment/playlist error(s), so the output would contain gaps. The result was discarded." \
        "Segments could not be downloaded (expired token, removed segments or CDN errors). Get a fresh URL and re-run."
    fi
    fail "$E_VERIFY" "Output verification failed - the result must not be used." \
      "See the VERIFICATION section of the report."
  fi
}

# ---------------------------------------------------------------------------
main() {
  umask 022
  mkdir -p -- "$REPORT_DIR" "$OUTPUT_DIR"
  : > "$LOG_FILE"
  WORK_DIR=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cloudencode.XXXXXX")
  SECRETS_FILE=$WORK_DIR/secrets.txt
  : > "$SECRETS_FILE"
  trap on_exit EXIT
  trap 'LAST_LINE=$LINENO' ERR
  trap 'FAIL_MSG="Interrupted (job cancelled or timed out)"; FAIL_CODE=130; exit 130' INT TERM

  info 'CloudEncode starting'
  check_tools
  load_url
  load_headers
  load_config
  validate_args
  detect_options
  check_encoders
  build_input_opts
  probe_source
  pick_audio_language
  select_streams
  check_disk
  run_ffmpeg
  verify_output
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
