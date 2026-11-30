#!/usr/bin/env bash
# Internal lint entrypoint, run inside the pinned Super-Linter image locally/CI.
# Requires Helm and Trivy. Renders all charts outside the checkout; no cluster access.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$root"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/rendered"
find platform -type f -name Chart.yaml -print0 >"$work/charts"
[[ -s "$work/charts" ]] || {
	printf 'ERROR: No Helm charts found.\n' >&2
	exit 1
}
while IFS= read -r -d '' manifest; do
	chart=${manifest%/Chart.yaml}
	printf 'Rendering chart for Trivy: %s\n' "$chart"
	helm template lint "$chart" --namespace lint \
		--values .github/linters/helm-values.json \
		--set-file meterCode=platform/benchmark/meter.js \
		--output-dir "$work/chart"
	mkdir -p "$work/rendered/$chart"
	# Helm nests output below the chart's declared name. Preserve repository
	# paths instead so the shared Trivy exceptions remain chart-specific.
	for output in "$work/chart"/*; do
		cp -R "$output/." "$work/rendered/$chart/"
	done
	rm -rf -- "$work/chart"
done <"$work/charts"

# The filesystem scan excludes raw Go templates. Here only rendered YAML exists,
# so those skips must not remove the manifests being checked.
unset TRIVY_SKIP_FILES
trivy config --config .github/linters/trivy.yaml --misconfig-scanners kubernetes "$work/rendered"
