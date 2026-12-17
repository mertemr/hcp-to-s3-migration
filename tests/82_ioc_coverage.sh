#!/usr/bin/env bash
# migration-guide, "Query covers every IOC" and "Precaution labelled": every indicator of compromise
# from HCSEC-2026-64 appears defanged in the prose of docs/post-incident.md and plain inside a ```sql
# block, and the rotation item carries the precaution label. Needs no Floci.
set -euo pipefail
cd "$(dirname "$0")/.."

doc=docs/post-incident.md
fail=0
bad() { echo "FAIL: $*" >&2; fail=1; }

# Fixed list, copied from the bulletin: plain value|defanged value.
iocs=(
  "154.192.25.245|154.192.25[.]245"
  "32.197.127.15|32.197.127[.]15"
  "84.75.40.249|84.75.40[.]249"
  "euploading.com|euploading[.]com"
  "app.lhr.life|app.lhr[.]life"
)

sql="$(awk '/^```sql/{on=1;next} /^```/{on=0} on' "$doc")"
prose="$(awk '/^```/{on=!on;next} !on' "$doc")"

for e in "${iocs[@]}"; do
  plain="${e%%|*}"; defanged="${e##*|}"
  grep -qF -- "$defanged" <<<"$prose" || bad "$defanged missing from the prose (defanged)"
  grep -qF -- "$plain" <<<"$sql"      || bad "$plain missing from the SQL blocks"
  # prose must never contain the plain form
  grep -qF -- "$plain" <<<"$prose"    && bad "$plain appears undefanged in the prose"
done

label="HashiCorp did not ask customers to do this"
line="$(grep -nF -- "$label" "$doc" | head -1 | cut -d: -f1 || true)"
head_line="$(grep -nE '^### [0-9]+\. Rotate cloud credentials' "$doc" | head -1 | cut -d: -f1 || true)"
if [ -z "$line" ] || [ -z "$head_line" ]; then
  bad "precaution label or rotation heading missing"
elif [ $((line - head_line)) -gt 3 ] || [ "$line" -lt "$head_line" ]; then
  bad "precaution label is not next to the rotation heading"
fi

[ "$fail" -eq 0 ] || exit 1
echo "PASS: ${#iocs[@]} IOCs covered in prose and SQL; precaution label present"
