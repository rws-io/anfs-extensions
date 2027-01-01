#!/usr/bin/env bats
# cim's files name the tools' paths where the tools keep them (the renames: anfs/tools/<tool>),
# and a pcm-* kind takes its container's data directory from pcm itself (pcm show's data: in the
# organisation that runs it), never a path of its own (dd8f6ac5). Reads files only: no cim run.

setup() {
  PKG="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  KINDS="$PKG/home/.local/lib/anfs/tools/cim/kinds"
}

# The package's files (this one aside) whose lines match the Perl pattern $1: file:line: text
offending() {
  find "$PKG" -type f ! -path "$BATS_TEST_DIRNAME/paths.bats" ! -path '*/.terraform/*' -print0 |
    xargs -0 perl -ne 'BEGIN { $re = shift @ARGV } print "$ARGV:$.: $_" if /$re/; close ARGV if eof' "$1"
}

@test "no file names pcm's config outside ~/.config/anfs/tools/pcm, nor pcm's volumes by a path" {
  run offending '(?<!anfs/tools)/pcm/containers\b|\.(config|local/share|local/state|cache)/pcm\b|pcm/volumes\b'
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "$output"; false; }
}

@test "each pcm-* kind writes local.env in pcm's config and asks pcm show for its data directory" {
  local f kind name p n=0
  for f in "$KINDS"/pcm-*/playbook.yml; do
    kind="${f%/playbook.yml}" kind="${kind##*/}" name="${kind#pcm-}"
    p="$(sed -n "s/^    \([a-z]*\)_config: .*/\1/p" "$f")"
    [ -n "$p" ] || { echo "$kind: no <x>_config"; false; }
    grep -q "^    ${p}_config: .*}}/anfs/tools/pcm/containers/$name\"$" "$f" || { echo "$kind: ${p}_config"; false; }
    grep -qE "argv: \[\"\{\{ (${p}|anfs)_pcm \}\}\", show, (rws/)?$name, --json\]" "$f" || { echo "$kind: no pcm show $name --json"; false; }
    grep -q "^    ${p}_data: \"{{ (${p}_show.stdout | from_json).data }}\"$" "$f" || { echo "$kind: ${p}_data"; false; }
    n=$((n + 1))
  done
  [ "$n" -eq 5 ]
}

@test "no file names cim's library or state outside anfs/tools/cim" {
  run offending 'lib/cim/|\.local/(state|share)/cim/|\.(config|cache)/cim/|XDG_[A-Z]+_HOME"?/cim/'
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "$output"; false; }
}
