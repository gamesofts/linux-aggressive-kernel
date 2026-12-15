#!/usr/bin/env bash
set -euo pipefail

version="${1:-}"
output_file="${2:-}"
provenance_file="${3:-}"
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ && -n "$output_file" ]] \
	|| { printf 'Usage: %s KERNEL_VERSION OUTPUT_TAR_XZ [PROVENANCE_FILE]\n' "$0" >&2; exit 2; }

for command_name in curl sha256sum; do
	command -v "$command_name" >/dev/null \
		|| { printf 'fetch-verified-linux: %s is required\n' "$command_name" >&2; exit 1; }
done

kernel_major="${version%%.*}"
base_url="https://cdn.kernel.org/pub/linux/kernel/v${kernel_major}.x"
filename="linux-${version}.tar.xz"

curl --fail --silent --show-error --location --retry 3 --retry-delay 2 \
	"$base_url/$filename" --output "$output_file"

source_sha256="$(sha256sum "$output_file" | awk '{ print $1 }')"
[[ "$source_sha256" =~ ^[0-9a-f]{64}$ ]]
if [[ -n "$provenance_file" ]]; then
	{
		printf 'LINUX_SOURCE_FILENAME=%s\n' "$filename"
		printf 'LINUX_SOURCE_SHA256=%s\n' "$source_sha256"
		printf 'LINUX_SOURCE_URL=%s/%s\n' "$base_url" "$filename"
	} > "$provenance_file"
fi

printf 'Downloaded Linux %s (%s).\n' "$version" "$source_sha256"
