# Prints `<file>:<line>: <name>=` for each assignment to one of `names` (a regex alternation) that no `local` or
# `declare` of an enclosing function covers. Heredoc bodies are skipped: they are other languages' text.
FNR == 1 { depth = 0; heredoc = "" }
heredoc != "" { if ($0 ~ ("^[ \t]*" heredoc "$")) heredoc = ""; next }
{
  code = $0
  sub(/^[ \t]*#.*/, "", code)
  if (match(code, /<<-?[ \t]*["']?[A-Za-z_]+["']?/)) {
    heredoc = substr(code, RSTART, RLENGTH)
    gsub(/^<<-?[ \t]*["']?|["']$/, "", heredoc)
  }
  if (code ~ /^[ \t]*[A-Za-z_][A-Za-z0-9_-]*[ \t]*\(\)[ \t]*\{/) {
    depth++
    match(code, /^[ \t]*/); indent[depth] = RLENGTH; locals[depth] = " "
  }
  s = code
  while (match(s, /(^|[;&|{][ \t]*|[ \t])(local|declare)([ \t]+-[a-zA-Z]+)*[ \t]+/)) {
    rest = substr(s, RSTART + RLENGTH)
    n = split(rest, w, /[ \t;]+/)
    for (i = 1; i <= n; i++) { v = w[i]; sub(/=.*/, "", v); if (depth > 0) locals[depth] = locals[depth] v " " }
    s = substr(s, RSTART + RLENGTH)
  }
  s = code
  while (match(s, "(^[ \t]*|[;&|(][ \t]*)(" names ")=")) {
    nm = substr(s, RSTART, RLENGTH); sub(/=$/, "", nm); gsub(/^[;&|( \t]+/, "", nm)
    ok = 0
    for (d = 1; d <= depth; d++) if (index(locals[d], " " nm " ")) ok = 1
    if (!ok) print FILENAME ":" FNR ": " nm "="
    s = substr(s, RSTART + RLENGTH)
  }
  if (depth > 0 && code ~ /\}[ \t]*$/) {
    match(code, /^[ \t]*/)
    if (RLENGTH == indent[depth]) depth--
  }
}
