#!/usr/bin/env bash
# Regression test for reading-time.sh. Offline, no MCP, no credentials.
# Override the scratch location with TEST_TMPDIR when TMPDIR is not writable.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
rt="$here/reading-time.sh"
work=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/test-reading-time.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

pass=0
fail=0

check() {
  local name=$1 want=$2 got=$3
  if [ "$want" = "$got" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $name"
    echo "  want: $want"
    echo "  got : $got"
  fi
}

# --- estimate -----------------------------------------------------------
perl -e 'print "あ" x 1000, "\n"' >"$work/cjk.md"
perl -e 'print "word " x 500, "\n"' >"$work/en.md"
: >"$work/empty.md"
echo "https://example.com/あああああああああああ" >"$work/url.md"

check "estimate: 1000 CJK chars at 500 cpm" "2" "$("$rt" estimate "$work/cjk.md")"
check "estimate: 500 latin words at 250 wpm" "2" "$("$rt" estimate "$work/en.md")"
check "estimate: several files sum up" "4" "$("$rt" estimate "$work/cjk.md" "$work/en.md")"
check "estimate: empty file is 0" "0" "$("$rt" estimate "$work/empty.md")"
check "estimate: URLs are not counted" "0" "$("$rt" estimate "$work/url.md")"

check "estimate: no files is 0, not an error" "0" "$("$rt" estimate)"

"$rt" estimate "$work/missing.md" >/dev/null 2>&1
check "estimate: missing file exits 2" "2" "$?"

# --- estimate: PDFs -----------------------------------------------------
# Minimal two-page PDF; readable both by pdfinfo and by the raw-byte fallback.
# printf, not a here-document: bash 3.2 puts here-document temp files under /tmp,
# which the agent sandbox denies, so the suite would not run there.
printf '%s\n' \
  '%PDF-1.4' \
  '1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj' \
  '2 0 obj << /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >> endobj' \
  '3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj' \
  '4 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj' \
  'trailer << /Root 1 0 R >>' \
  '%%EOF' >"$work/two-pages.pdf"

check "estimate: PDF at 2 min/page" "4" "$("$rt" estimate "$work/two-pages.pdf")"
check "estimate: -p overrides min/page" "10" "$("$rt" estimate -p 5 "$work/two-pages.pdf")"

# Landscape pages are slide decks: they are skimmed, so they get their own (lower) rate.
sed 's#\[0 0 612 792\]#[0 0 792 612]#g' "$work/two-pages.pdf" >"$work/slides.pdf"
check "estimate: landscape PDF at 0.5 min/page" "1" "$("$rt" estimate "$work/slides.pdf")"
check "estimate: -s overrides slide min/page" "6" "$("$rt" estimate -s 3 "$work/slides.pdf")"
check "estimate: -p does not touch slide PDFs" "1" "$("$rt" estimate -p 5 "$work/slides.pdf")"
check "estimate: paper and slide PDFs sum up" "5" "$("$rt" estimate "$work/two-pages.pdf" "$work/slides.pdf")"

# A typo in a rate must not silently turn into 0 minutes.
"$rt" estimate -s 0,5 "$work/slides.pdf" >/dev/null 2>&1
check "estimate: a non-numeric -s exits 2" "2" "$?"
"$rt" estimate -p abc "$work/two-pages.pdf" >/dev/null 2>&1
check "estimate: a non-numeric -p exits 2" "2" "$?"

# --- estimate: slide hosts (URL looked up in fetch-batch's manifest.tsv) ---
# A slide-host page is skimmed slide by slide, so it is counted per slide at the
# slide rate instead of by its (long) transcript text.
mkdir "$work/fetch"
printf 'idx\tkind\tstatus\ttitle\tpath\turl\n' >"$work/fetch/manifest.tsv"
printf '001\thtml\tok\tdeck\t%s\t%s\n' "$work/fetch/001.md" "https://speakerdeck.com/u/deck" >>"$work/fetch/manifest.tsv"
printf '002\thtml\tok\tdeck\t%s\t%s\n' "$work/fetch/002.md" "https://speakerdeck.com/u/nodeck" >>"$work/fetch/manifest.tsv"
printf '003\thtml\tok\ttalk\t%s\t%s\n' "$work/fetch/003.md" "https://researchmap.jp/someone/presentations/123" >>"$work/fetch/manifest.tsv"
printf '004\tpdf\tok\tpaper\t%s\t%s\n' "$work/fetch/004.pdf" "https://arxiv.org/pdf/2609.00001" >>"$work/fetch/manifest.tsv"
{
  perl -e 'print "あ" x 5000, "\n"'
  for n in 1 2 3 4; do
    printf -- '- [](https://files.speakerdeck.com/presentations/abc/slide_%d.jpg)\n' "$n"
    printf -- '- [](https://files.speakerdeck.com/presentations/abc/slide_%d.jpg)\n' "$n"
  done
} >"$work/fetch/001.md"
perl -e 'print "あ" x 5000, "\n"' >"$work/fetch/002.md"
cp "$work/two-pages.pdf" "$work/fetch/003.pdf" # portrait handout attached to a talk page
cp "$work/two-pages.pdf" "$work/fetch/004.pdf"
cp "$work/fetch/001.md" "$work/nomanifest.md"

check "estimate: speakerdeck page counted per distinct slide" "2" "$("$rt" estimate "$work/fetch/001.md")"
check "estimate: -s applies to slide-host pages" "8" "$("$rt" estimate -s 2 "$work/fetch/001.md")"
check "estimate: slide host without slide markers falls back to text" "10" "$("$rt" estimate "$work/fetch/002.md")"
check "estimate: portrait PDF from a talk page is slides" "1" "$("$rt" estimate "$work/fetch/003.pdf")"
check "estimate: portrait PDF from a paper host stays a paper" "4" "$("$rt" estimate "$work/fetch/004.pdf")"
check "estimate: no manifest means text as before" "10" "$("$rt" estimate "$work/nomanifest.md")"

# A PDF no extractor can read must fail loudly rather than count as 0 minutes.
printf 'not a pdf at all\n' >"$work/broken.pdf"
out=$("$rt" estimate "$work/broken.pdf" 2>&1)
status=$?
check "estimate: unreadable PDF exits 2" "2" "$status"
case "$out" in
*"page count unknown"*) pass=$((pass + 1)) ;;
*)
  fail=$((fail + 1))
  echo "FAIL: estimate: unreadable PDF explains itself"
  echo "  got : $out"
  ;;
esac

# --- split --------------------------------------------------------------
printf '%s\n' \
  '## 即読了の記事' '' '- URL: https://example.com/a' '- 読了判定: 即読了' '' \
  '### 要約' '' 'あああ' '' '### メモ' '' '' '' '---' '' \
  '## 要約で十分の記事' '' '- URL: https://example.com/b' '- 読了判定: 要約で十分' '' \
  '### 要約' '' 'いいい' '' '---' '' \
  '## 後で読む記事' '' '- URL: https://example.com/c' '- 読了判定: 後で読む' '' \
  '### 要約' '' 'ううう' '' '---' '' \
  '## 取得失敗' '' '- https://example.com/d — ax: fetch failed: 403' >"$work/sections.md"
mkdir "$work/split"
check "split: counts are printed as today/later" \
  "2 1" "$("$rt" split "$work/sections.md" "$work/split")"
check "split: today holds 即読了 and 要約で十分" \
  "## 即読了の記事|## 要約で十分の記事" \
  "$(grep '^## ' "$work/split/today.md" | paste -sd'|' -)"
check "split: later holds 後で読む only" \
  "## 後で読む記事" "$(grep '^## ' "$work/split/later.md")"
check "split: the failure section is in neither file" \
  "0" "$(cat "$work/split"/*.md | grep -c '取得失敗')"

# Verdict lines written slightly off-format must still be sorted, not dropped.
printf '%s\n' \
  '## 太字' '- 読了判定: **後で読む**' '' \
  '## 全角コロン' '- 読了判定：要約で十分' '' \
  '## 字下げ' '  - 読了判定: 即読了' >"$work/variants.md"
mkdir "$work/split2"
check "split: bold, full-width colon and indent are recognised" \
  "2 1" "$("$rt" split "$work/variants.md" "$work/split2")"

# A "## " line inside a code fence is code, not a section heading.
printf '%s\n' \
  '## コード入り' '- 読了判定: 後で読む' '' '### 要約' '' '```bash' '## setup step' 'make' '```' '' '末尾の行' >"$work/fenced.md"
mkdir "$work/split4"
check "split: a heading inside a code fence does not cut the section" \
  "0 1" "$("$rt" split "$work/fenced.md" "$work/split4")"
check "split: text after the fence stays in the section" \
  "1" "$(grep -c '末尾の行' "$work/split4/later.md")"

# A fence closes only on the same marker, at least as long as the opener.
printf '%s\n' \
  '## 入れ子' '- 読了判定: 後で読む' '' '````md' '```' '## not a heading' '```' '````' '' \
  '## 次の記事' '- 読了判定: 即読了' >"$work/nested.md"
mkdir "$work/split5"
check "split: a longer fence is not closed by a shorter one" \
  "1 1" "$("$rt" split "$work/nested.md" "$work/split5")"
check "split: the nested fence body stays in its section" \
  "1" "$(grep -c 'not a heading' "$work/split5/later.md")"

# An unclosed fence would merge every later section into one: refuse instead of
# stamping counts for the wrong number of sections.
printf '%s\n' \
  '## 閉じ忘れ' '- 読了判定: 後で読む' '' '```bash' 'echo hi' '' \
  '## 巻き込まれる記事' '- 読了判定: 即読了' >"$work/unclosed.md"
mkdir "$work/split6"
"$rt" split "$work/unclosed.md" "$work/split6" >/dev/null 2>&1
check "split: merged sections (two verdicts in one) exit 2" "2" "$?"

# A section that has a verdict line nobody recognises must fail loudly: dropping
# it would stamp too few minutes with no warning.
printf '%s\n' '## 謎の判定' '- 読了判定: あとで' >"$work/unknown.md"
mkdir "$work/split3"
out=$("$rt" split "$work/unknown.md" "$work/split3" 2>&1)
check "split: an unknown verdict exits 2" "2" "$?"
check "split: a refused split leaves no partial output" \
  "0" "$(find "$work/split3" -type f | wc -l | tr -d ' ')"
case "$out" in
*"謎の判定"*) pass=$((pass + 1)) ;;
*)
  fail=$((fail + 1))
  echo "FAIL: split: an unknown verdict names its section"
  echo "  got : $out"
  ;;
esac

# --- apply --------------------------------------------------------------
printf '# inbox 2026-09-21\n\n## [title]\n' >"$work/body.md"

check "apply: inserts the line" \
  "> 推定読了時間: 今日 約 6 分（要約 4 本）/ 後で読む 約 36 分（要約 + 記事 8 本）" \
  "$("$rt" apply --today 6 --today-count 4 --later 36 --later-count 8 "$work/body.md")"

check "apply: a second capture accumulates" \
  "> 推定読了時間: 今日 約 8 分（要約 5 本）/ 後で読む 約 46 分（要約 + 記事 11 本）" \
  "$("$rt" apply --today 2 --today-count 1 --later 10 --later-count 3 "$work/body.md")"

check "apply: the line sits under the title" \
  "# inbox 2026-09-21" "$(sed -n '1p' "$work/body.md")"
check "apply: the note body is kept" \
  "## [title]" "$(sed -n '5p' "$work/body.md")"
check "apply: only one line is stamped" \
  "1" "$(grep -c '^> 推定読了時間:' "$work/body.md")"

"$rt" apply --today x --today-count 1 --later 1 --later-count 1 "$work/body.md" >/dev/null 2>&1
check "apply: non-numeric minutes exit 2" "2" "$?"

"$rt" apply --today-count 1 --later 1 --later-count 1 --today >/dev/null 2>&1
check "apply: a value-less flag exits 2" "2" "$?"

"$rt" apply --today 1 --today-count 1 --later 1 --later-count 1 "$work/missing.md" >/dev/null 2>&1
check "apply: missing body exits 2" "2" "$?"

# A line in the old single-total format cannot be split into today/later, so
# adding to it would silently miscount: refuse instead.
printf '# inbox 2026-09-22\n\n> 推定読了時間: 約 42 分（要約 6 分 + 記事 36 分 / 12 本）\n' >"$work/legacy.md"
"$rt" apply --today 1 --today-count 1 --later 1 --later-count 1 "$work/legacy.md" >/dev/null 2>&1
check "apply: a legacy-format line exits 2" "2" "$?"
check "apply: a legacy-format line is left untouched" \
  "> 推定読了時間: 約 42 分（要約 6 分 + 記事 36 分 / 12 本）" \
  "$(sed -n '3p' "$work/legacy.md")"

echo "passed: $pass, failed: $fail"
[ "$fail" -eq 0 ]
