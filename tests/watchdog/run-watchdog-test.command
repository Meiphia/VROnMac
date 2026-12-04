#!/bin/bash
# Runs the frame-watchdog self-test with CrossOver's Wine and saves the reports next to this script.
# Takes about a minute. Creates (once) a CrossOver bottle named "vronmac-watchdog-test".
set -euo pipefail
cd "$(dirname "$0")"
CX="/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin"
BOTTLE=vronmac-watchdog-test
[ -x "$CX/wine" ] || { echo "CrossOver not found at $CX"; exit 1; }
if [ ! -d "$HOME/Library/Application Support/CrossOver/Bottles/$BOTTLE" ]; then
	"$CX/cxbottle" --create --bottle "$BOTTLE" --template win10_64 >/dev/null
fi
mkdir -p results
for scenario in gpu heap loader; do
	out="$PWD/results/$scenario"
	rm -rf "$out"; mkdir -p "$out"
	echo "== $scenario"
	WINEDEBUG=-all "$CX/wine" --bottle "$BOTTLE" --wait-children "$PWD/watchdog_test.exe" "$scenario" "Z:${out//\//\\}" \
		> "$out/stdout.txt" 2>&1 || echo "(exit $?)"
	grep -E "STALL|probes|loader lock|runtime lock|all-threads" "$out/vrconmac_watchdog.log" 2>/dev/null || echo "no watchdog log"
done
echo
echo "Reports saved in $PWD/results"
read -n 1 -s -r -p "Press any key to close"
