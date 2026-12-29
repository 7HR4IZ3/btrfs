#!/bin/bash
# Posts a file as an annotation on the run, as those can be read without signing in to GitHub.
# Usage: annotate.sh <notice|warning|error> <title> <file>
[ -s "$3" ] || exit 0
text=$(head -c 3500 "$3" | tr -d '\r' | sed 's/%/%25/g' | awk '{ printf "%s%%0A", $0 }')
echo "::$1 title=$2::$text"
