#
# NOTE: THIS DOCKERFILE IS GENERATED VIA "apply-templates.sh"
#
# PLEASE DO NOT EDIT IT DIRECTLY.
#

FROM node:26-trixie-slim

# grab gosu for easy step-down from root
# https://github.com/tianon/gosu/releases
ENV GOSU_VERSION=1.19
RUN set -eux; \
	savedAptMark="$(apt-mark showmanual)"; \
	apt-get update; \
# unlike the Alpine image, "node:*-slim" ships neither wget nor ca-certificates
	apt-get install -y --no-install-recommends ca-certificates gnupg wget; \
	\
	dpkgArch="$(dpkg --print-architecture | awk -F- '{ print $NF }')"; \
	wget -O /usr/local/bin/gosu "https://github.com/tianon/gosu/releases/download/$GOSU_VERSION/gosu-$dpkgArch"; \
	wget -O /usr/local/bin/gosu.asc "https://github.com/tianon/gosu/releases/download/$GOSU_VERSION/gosu-$dpkgArch.asc"; \
	\
# verify the signature
	export GNUPGHOME="$(mktemp -d)"; \
	gpg --batch --keyserver hkps://keys.openpgp.org --recv-keys B42F6819007F00F88E364FD4036A9C25BF357DD4; \
	gpg --batch --verify /usr/local/bin/gosu.asc /usr/local/bin/gosu; \
	gpgconf --kill all; \
	rm -rf "$GNUPGHOME" /usr/local/bin/gosu.asc; \
	\
	apt-mark auto '.*' > /dev/null; \
	[ -z "$savedAptMark" ] || apt-mark manual $savedAptMark > /dev/null; \
# node's image ships no CA bundle of its own, and the purge below would take the one installed
# above with it; Node has a bundled store, but anything shelling out needs the system one
	apt-mark manual ca-certificates > /dev/null; \
	apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false; \
	apt-get dist-clean; \
	\
	chmod +x /usr/local/bin/gosu; \
	gosu --version; \
	gosu nobody true

# the node image claims uid/gid 1000; hand it to Ghost instead, keeping the uid the CLI-based image
# ran as so existing bind mounts still work. "deluser" exists on both bases, so this needs neither
# usermod/groupmod (absent on Alpine) nor a home dir -- the build below creates it.
RUN set -eux; \
	deluser node; \
	rm -rf /home/node; \
	groupadd --gid 1000 ghost; \
	useradd --uid 1000 --gid 1000 --home-dir /home/ghost --no-create-home --shell /bin/bash ghost

ENV GHOST_INSTALL=/home/ghost
ENV GHOST_CONTENT=/home/ghost/content

ENV GHOST_VERSION=6.81.0

# resolved by "versions.sh" so a build cannot pick up different source than the one reviewed
ENV GHOST_SOURCE=https://github.com/TryGhost/Ghost/archive/refs/tags/v6.81.0.tar.gz
ENV GHOST_SOURCE_SHA256=ad91bd9230397dae4d9f93501fbb88c2a8bd48165ef46fcaf8588179300da9e1

# the source archive has no submodules, so the bundled theme is fetched separately, at the commit
# the Ghost tag points its submodule at. Casper is deliberately left out: it is dropped in Ghost 7.0,
# and Ghost's default theme is Source
ENV GHOST_THEME_SOURCE_VERSION=1.7.7
ENV GHOST_THEME_SOURCE=https://github.com/TryGhost/Source/archive/refs/tags/v1.7.7.tar.gz
ENV GHOST_THEME_SOURCE_SHA256=cac7a6b0406a73bf62333d53a4955eed88f7ec9713abffd62a974435bd815056

# Ghost is built from source in this one layer, and everything that only the build needs (the
# workspace with its dev dependencies, pnpm and its store, corepack, caches) is removed before the
# layer ends, so the image carries only the deployed tree
RUN set -eux; \
	savedAptMark="$(apt-mark showmanual)"; \
	apt-get update; \
	apt-get install -y --no-install-recommends ca-certificates wget; \
	\
# every download, cache and store the build touches lives under here, and goes at the end
# (HOME and TMPDIR included: Nx keeps its cache under ~/.nx)
	preBuild="$(find /root /tmp -mindepth 1 | sort)"; \
	buildTmp="$(mktemp -d)"; \
	mkdir "$buildTmp/home" "$buildTmp/tmp"; \
	export HOME="$buildTmp/home" TMPDIR="$buildTmp/tmp" XDG_CACHE_HOME="$buildTmp/cache" XDG_DATA_HOME="$buildTmp/data" npm_config_cache="$buildTmp/npm"; \
	\
# corepack goes into the scratch dir too, with its shims, so nothing outside it is touched.
# Ghost pins its pnpm by hash in "packageManager", so corepack fetches exactly that one
# (this Node no longer bundles corepack)
	npm install --global --prefix "$buildTmp/corepack" corepack@0.36.0; \
	export PATH="$buildTmp/corepack/bin:$PATH"; \
	corepack enable --install-directory "$buildTmp/corepack/bin"; \
	\
# a fixed path rather than one under the scratch dir: pnpm names the workspace packages it copies
# into node_modules after their source path, and "pnpm deploy" writes that path into package.json,
# so a random one would make every build's tree differ
	src=/usr/src/ghost; \
	mkdir -p "$src"; \
	cd "$src"; \
	wget -O ghost.tar.gz "$GHOST_SOURCE"; \
	echo "$GHOST_SOURCE_SHA256  ghost.tar.gz" | sha256sum -c -; \
	tar --extract --gzip --file ghost.tar.gz --strip-components=1; \
	rm ghost.tar.gz; \
	[ "$(node -p 'require("./ghost/package.json").version')" = "$GHOST_VERSION" ]; \
	\
	themeDir='ghost/content/themes/source'; \
	mkdir -p "$themeDir"; \
	wget -O source.tar.gz "$GHOST_THEME_SOURCE"; \
	echo "$GHOST_THEME_SOURCE_SHA256  source.tar.gz" | sha256sum -c -; \
	tar --extract --gzip --file source.tar.gz --strip-components=1 --directory "$themeDir"; \
	rm source.tar.gz; \
	[ "$(node -p 'require(process.argv[1]).version' "./$themeDir/package.json")" = "$GHOST_THEME_SOURCE_VERSION" ]; \
	\
# node_modules must live in the tree that gets deployed, not link into a pnpm store outside it.
# CI: non-interactive pnpm and nx. NX_NO_CLOUD: Ghost's nx.json names an Nx Cloud workspace, and
# this build must come from the source above alone, not from build outputs a remote cache hands back
	export pnpm_config_enable_global_virtual_store=false CI=true NX_NO_CLOUD=true NX_DAEMON=false NX_TUI=false HUSKY=0; \
	\
# the whole workspace, dev dependencies included: tsc, vite, nx etc. are needed to build. Scripts
# run only for the dependencies "allowBuilds" in pnpm-workspace.yaml permits. --no-runtime skips
# downloading the "devEngines.runtime" Node from nodejs.org; this image's Node builds it
	pnpm install --frozen-lockfile --no-runtime; \
	\
# the same steps as Ghost's own Dockerfile.production: the server's workspace dependency closure
# (kg-*, adapters, ...), the server itself, then Admin and its embed renderer, which Admin's build
# assembles into ghost/core/built
	pnpm --filter-prod 'ghost^...' --recursive run build; \
	pnpm --filter ghost run build:tsc; \
	pnpm --filter ghost run build:assets; \
	GHOST_BUILD_VERSION="$GHOST_VERSION" pnpm nx run @tryghost/admin:build; \
	[ -f ghost/core/built/admin/index.html ]; \
	[ -d ghost/core/built/embed-renderer ]; \
	\
# a self-contained app dir: ghost's "files" set plus a production-only node_modules. Workspace
# packages are copied in rather than linked, since links would point back into the workspace
	pnpm --filter ghost --config.inject-workspace-packages=true deploy --prod "$GHOST_INSTALL"; \
	\
	cd /; \
	rm -rf "$src" "$buildTmp"; \
	\
	cd "$GHOST_INSTALL"; \
# Ghost's own pruner, as used by its production image: drops dependency TypeScript, sourcemaps,
# READMEs and vendored C/C++ (keeping licences and prebuilt .node)
	node scripts/prune.mts "$GHOST_INSTALL" --profile=image; \
	\
# make a config.json symlink for NODE_ENV=development (config.production.json is copied in below)
	ln -s config.production.json config.development.json; \
	\
# need to save initial content for pre-seeding empty volumes
	mv content content.orig; \
	mkdir content; \
	[ -f content.orig/themes/source/package.json ]; \
	\
# in this same layer a recursive chown costs nothing; in a later one it would copy the whole tree
	chown -R ghost:ghost "$GHOST_INSTALL"; \
	\
	apt-mark auto '.*' > /dev/null; \
	[ -z "$savedAptMark" ] || apt-mark manual $savedAptMark > /dev/null; \
	apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false; \
	apt-get dist-clean; \
	\
# anything the build wrote outside the scratch dir would ship in this layer. Nx (/tmp/.nx) and
# pnpm (/tmp/pnpm-*-locks-*) use /tmp whatever TMPDIR says, so clear what is new there, and fail on
# anything else
	unset HOME TMPDIR; \
	newTmp="$(find /tmp -mindepth 1 -maxdepth 1 | grep -vxF "$preBuild" || :)"; \
	[ -z "$newTmp" ] || rm -rf $newTmp; \
	leftovers="$(find /root /tmp -mindepth 1 | grep -vxF "$preBuild" || :)"; \
	if [ -n "$leftovers" ]; then echo >&2 "error: the build left files behind:"; echo >&2 "$leftovers"; exit 1; fi; \
	\
# test that the optional dependencies are installed and loadable (Ghost 7.0 drops SQLite support,
# and with it better-sqlite3: drop it from this check then)
	node --version; \
	gosu ghost node -e 'require("better-sqlite3"); if (!require("@tryghost/image-transform").canTransformFiles()) throw new Error("sharp not installed");'

# set only now: an install under NODE_ENV=production would skip the dev dependencies the build needs
ENV NODE_ENV=production

# Ghost-CLI used to generate this. Everything in it is overridable via Ghost's "__" env vars, and
# "process" is deliberately absent -- it only ever told Ghost-CLI which process manager to use
COPY --chown=ghost:ghost config.production.json $GHOST_INSTALL/

RUN set -eux; \
# a mount point, so it stays writable whatever uid ends up owning what gets mounted over it
	chmod 1777 "$GHOST_CONTENT"; \
	cd "$GHOST_INSTALL"; \
	[ "$(node -p 'require("./package.json").version')" = "$GHOST_VERSION" ]; \
	node -e 'JSON.parse(require("fs").readFileSync("config.production.json"))'; \
	[ "$(readlink -f config.development.json)" = "$GHOST_INSTALL/config.production.json" ]

WORKDIR $GHOST_INSTALL
VOLUME $GHOST_CONTENT

COPY docker-entrypoint.sh /usr/local/bin/
ENTRYPOINT ["docker-entrypoint.sh"]

EXPOSE 2368
CMD ["node", "index.js"]
