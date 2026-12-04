#!/usr/bin/env bash
# Search the EIA-608 closed captions inside recorded .ts/.mp4 files for keywords.
# See docs/FIND-IN-CAPTIONS.md.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: find-in-captions.sh [--terms "hock,earth saving"] [--terms-file keywords.txt]
                           [--out DIR] [--frames] FILE_OR_DIR...

  --terms        Comma-separated search terms (case-insensitive, fuzzy)
  --terms-file   One term per line (blank lines and # comments ignored)
  --out DIR      Working/output directory (default: ./captions-out)
                   DIR/srt/<file>.srt   raw caption extraction per file
                   DIR/captions.log     de-duplicated caption log (wall time, file, offset, text)
                   DIR/hits.tsv         hits table, tab-separated
                   DIR/frames/*.png     with --frames
  --frames       Grab a PNG from the recording at each hit offset
  -h, --help     Show this help

Directories are scanned (non-recursively) for *.ts and *.mp4. A filename containing
HHMMSS (e.g. r_220150.ts = 22:01:50) gives wall-clock times; otherwise offsets only.
Parts whose caption extraction fails are re-timed with -fflags +genpts into a temp dir.
USAGE
}

die() { echo "find-in-captions: $*" >&2; exit 1; }

TERMS=()
OUT="./captions-out"
FRAMES=0
INPUTS=()

add_terms() {  # comma-separated list -> TERMS
    local IFS=',' t
    for t in $1; do
        t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
        if [[ -n "$t" ]]; then TERMS+=("$t"); fi
    done
    return 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --terms)       [[ $# -ge 2 ]] || die "--terms needs a value"; add_terms "$2"; shift 2 ;;
        --terms-file)  [[ $# -ge 2 ]] || die "--terms-file needs a value"
                       [[ -f "$2" ]] || die "terms file not found: $2"
                       while IFS= read -r line || [[ -n "$line" ]]; do
                           [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
                           TERMS+=("$line")
                       done < "$2"
                       shift 2 ;;
        --out)         [[ $# -ge 2 ]] || die "--out needs a value"; OUT="$2"; shift 2 ;;
        --frames)      FRAMES=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        --)            shift; INPUTS+=("$@"); break ;;
        -*)            usage >&2; die "unknown option: $1" ;;
        *)             INPUTS+=("$1"); shift ;;
    esac
done

[[ ${#TERMS[@]} -gt 0 ]] || { usage >&2; die "give --terms and/or --terms-file"; }
[[ ${#INPUTS[@]} -gt 0 ]] || { usage >&2; die "no FILE_OR_DIR given"; }
command -v ffmpeg >/dev/null || die "ffmpeg not found"

# ---- collect files -----------------------------------------------------------
FILES=()
for p in "${INPUTS[@]}"; do
    if [[ -d "$p" ]]; then
        while IFS= read -r f; do FILES+=("$f"); done < <(
            find "$p" -maxdepth 1 -type f \( -iname '*.ts' -o -iname '*.mp4' \) | sort)
    elif [[ -f "$p" ]]; then
        FILES+=("$p")
    else
        die "not found: $p"
    fi
done
[[ ${#FILES[@]} -gt 0 ]] || die "no .ts/.mp4 files found"

mkdir -p "$OUT/srt"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/find-in-captions.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# ---- caption extraction ------------------------------------------------------
# The movie= filter parses its argument, so odd filenames are fed via a safe symlink.
extract_srt() {  # <media> <out.srt>
    local media="$1" srt="$2" link="$TMP/in.${1##*.}"
    ln -sf "$media" "$link"
    rm -f "$srt"
    ffmpeg -nostdin -loglevel error -y -f lavfi -i "movie=${link}[out+subcc]" \
        -map 0:s -f srt "$srt" 2>/dev/null || return 1
    [[ -s "$srt" ]]
}

# Raw captures can have scrambled timestamps: cue times stuck at 0 or jumping backwards.
# Healthy files have mostly distinct, increasing start times.
srt_timing_ok() {  # <srt>
    awk '/-->/ { split($1, a, /[:,]/); t = a[1]*3600 + a[2]*60 + a[3]
                 n++; if (!(t in seen)) { seen[t] = 1; d++ }
                 if (t + 5 < prev) back++; prev = t }
         END { exit !(n < 20 || (d >= n / 2 && back == 0)) }' "$1"
}

retime() {  # <media> <out>  -- rebuild timestamps of a raw capture
    ffmpeg -nostdin -loglevel error -y -fflags +genpts -i "$1" -map 0 -c copy "$2" 2>/dev/null
}

RETIMED_NOTE=()
for f in "${FILES[@]}"; do
    base="$(basename "$f")"
    srt="$OUT/srt/${base}.srt"
    if extract_srt "$f" "$srt" && srt_timing_ok "$srt"; then
        continue
    fi
    echo "find-in-captions: $base: extraction failed or timestamps scrambled, re-timing and retrying" >&2
    cp "$srt" "$srt.orig" 2>/dev/null || true
    rt="$TMP/retimed.${base##*.}"
    if retime "$f" "$rt" && extract_srt "$rt" "$srt"; then
        RETIMED_NOTE+=("$base")
        rm -f "$srt.orig"
    elif [[ -s "$srt.orig" ]]; then
        echo "find-in-captions: $base: re-time did not help; using original timestamps" >&2
        mv "$srt.orig" "$srt"
    else
        echo "find-in-captions: $base: no captions found" >&2
        : > "$srt"
    fi
    rm -f "$rt"
done

# ---- build de-duplicated caption log -----------------------------------------
# 608 roll-up repeats each line in two or three consecutive cues, and the bottom line
# grows word by word. A line is emitted once, when complete (or when it stops growing).
RAW="$TMP/raw.tsv"
: > "$RAW"
for f in "${FILES[@]}"; do
    base="$(basename "$f")"
    # Wall-clock start from an HHMMSS group in the name (00-23 / 00-59 / 00-59).
    start=""
    if [[ "$base" =~ (^|[^0-9])([0-2][0-9])([0-5][0-9])([0-5][0-9])([^0-9]|$) ]]; then
        h="${BASH_REMATCH[2]}"; m="${BASH_REMATCH[3]}"; s="${BASH_REMATCH[4]}"
        if [[ "$h" -lt 24 ]]; then start=$((10#$h * 3600 + 10#$m * 60 + 10#$s)); fi
    fi
    # Timestamps still unusable after re-timing (e.g. every PTS is 0): spread the cues
    # evenly over the media duration and flag the offsets as estimates ("~").
    est=0; dur=0
    if ! srt_timing_ok "$OUT/srt/${base}.srt"; then
        est=1
        dur="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$f" 2>/dev/null || echo 0)"
        [[ "$dur" =~ ^[0-9.]+$ ]] || dur=0
        echo "find-in-captions: $base: timestamps unusable, offsets estimated from cue order over ${dur}s" >&2
    fi
    ncues="$(grep -c -- '-->' "$OUT/srt/${base}.srt" || true)"
    awk -v base="$base" -v start="$start" -v est="$est" -v dur="$dur" -v ncues="$ncues" '
    function secs(ts,   a) { split(ts, a, /[:,]/); return a[1]*3600 + a[2]*60 + a[3] + a[4]/1000 }
    function clean(s) {
        gsub(/<[^>]*>/, "", s); gsub(/\{[^}]*\}/, "", s); gsub(/\r/, "", s)
        gsub(/[[:space:]]+/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s)
        return s
    }
    function emit(l, t) {
        if (l == "" || (l in recent)) return
        recent[l] = 1; order[++oc] = l
        if (oc > 12) delete recent[order[oc-12]]
        printf "%s\t%.3f\t%s\t%s\t%s\n", base, t, start, est, l
    }
    function flush_cue(   i) {
        if (n == 0) return
        if (pend != "") {
            ext = 0
            for (i = 1; i <= n; i++) if (index(L[i], pend) == 1) ext = 1
            if (!ext) { emit(pend, pendt); pend = "" }
        }
        for (i = 1; i < n; i++) {
            if (pend != "" && index(L[i], pend) == 1) { emit(L[i], pendt); pend = "" }
            else emit(L[i], t0)
        }
        if (pend != "" && index(L[n], pend) == 1) pend = L[n]
        else { pend = L[n]; pendt = t0 }
        n = 0
    }
    /-->/ { flush_cue(); t0 = est ? (ci++ / ncues) * dur : secs(substr($0, 1, 12)); incue = 1; next }
    /^\r?$/ { incue = 0; next }
    incue { c = clean($0); if (c != "") L[++n] = c; next }
    END { flush_cue(); emit(pend, pendt) }
    ' "$OUT/srt/${base}.srt" >> "$RAW"
done

# RAW columns: file, offset-seconds, file-start-wall-seconds (or empty), estimated flag, text
LOG="$OUT/captions.log"
awk -F'\t' '
    function hms(x,   h,m,s) { x = int(x) % 86400; h = int(x/3600); m = int((x%3600)/60); s = x%60; return sprintf("%02d:%02d:%02d", h, m, s) }
    function off(x,   m,s) { x = int(x); return (x >= 3600) ? sprintf("%d:%02d:%02d", x/3600, (x%3600)/60, x%60) : sprintf("%02d:%02d", x/60, x%60) }
    { w = ($3 == "") ? "--:--:--" : hms($3 + $2); printf "%s%s\t%s\t+%s%s\t%s\n", ($4 ? "~" : ""), w, $1, ($4 ? "~" : ""), off($2), $5 }' "$RAW" > "$LOG"

# ---- fuzzy patterns ----------------------------------------------------------
# Search text is lower-cased with apostrophes removed (chain's -> chains), so patterns
# use the same normalisation. Each term becomes an ERE:
#   * spaces/hyphens in the term match any run of spaces/hyphens
#   * terms of 6+ chars also tolerate one stray space/hyphen between letters
#     (hockeytown ~ "hockey town")
#   * short terms (<6) match whole words only, with an optional plural s
#   * "hock" expands to common mis-hearings: hock|hawk|hauck|hoch
fuzzy_pattern() {
    local term="$1" out="" i ch prev=""
    term="$(printf '%s' "$term" | tr '[:upper:]' '[:lower:]' | sed -e "s/[’']//g" -e 's/[^a-z0-9 -]//g')"
    local len=${#term}
    [[ $len -gt 0 ]] || return 0
    for ((i = 0; i < len; i++)); do
        ch="${term:i:1}"
        if [[ "$ch" == " " || "$ch" == "-" ]]; then
            if [[ "$prev" != "sep" ]]; then out+='[ -]+'; fi
            prev="sep"; continue
        fi
        if [[ $len -ge 6 && "$prev" == "ch" ]]; then out+='[ -]?'; fi
        out+="$ch"; prev="ch"
    done
    if [[ "$term" == "hock" ]]; then out='(hock|hawk|hauck|hoch)'
    elif [[ "$term" == hock\ * ]]; then out="(hock|hawk|hauck|hoch)${out#hock}"
    fi
    if [[ $len -lt 6 ]]; then out="(^|[^a-z0-9])(${out})s?([^a-z0-9]|\$)"; fi
    printf '%s' "$out"
}

PAT=""
for t in "${TERMS[@]}"; do
    p="$(fuzzy_pattern "$t")"
    if [[ -n "$p" ]]; then PAT="${PAT:+$PAT|}$p"; fi
done
[[ -n "$PAT" ]] || die "no usable search terms"

# ---- search ------------------------------------------------------------------
# A term split across two caption lines (hockey / town) is also caught: the previous
# line joined to the current one is tested when neither matches alone.
HITS="$OUT/hits.tsv"
FIC_PAT="$PAT" awk -F'\t' '
    BEGIN { pat = ENVIRON["FIC_PAT"] }
    function norm(s) { s = tolower(s); gsub(/’/, "", s); gsub(/\047/, "", s); return s }
    {
        cur = norm($4); hit = (cur ~ pat)
        if (hit) print $1 "\t" $2 "\t" $3 "\t" $4
        else if (!prevhit && prev != "" && prevfile == $2 && ((prev " " cur) ~ pat))
            print $1 "\t" $2 "\t" $3 "\t" prevtxt " / " $4
        prevhit = hit; prev = cur; prevtxt = $4; prevfile = $2
    }' "$LOG" > "$HITS"

# ---- optional frame grabs ----------------------------------------------------
frame_n=0
if [[ $FRAMES -eq 1 && -s "$HITS" ]]; then
    mkdir -p "$OUT/frames"
    while IFS=$'\t' read -r wall file off text; do
        src=""
        for f in "${FILES[@]}"; do
            if [[ "$(basename "$f")" == "$file" ]]; then src="$f"; fi
        done
        [[ -n "$src" ]] || continue
        o="${off#+}"
        if [[ "$o" == "~"* ]]; then
            echo "find-in-captions: $file: offset ${off} is an estimate, no frame grabbed" >&2
            continue
        fi
        if [[ "$o" =~ ^([0-9]+):([0-9]+):([0-9]+)$ ]]; then
            sec=$((10#${BASH_REMATCH[1]} * 3600 + 10#${BASH_REMATCH[2]} * 60 + 10#${BASH_REMATCH[3]}))
        else
            sec=$((10#${o%%:*} * 60 + 10#${o##*:}))
        fi
        png="$OUT/frames/${file%.*}_$(printf '%05d' "$sec").png"
        grab() { ffmpeg -nostdin -loglevel error -y -ss "$sec" -i "$1" -frames:v 1 "$png" 2>/dev/null && [[ -s "$png" ]]; }
        if ! grab "$src"; then
            rt="$TMP/frame.${src##*.}"
            if retime "$src" "$rt"; then
                grab "$rt" || echo "find-in-captions: frame grab failed: $file +$o" >&2
            fi
            rm -f "$rt"
        fi
        if [[ -s "$png" ]]; then frame_n=$((frame_n + 1)); fi
    done < "$HITS"
fi

# ---- report ------------------------------------------------------------------
nhits=$(wc -l < "$HITS" | tr -d ' ')
echo "Searched ${#FILES[@]} file(s); terms: ${TERMS[*]}"
echo "Pattern: $PAT"
if [[ ${#RETIMED_NOTE[@]} -gt 0 ]]; then echo "Re-timed before extraction: ${RETIMED_NOTE[*]}"; fi
echo
if [[ "$nhits" -eq 0 ]]; then
    echo "No hits."
else
    { printf 'WALL\tFILE\tOFFSET\tCAPTION\n'; cat "$HITS"; } | column -t -s $'\t'
fi
echo
echo "$nhits hit(s). Caption log: $LOG  Hits: $HITS"
if [[ $FRAMES -eq 1 ]]; then echo "$frame_n frame(s) saved in $OUT/frames"; fi
exit 0
