#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "$(readlink -f "$BASH_SOURCE")")"

retryAttempts=6

# the ghost-version-publish dispatch fires as soon as the tag lands upstream, which is seconds
# before raw.githubusercontent.com serves that tag and before the GitHub release (and its
# assets) are published; retry these fetches instead of failing the whole update run on the race
#
# $1: url
# $2: optional jq filter that must produce output before the response counts as ready -- a
#     release goes live seconds before its assets finish uploading, so HTTP 200 is not on its
#     own proof that what we came for is in the body
fetch() {
	local url="$1" filter="${2-}" attempt body reason
	for (( attempt = 1; attempt <= retryAttempts; attempt++ )); do
		# capture per attempt so a partial body from a failed one is never emitted
		# without a deadline a stalled connection would hang here instead of retrying
		if ! body="$(curl -fsSL --connect-timeout 10 --max-time 120 "$url")"; then
			reason='request failed'
		elif [ -n "$filter" ] && [ -z "$(jq --raw-output "$filter" <<<"$body")" ]; then
			reason='response is missing what we need'
		else
			printf '%s\n' "$body"
			return 0
		fi
		echo >&2 "warning: $url: $reason (attempt $attempt/$retryAttempts)"
		if [ "$attempt" -lt "$retryAttempts" ]; then
			sleep "${attempt}0"
		fi
	done
	return 1
}

# sha256 of what a URL serves, with the same retries as fetch; archives are pinned by the hash of
# the bytes downloaded here, which the Dockerfile then checks
fetchSha256() {
	local url="$1" attempt sum
	for (( attempt = 1; attempt <= retryAttempts; attempt++ )); do
		# pipefail turns a failed or truncated download into a failure here, not a hash of nothing
		if sum="$(curl -fsSL --connect-timeout 10 --max-time 600 "$url" | sha256sum)"; then
			printf '%s\n' "${sum%% *}"
			return 0
		fi
		echo >&2 "warning: $url: request failed (attempt $attempt/$retryAttempts)"
		if [ "$attempt" -lt "$retryAttempts" ]; then
			sleep "${attempt}0"
		fi
	done
	return 1
}

versions=( "$@" )
if [ ${#versions[@]} -eq 0 ]; then
	versions=( */ )
	json='{}'
else
	json="$(< versions.json)"
fi
versions=( "${versions[@]%/}" )

allVersions="$(
	git ls-remote --tags https://github.com/TryGhost/Ghost.git \
		| sed -rne 's!^.*\trefs/tags/v?|\^\{\}$!!g; /^[0-9][.][0-9]+/p' \
		| sort -ruV
)"

cliTags="$(git ls-remote --tags https://github.com/TryGhost/Ghost-CLI.git)"

cliVersion="$(
	echo "$cliTags" \
		| sed -rne 's!^.*\trefs/tags/v?|\^\{\}$!!g; /^[0-9][.][0-9]+/p' \
		| grep -vE -- '-(alpha|beta|rc)' \
		| sort -ruV \
		| head -n1
)"

# the Dockerfile clones Ghost-CLI by commit hash so that git's own object verification pins
# the source; prefer the peeled hash since these are annotated tags
cliSha="$(
	awk -v tag="refs/tags/v$cliVersion" '
		$2 == tag "^{}" { peeled = $1 }
		$2 == tag { direct = $1 }
		END { print (peeled != "" ? peeled : direct) }
	' <<<"$cliTags"
)"
if [ -z "$cliSha" ]; then
	echo >&2 "error: cannot determine commit for Ghost-CLI 'v$cliVersion'"
	exit 1
fi

# pnpm 12 is a Rust binary and publishes no 32-bit ARM target, and unlike every pnpm before it
# there is no JavaScript implementation to fall back to -- the npm package is a downloader that
# fetches "@pnpm/exe.<platform>-<arch>". So corepack cannot produce the version "packageManager"
# pins when building for arm32v7. pnpm 11 is the last JavaScript implementation, is still released
# alongside 12 ("latest-11"), and reads the same lockfile format, so that architecture builds with
# it instead. Pinned here so it is refreshed by the update workflow like every other version.
# Only the Ghost-CLI image needs it: "-next" does not build arm32v7 at all (see below).
pnpmFallbackVersion="$(
	fetch 'https://registry.npmjs.org/pnpm' '."dist-tags"."latest-11" // empty' \
		| jq --raw-output '."dist-tags"."latest-11"'
)"

# Node 25 stopped bundling corepack, so images on it install corepack from npm before "corepack
# enable" (as Ghost's own Dockerfile.production does). Pinned here so it is refreshed by the update
# workflow like every other version. Looked up lazily, and at most once, so that updating a version
# still on a Node that bundles corepack does not depend on this request.
corepackVersion=
needCorepackVersion() {
	if [ -z "$corepackVersion" ]; then
		corepackVersion="$(
			fetch 'https://registry.npmjs.org/corepack' '."dist-tags".latest // empty' \
				| jq --raw-output '."dist-tags".latest'
		)"
	fi
}

for version in "${versions[@]}"; do
	rcVersion="${version%-rc}"
	rcGrepV='-v'
	if [ "$rcVersion" != "$version" ]; then
		rcGrepV=
	fi
	rcGrepV+=' -E'
	rcGrepExpr='alpha|beta|rc'

	# "-next" previews the Ghost 7.0 image structure (no Ghost-CLI, install at /home/ghost) but
	# tracks the same stable upstream releases as its plain major, so it is stripped after the
	# prerelease decision above rather than before it
	nextVersion="${rcVersion%-next}"
	isNext=
	if [ "$nextVersion" != "$rcVersion" ]; then
		isNext=1
	fi
	rcVersion="$nextVersion"

	export version

	# https://docs.ghost.org/faq/node-versions
	# https://github.com/nodejs/Release (looking for "LTS")
	case "$rcVersion" in
		6)
			# "-next" previews the Ghost 7.0 image, so it tracks the Node version Ghost's own
			# Dockerfile.production builds on rather than the oldest one Ghost 6 supports
			if [ -n "$isNext" ]; then
				nodeVersion='26'
			else
				nodeVersion='22'
			fi
			;;
		*)
			echo >&2 "error: unknown node version for '$version'"
			exit 1
			;;
	esac

	fullVersion="$(
		echo "$allVersions" \
			| grep -E "^${rcVersion}([.-]|$)" \
			| grep $rcGrepV -- "$rcGrepExpr" \
			| head -1
	)"
	if [ -z "$fullVersion" ]; then
		echo >&2 "error: cannot determine full version for '$version'"
		exit 1
	fi

	# Debian suite(s) to build, newest first; "-next" previews the Ghost 7.0 image and has already
	# moved to trixie (matching the upstream Ghost Dockerfile), while the plain major stays on
	# bookworm so the existing "ghost:6"/"ghost:latest" base does not change underneath users
	if [ -n "$isNext" ]; then
		debianSuites='[ "trixie" ]'
	else
		debianSuites='[ "bookworm" ]'
	fi

	# get a list of architectures supported by the sharp module's prebuilt libraries
	# we cannot build it on other arches since the dep, libvips, is usually too old in Debian and Alpine
	doc="$(fetch "https://raw.githubusercontent.com/TryGhost/Ghost/refs/tags/v$fullVersion/pnpm-lock.yaml" \
		| jq --compact-output --raw-input --null-input --argjson debianSuites "$debianSuites" '
			reduce (
				inputs
				| capture("^ *'"'"'@img/sharp-(?<dist>linux[a-z]*)-(?<arch>[a-z0-9]+)@[0-9.]+'"'"':")
			) as $item ({
				# this controls the variant ordering
				linux: [], # non-Alpine first
				linuxmusl: [], # Alpine second
			}; .[$item.dist] += [ $item.arch ])
			| map_values(unique)
			| with_entries(
				select(.value | length > 0)
				| .key = {
					# each of these should be a single distro version unless something *really* exceptional happens
					# if there is more than one, they should be in descending order
					linux: $debianSuites,
					linuxmusl: [ "alpine3.24" ],
				}[.key][]
				| .value = {
					arches: (
						.value | map({
							x64: "amd64",
							arm64: "arm64v8",
							arm: "arm32v7",
							# no s390x: sharp ships a prebuilt for it, but the node:22 images publish none to build on
						}[.] // empty) # TODO maybe warn/error on unexpected values?
						| sort
					)
				}
			)
		'
	)"

	# the "-next" image builds Ghost from the source archive of the GitHub tag instead of installing
	# it via Ghost-CLI, so pin the exact archives and their hashes rather than re-resolving at build
	# time
	if [ -n "$isNext" ]; then
		ghostSourceUrl="https://github.com/TryGhost/Ghost/archive/refs/tags/v$fullVersion.tar.gz"
		ghostSourceSha256="$(fetchSha256 "$ghostSourceUrl")"

		# a source archive has no submodules, so the bundled theme is resolved separately: find
		# where Ghost keeps the Source submodule at this tag, and the commit it points at. Casper is
		# not carried over: it is dropped in Ghost 7.0, and Source is Ghost's default theme
		themePath="$(
			fetch "https://raw.githubusercontent.com/TryGhost/Ghost/refs/tags/v$fullVersion/.gitmodules" \
				| awk -F ' *= *' '
					function flush() { if (url ~ /\/Source(\.git)?$/) print path; path = url = "" }
					/^\[/ { flush(); next }
					{ sub(/^[ \t]+/, "", $1) }
					$1 == "path" { path = $2 }
					$1 == "url" { url = $2 }
					END { flush() }
				'
		)"
		if [ -z "$themePath" ] || [ "$(wc -l <<<"$themePath")" -ne 1 ]; then
			echo >&2 "error: cannot find exactly one Source theme submodule in Ghost 'v$fullVersion' .gitmodules"
			exit 1
		fi
		themeSha="$(
			fetch "https://api.github.com/repos/TryGhost/Ghost/contents/$themePath?ref=v$fullVersion" \
				'select(.type == "submodule") | .sha // empty' \
				| jq --raw-output '.sha'
		)"

		# prefer the release tag at that commit (peeled, since these are annotated tags), so the
		# archive is a tagged release of the theme; fall back to the bare commit otherwise
		themeTag="$(
			git ls-remote --tags https://github.com/TryGhost/Source.git \
				| awk -v sha="$themeSha" '
					$1 == sha { tag = $2; sub(/^refs\/tags\//, "", tag); sub(/\^\{\}$/, "", tag); print tag }
				' \
				| grep -E '^v?[0-9]+[.][0-9]+[.][0-9]+$' \
				| sort -uV \
				| tail -n1 \
				|| :
		)"
		if [ -n "$themeTag" ]; then
			themeRef="refs/tags/$themeTag"
		else
			echo >&2 "warning: Source theme commit '$themeSha' (from Ghost 'v$fullVersion') has no release tag; pinning the commit"
			themeRef="$themeSha"
		fi
		themeVersion="$(
			fetch "https://raw.githubusercontent.com/TryGhost/Source/$themeSha/package.json" '.version // empty' \
				| jq --raw-output '.version'
		)"
		themeUrl="https://github.com/TryGhost/Source/archive/$themeRef.tar.gz"
		themeSha256="$(fetchSha256 "$themeUrl")"

		sourceJson="$(jq --null-input --compact-output \
			--arg url "$ghostSourceUrl" \
			--arg sha256 "$ghostSourceSha256" \
			--arg themeVersion "$themeVersion" \
			--arg themePath "$themePath" \
			--arg themeUrl "$themeUrl" \
			--arg themeSha256 "$themeSha256" \
			'{
				source: { url: $url, sha256: $sha256 },
				themes: {
					source: { version: $themeVersion, path: $themePath, url: $themeUrl, sha256: $themeSha256 }
				}
			}')"
	else
		sourceJson="$(jq --null-input --compact-output \
			--arg version "$cliVersion" \
			--arg sha "$cliSha" \
			'{ cli: { version: $version, sha: $sha } }')"
	fi

	if [ "$nodeVersion" -ge 25 ]; then
		needCorepackVersion
	fi

	export fullVersion nodeVersion pnpmFallbackVersion corepackVersion isNext
	json="$(jq <<<"$json" --compact-output --argjson doc "$doc" --argjson source "$sourceJson" '
		env.nodeVersion as $nodeVersion
		| .[env.version] = (
			{ version: env.fullVersion }
			+ $source
			+ { node: { version: $nodeVersion } }
			+ (if ($nodeVersion | tonumber) >= 25 then { corepack: { version: env.corepackVersion } } else {} end)
			+ (if env.isNext == "" then { pnpm: { fallbackVersion: env.pnpmFallbackVersion } } else {} end)
			+ {
				variants: (
					$doc
					| with_entries(
						# "-next" previews the Ghost 7.0 image, which drops arm32v7: pnpm 12 has no 32-bit ARM
						# build, and carrying the pnpm 11 fallback into a new image is not worth it
						if env.isNext != "" then .value.arches -= [ "arm32v7" ] else . end

						# add image FROM for Dockerfile template and parent arch lookup in generate-stackbrew-library.sh
						# e.g. "node:22-alpine3.24" or "node:22-trixie-slim"
						| .value.from = "node:\($nodeVersion)-\(.key)\(
							if .key | startswith("alpine") then "" else "-slim" end
						)"
					)
				),
			}
		)
	')"
done

jq <<<"$json" '
	to_entries

	# sort by version number, descending
	| sort_by([
		(.value.version | split("[.-]"; "") | map(tonumber? // .)),

		# a pseudo-major ("6-next") tracks the same upstream release as its plain major, so the
		# version alone ties; break it explicitly instead of inheriting whatever order
		# versions.json already happened to have (sorted ascending here, so the plain major needs
		# the higher value to land first once this is reversed)
		(if .key | test("-(rc|next)$") then 0 else 1 end)
	])
	| reverse

	| from_entries
' > versions.json
