#!/usr/bin/env bash
# Developer-only Super-Linter entry point. Requires Docker; no Azure/GitHub login.
# Containers see only a source snapshot, never the checkout or its Git metadata.
# Tools download public schemas/databases; no host runtime socket is passed.
set -euo pipefail

prepare_workspace() {
	local root=$1 work=$2 file
	mkdir -p "$work/source" "$work/baseline"
	git -C "$root" ls-files --cached --others --exclude-standard --deduplicate -z >"$work/candidates"
	: >"$work/files"
	while IFS= read -r -d '' file; do
		if git -C "$root" check-ignore --no-index --quiet -- "$file"; then
			continue
		else
			local status=$?
			[[ $status == 1 ]] || return "$status"
		fi
		[[ -e "$root/$file" || -L "$root/$file" ]] || continue
		if [[ ! -f "$root/$file" || "$(realpath -- "$root/$file")" != "$root/$file" ]]; then
			printf 'ERROR: Local lint requires regular source files without symlinks: %s\n' "$file" >&2
			return 1
		fi
		(cd "$root" && cp --parents --preserve=mode -- "$file" "$work/source")
		(cd "$work/source" && cp --parents --preserve=mode -- "$file" "$work/baseline")
		printf '%s\0' "$file" >>"$work/files"
	done <"$work/candidates"
	# Only synthetic source metadata is needed by Git-aware linters; never copy
	# local remotes, credential headers, hooks, history or ignored Git objects.
	git -C "$work/source" init --quiet --initial-branch=main --template=
	git -C "$work/source" add --force --all
	git -C "$work/source" -c user.name=Lint -c user.email=lint@example.invalid -c core.hooksPath=/dev/null \
		-c commit.gpgSign=false commit --quiet --no-verify \
		-m 'chore: lint source snapshot' \
		-m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>'
}

apply_fixes() {
	local root=$1 work=$2 file
	local -a changed=()
	while IFS= read -r -d '' file; do
		if [[ ! -f "$work/source/$file" || "$(realpath -- "$work/source/$file")" != "$work/source/$file" ]]; then
			printf 'ERROR: Linter removed or replaced source with a symlink: %s\n' "$file" >&2
			return 1
		fi
		cmp --silent "$work/baseline/$file" "$work/source/$file" && continue
		if [[ ! -f "$root/$file" || "$(realpath -- "$root/$file")" != "$root/$file" ]] ||
			! cmp --silent "$work/baseline/$file" "$root/$file"; then
			printf 'ERROR: Source changed during lint; no fixes copied back: %s\n' "$file" >&2
			return 1
		fi
		changed+=("$file")
	done <"$work/files"
	for file in "${changed[@]}"; do
		# Write content only: preserve the operator's file mode and ownership.
		cat -- "$work/source/$file" >"$root/$file"
	done
}

usage() {
	printf '%s\n' 'Usage: bash scripts/lint.sh [--fix]' \
		'Lint locally with the digest-pinned Super-Linter image declared in this script.' \
		'--fix modifies supported findings, then runs a read-only check.' \
		'Resolve remaining findings manually and repeat until the check passes.'
}
main() {
	if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
		usage
		exit 0
	fi
	[[ $# == 0 || ($# == 1 && "$1" == --fix) ]] || {
		usage >&2
		exit 1
	}
	command -v docker >/dev/null || {
		printf 'ERROR: Docker is required.\n' >&2
		exit 1
	}
	local root status=0
	root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
	work=$(mktemp -d)
	trap 'rm -rf -- "$work"' EXIT
	prepare_workspace "$root" "$work"
	readonly image='ghcr.io/super-linter/super-linter:v9.0.0@sha256:7620fb6f07a1908b0642d9ddc4f49da7d9f2b9497bcafee4d3d151d1e5567c0b'
	run=(docker run --rm --cap-drop ALL --security-opt no-new-privileges
		--user "$(id -u):$(id -g)" --env HOME=/tmp --env TFLINT_PLUGIN_DIR=/tmp/tflint-plugins
		--env RUN_LOCAL=true --env ENABLE_GITHUB_ACTIONS_STEP_SUMMARY=false
		--env-file "$work/source/.github/super-linter.env"
		--env USE_FIND_ALGORITHM=true --env VALIDATE_ALL_CODEBASE=true)
	if [[ "${1:-}" == --fix ]]; then
		"${run[@]}" --mount "type=bind,source=$work/source,target=/tmp/lint" \
			--env FIX_JAVASCRIPT_ES=true --env FIX_JSON=true \
			--env FIX_MARKDOWN=true --env FIX_TERRAFORM_FMT=true \
			--env FIX_JAVASCRIPT_PRETTIER=true --env FIX_JSON_PRETTIER=true \
			--env FIX_JSONC_PRETTIER=true --env FIX_MARKDOWN_PRETTIER=true \
			--env FIX_YAML_PRETTIER=true --env FIX_SHELL_SHFMT=true "$image" || status=$?
		apply_fixes "$root" "$work"
		[[ $status == 0 ]] || return "$status"
	fi
	"${run[@]}" --mount "type=bind,source=$work/source,target=/tmp/lint,readonly" "$image"
	"${run[@]}" --mount "type=bind,source=$work/source,target=/tmp/lint,readonly" \
		--workdir /tmp/lint --entrypoint /bin/bash "$image" \
		-c 'node --test tests/lint.test.js && bash scripts/lint-helm.sh'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
