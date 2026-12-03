#!/bin/bash
# Static code-health metrics for docs/audit. Run from the repo root: ./scripts/metrics.sh
S=$(git ls-files 'Sources/*.swift'); T=$(git ls-files 'Tests/*.swift'); J=$(git ls-files 'Extensions/Chrome/*.js')
echo "src_files=$(echo "$S"|wc -l|tr -d ' ') src_loc=$(cat $S|wc -l|tr -d ' ') test_files=$(echo "$T"|wc -l|tr -d ' ') test_loc=$(cat $T|wc -l|tr -d ' ') ext_js_loc=$(cat $J|wc -l|tr -d ' ')"
echo "largest: $(wc -l $S | sort -rn | sed -n '2,6p' | awk '{printf "%s:%s ", $2, $1}')"
echo "files_over_500=$(for f in $S; do n=$(wc -l <$f); [ $n -gt 500 ] && echo x; done | wc -l|tr -d ' ')"
echo "try_bang=$(cat $S | grep -o 'try!' | wc -l|tr -d ' ') try_q=$(cat $S | grep -o 'try?' | wc -l|tr -d ' ') as_bang=$(cat $S | grep -o 'as!' | wc -l|tr -d ' ') fatalError=$(cat $S | grep -o 'fatalError' | wc -l|tr -d ' ')"
echo "unchecked_sendable=$(cat $S | grep -o '@unchecked Sendable' | wc -l|tr -d ' ') nonisolated_unsafe=$(cat $S | grep -o 'nonisolated(unsafe)' | wc -l|tr -d ' ')"
echo "DateFormatter_ctor=$(cat $S | grep -oE '(^|[^[:alnum:]_])DateFormatter\(\)' | wc -l|tr -d ' ') ISO8601DateFormatter_ctor=$(cat $S | grep -o 'ISO8601DateFormatter()' | wc -l|tr -d ' ')"
echo "tests=$(cat $T | grep -o '@Test' | wc -l|tr -d ' ') ext_tests=$(cat Extensions/tests/*.mjs | grep -cE "^\s*test\(|\btest\(" )"
echo "todo_fixme=$(cat $S | grep -cE 'TODO|FIXME|HACK')"
