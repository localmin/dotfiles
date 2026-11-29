#!/usr/bin/env bash
# Estimate reading time for inbox daily notes and stamp it into the note head.
#
#   estimate [-p MIN_PER_PAPER_PAGE] [-s MIN_PER_SLIDE_PAGE] FILE...
#       Print the estimated minutes (integer, rounded up) needed to read FILEs.
#       Text files are counted as CJK characters + latin words. PDFs are counted
#       by page: papers are read closely (-p, default 2 min/page) and slide
#       decks are skimmed (-s, default 0.5 min/slide). A file is a slide deck
#       when the URL that fetch-batch.sh recorded for its NNN index in the
#       manifest.tsv beside it is a slide-sharing host, or when it is a PDF
#       whose first page is landscape. Slide-host text dumps are counted per
#       distinct slide image link; with no such link they fall back to text.
#       Without a manifest, or if pdfinfo cannot report a page size, the
#       slower rate is used.
#
#   split SECTIONS_FILE OUT_DIR
#       Split the article sections of SECTIONS_FILE by their "読了判定:" line into
#       OUT_DIR/today.md (即読了 + 要約で十分) and OUT_DIR/later.md (後で読む).
#       Sections without a verdict (e.g. 取得失敗) are dropped. Prints
#       "<today sections> <later sections>".
#
#   apply --today MIN --today-count N --later MIN --later-count N BODY_FILE
#       Insert or update the "推定読了時間" line right below the note title in
#       BODY_FILE. An existing line is ADDED TO, not replaced, so a second
#       capture on the same day accumulates. A line in the old single-total
#       format is refused (exit 2) because it cannot be split.
set -euo pipefail

CJK_CPM=500 # CJK characters per minute
EN_WPM=250  # latin words per minute
PDF_MPP=2   # minutes per paper (portrait) PDF page
SLIDE_MPP=0.5 # minutes per slide (landscape) PDF page

die() {
  echo "reading-time.sh: $*" >&2
  exit 2
}

numeric_or_empty() {
  case "$1" in
  '' | *[!0-9]*) echo '' ;;
  *) echo "$1" ;;
  esac
}

pdf_pages() {
  local file=$1 pages
  # pdfinfo reads the page tree properly, including PDF 1.5+ files that keep page
  # objects in compressed object streams. mdls only answers for Spotlight-indexed
  # locations (never $TMPDIR, where fetch-batch.sh writes), and the raw-byte scan
  # misses those compressed page trees -- both are fallbacks, not the primary.
  pages=$(numeric_or_empty "$(pdfinfo "$file" 2>/dev/null | awk '/^Pages:/ { print $2; exit }')")
  [ -n "$pages" ] ||
    pages=$(numeric_or_empty "$(mdls -raw -name kMDItemNumberOfPages "$file" 2>/dev/null || true)")
  [ -n "$pages" ] ||
    pages=$(numeric_or_empty "$(perl -0777 -ne 'my $n = () = /\/Type\s*\/Page[^s]/g; print $n' "$file" 2>/dev/null || true)")
  # Never fall through to 0: a silent 0 drops the PDF from the stamped total while
  # the command still looks successful.
  [ -n "$pages" ] && [ "$pages" -gt 0 ] ||
    die "page count unknown for $file (install poppler for pdfinfo, or pass the pages yourself)"
  echo "$pages"
}

# URL of a fetch-batch output file, looked up in the manifest.tsv beside it by the
# file's NNN index (so a PDF fetched later for the same row, e.g. a talk page's
# attachment, still maps to that row). Prints nothing when there is no match.
url_for_file() {
  local dir base manifest
  dir=$(dirname "$1")
  base=$(basename "$1")
  manifest="$dir/manifest.tsv"
  [ -f "$manifest" ] || return 0
  awk -F'\t' -v i="${base%.*}" 'NR > 1 && $1 == i { print $6; exit }' "$manifest"
}

# Slide-sharing hosts, judged by URL family rather than a list of known decks.
is_slide_url() {
  printf '%s\n' "$1" | grep -Eq \
    '^https?://(([^/]*\.)?speakerdeck\.com|docs\.google\.com/presentation|([^/]*\.)?slideshare\.net|([^/]*\.)?docswell\.com|researchmap\.jp/[^/]+/presentations)(/|$)'
}

# Number of distinct slides in a text dump: speakerdeck links every slide image as
# .../slide_N.jpg. Prints 0 when no such marker exists.
slide_count_text() {
  { grep -oE 'slide_[0-9]+\.(jpe?g|png|webp)' "$1" || true; } | sort -u | wc -l | tr -d ' '
}

pdf_is_landscape() {
  # pdfinfo prints e.g. "Page size:      792 x 612 pts"; width > height means slides.
  pdfinfo "$1" 2>/dev/null | awk '
    /^Page size:/ { if ($3 + 0 > $5 + 0) found = 1; exit }
    END { exit found ? 0 : 1 }
  '
}

count_text() {
  # prints "<cjk chars> <latin words>"
  perl -CSD -ne '
    s{https?://\S+}{}g;
    $cjk += () = /[\p{Han}\p{Hiragana}\p{Katakana}\p{InCJKSymbolsAndPunctuation}\p{Hangul}]/g;
    $en  += () = /[A-Za-z0-9]+(?:[\x27\x{2019}-][A-Za-z0-9]+)*/g;
    END { printf "%d %d\n", $cjk + 0, $en + 0 }
  ' "$1"
}

cmd_estimate() {
  while [ $# -gt 0 ]; do
    case "$1" in
    -p)
      [ $# -ge 2 ] || die "-p needs a value"
      PDF_MPP=$2
      shift 2
      ;;
    -s)
      [ $# -ge 2 ] || die "-s needs a value"
      SLIDE_MPP=$2
      shift 2
      ;;
    -*) die "unknown option: $1" ;;
    *) break ;;
    esac
  done
  # awk reads a non-number as 0, so a typo would silently zero every page.
  for v in "$PDF_MPP" "$SLIDE_MPP"; do
    printf '%s\n' "$v" | grep -Eq '^[0-9]+(\.[0-9]+)?$' || die "rates (-p/-s) must be non-negative numbers, got: $v"
  done
  # An empty set is legitimate: a day where every article was judged 即読了, or
  # where every fetch failed, contributes no article minutes.
  if [ $# -eq 0 ]; then
    echo 0
    return 0
  fi

  local total=0 file cjk en counts pages rate slide_host slides
  for file in "$@"; do
    [ -f "$file" ] || die "no such file: $file"
    slide_host=0
    if is_slide_url "$(url_for_file "$file")"; then slide_host=1; fi
    case "$file" in
    *.pdf)
      # Assign first: pdf_pages' die would only kill the subshell inside awk -v.
      pages=$(pdf_pages "$file") || exit $?
      rate=$PDF_MPP
      if [ "$slide_host" = 1 ] || pdf_is_landscape "$file"; then rate=$SLIDE_MPP; fi
      total=$(awk -v t="$total" -v p="$pages" -v m="$rate" 'BEGIN { print t + p * m }')
      ;;
    *)
      slides=0
      [ "$slide_host" = 1 ] && slides=$(slide_count_text "$file")
      if [ "$slides" -gt 0 ]; then
        total=$(awk -v t="$total" -v p="$slides" -v m="$SLIDE_MPP" 'BEGIN { print t + p * m }')
        continue
      fi
      # No here-document: bash 3.2 writes its temp file under /tmp, which the
      # agent sandbox denies, and the whole estimate then fails.
      counts=$(count_text "$file")
      cjk=${counts% *}
      en=${counts#* }
      total=$(awk -v t="$total" -v c="${cjk:-0}" -v w="${en:-0}" -v cpm="$CJK_CPM" -v wpm="$EN_WPM" \
        'BEGIN { print t + c / cpm + w / wpm }')
      ;;
    esac
  done
  awk -v t="$total" 'BEGIN { m = int(t); if (t > m) m++; if (m < 1 && t > 0) m = 1; print m }'
}

cmd_split() {
  [ $# -eq 2 ] || die "usage: split SECTIONS_FILE OUT_DIR"
  [ -f "$1" ] || die "no such file: $1"
  [ -d "$2" ] || die "no such directory: $2"
  perl -CSD -e '
    use utf8;
    my ($src, $dir) = @ARGV;
    open(my $in, "<:encoding(UTF-8)", $src) or die "cannot read $src\n";
    my (@blocks, $cur);
    # A "## " line inside a code fence is code, not a section heading. As in
    # CommonMark, a fence closes only on the same marker character repeated at
    # least as many times as the opener.
    my $fence = "";
    while (my $l = <$in>) {
      if ($l =~ /^\s*((`{3,}|~{3,}))/) {
        my $m = $1;
        if ($fence eq "") { $fence = $m }
        elsif (substr($m, 0, 1) eq substr($fence, 0, 1) && length($m) >= length($fence)
               && $l =~ /^\s*\Q$m\E\s*$/) { $fence = "" }
      }
      if ($fence eq "" && $l =~ /^## /) { push @blocks, $cur if defined $cur; $cur = ""; }
      $cur .= $l if defined $cur;
    }
    push @blocks, $cur if defined $cur;
    my ($today, $later, $nt, $nl) = ("", "", 0, 0);
    # Tolerate the usual drift in how the line is written: leading spaces, a
    # full-width colon, bold around the verdict.
    my $pre = qr/^\s*-\s*読了判定\s*[:：]\s*\**\s*/m;
    for my $b (@blocks) {
      # Two verdict lines in one block means sections were merged (e.g. by an
      # unclosed fence): the counts would be wrong, so refuse.
      my $verdicts = () = $b =~ /${pre}/g;
      if ($verdicts > 1) {
        my ($h) = $b =~ /^(## [^\n]*)/;
        print STDERR "reading-time.sh: several 読了判定 lines in one section (unclosed code fence?): $h\n";
        exit 3;
      }
      if    ($b =~ /${pre}後で読む/)              { $later .= $b; $nl++ }
      elsif ($b =~ /${pre}(?:即読了|要約で十分)/) { $today .= $b; $nt++ }
      elsif ($b =~ /読了判定/) {
        # A verdict nobody recognises: dropping it would stamp too few minutes.
        my ($h) = $b =~ /^(## [^\n]*)/;
        print STDERR "reading-time.sh: unrecognised 読了判定 in section: $h\n";
        exit 3;
      }
    }
    # Write only once every block is classified, so a refusal leaves no partial files.
    for my $out (["today.md", $today], ["later.md", $later]) {
      open(my $fh, ">:encoding(UTF-8)", "$dir/$out->[0]") or die "cannot write $out->[0]\n";
      print $fh $out->[1];
      close($fh) or die "cannot write $out->[0]\n";
    }
    print "$nt $nl\n";
  ' -- "$1" "$2" || {
    local rc=$?
    [ "$rc" -eq 3 ] && exit 2
    die "split failed (perl exit $rc)"
  }
}

cmd_apply() {
  local today='' today_count='' later='' later_count='' body='' v
  while [ $# -gt 0 ]; do
    case "$1" in
    --today)
      [ $# -ge 2 ] || die "--today needs a value"
      today=$2
      shift 2
      ;;
    --today-count)
      [ $# -ge 2 ] || die "--today-count needs a value"
      today_count=$2
      shift 2
      ;;
    --later)
      [ $# -ge 2 ] || die "--later needs a value"
      later=$2
      shift 2
      ;;
    --later-count)
      [ $# -ge 2 ] || die "--later-count needs a value"
      later_count=$2
      shift 2
      ;;
    -*) die "unknown option: $1" ;;
    *)
      body=$1
      shift
      ;;
    esac
  done
  for v in "$today" "$today_count" "$later" "$later_count"; do
    case "$v" in
    '' | *[!0-9]*) die "apply needs --today/--today-count/--later/--later-count as non-negative integers" ;;
    esac
  done
  [ -n "$body" ] && [ -f "$body" ] || die "apply needs an existing body file"

  local tmp
  tmp=$(mktemp "${TMPDIR:-/tmp}/reading-time.XXXXXX") || die "cannot create a temp file"
  # perl exits 3 on a stamped line it cannot parse (the old single-total format):
  # adding to it would silently miscount, so refuse and leave BODY untouched.
  local rc=0
  perl -CSD -s -e '
    use utf8;
    my ($tm, $tc, $lm, $lc) = ($T + 0, $TC + 0, $L + 0, $LC + 0);
    my @lines = <STDIN>;
    my $idx = -1;
    for my $i (0 .. $#lines) {
      next unless $lines[$i] =~ /^> 推定読了時間:/;
      $idx = $i;
      if ($lines[$i] =~ /^> 推定読了時間: 今日 約 (\d+) 分（要約 (\d+) 本）\/ 後で読む 約 (\d+) 分（要約 \+ 記事 (\d+) 本）/) {
        $tm += $1; $tc += $2; $lm += $3; $lc += $4;
      } else {
        exit 3;
      }
      last;
    }
    my $line = sprintf("> 推定読了時間: 今日 約 %d 分（要約 %d 本）/ 後で読む 約 %d 分（要約 + 記事 %d 本）\n",
                       $tm, $tc, $lm, $lc);
    if ($idx >= 0) {
      $lines[$idx] = $line;
    } else {
      my $at = 0;
      for my $i (0 .. $#lines) {
        if ($lines[$i] =~ /^# /) { $at = $i + 1; last }
      }
      splice(@lines, $at, 0, "\n", $line);
    }
    print @lines;
  ' -- -T="$today" -TC="$today_count" -L="$later" -LC="$later_count" <"$body" >"$tmp" || rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp"
    [ "$rc" -eq 3 ] && die "$body has a stamped line in the old single-total format; fix or remove it by hand first"
    die "apply failed (perl exit $rc)"
  fi
  cat "$tmp" >"$body"
  rm -f "$tmp"
  grep -m1 '^> 推定読了時間:' "$body"
}

case "${1:-}" in
estimate)
  shift
  cmd_estimate "$@"
  ;;
split)
  shift
  cmd_split "$@"
  ;;
apply)
  shift
  cmd_apply "$@"
  ;;
*)
  die "usage: reading-time.sh estimate [-p MIN] [-s MIN] FILE... | split SECTIONS OUT_DIR | apply --today N --today-count N --later N --later-count N BODY"
  ;;
esac
