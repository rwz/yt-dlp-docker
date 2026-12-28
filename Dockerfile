# syntax=docker/dockerfile:1

# ---- builder ----
# Base pinned by digest, bumped by Dependabot (docker ecosystem). Keep both FROM
# lines on the same debian:trixie-slim digest — Dependabot updates them together.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS builder
ARG YTDLP_REQ="yt-dlp[default,curl-cffi]"
ARG YTDLP_PRE="--pre"
RUN apt-get update && apt-get install -y --no-install-recommends \
      python3 python3-venv ca-certificates curl unzip \
    && rm -rf /var/lib/apt/lists/*
RUN python3 -m venv /opt/venv
ENV PATH=/opt/venv/bin:$PATH

# Deno is pinned by hand because Dependabot does not track raw release downloads.
# The weekly deno-update workflow watches for new releases and opens the bump PR
# for you; to do it manually, change DENO_VERSION and BOTH DSUM checksums together
# from https://github.com/denoland/deno/releases. Each DSUM is the sha256 of that
# arch's .zip, published alongside it as a .sha256sum asset.
#
# Keep the two case arms on one line each in this exact shape — deno-update.yml
# rewrites them by regex and fails loudly if the formatting drifts.
ARG DENO_VERSION=v2.9.10
ARG TARGETARCH
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) DA=x86_64;  DSUM=8ce63c0f2940d01c56d01c24669876398f2308ace98791f0648e882e09cb2b63 ;; \
      arm64) DA=aarch64; DSUM=1bd35139f9c0834e9b79d251584109cbe645954262f6378de313dae527d98e2c ;; \
      *) echo "unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fL "https://github.com/denoland/deno/releases/download/${DENO_VERSION}/deno-${DA}-unknown-linux-gnu.zip" -o /tmp/deno.zip; \
    echo "${DSUM}  /tmp/deno.zip" | sha256sum -c -; \
    unzip -j /tmp/deno.zip deno -d /usr/local/bin; \
    chmod +x /usr/local/bin/deno; \
    rm /tmp/deno.zip

# YTDLP_PRE selects the channel: "--pre" (default) = nightly, "" = stable.
# (Named YTDLP_PRE, not PIP_PRE, so it can't collide with pip's PIP_* config env vars.)
#
# Install into a plain --target tree, then split it: yt-dlp + yt-dlp-ejs (which change
# every nightly) go to /opt/ytdlp; the heavy, slow-moving deps (curl-cffi, pycryptodomex,
# …) stay in /opt/deps. The runtime stage COPYs them as two layers so a nightly bump only
# re-ships the small /opt/ytdlp layer. --no-compile ships no build-time .pyc, whose embedded
# source mtimes would otherwise make the layers non-reproducible (defeating the split).
#
# CACHE_EPOCH: same daily value and reason as the runtime apt layer — nothing else in this
# layer's cache key changes day to day, so without it cache-from (type=gha) replays a frozen
# pip resolution and yt-dlp and its deps never update. Keep this last in the stage: an ARG
# busts the cache of every RUN after it, and this is the only one that needs a daily re-run.
ARG CACHE_EPOCH=0
RUN echo "pip-epoch: ${CACHE_EPOCH}" \
 && pip install --no-cache-dir --no-compile ${YTDLP_PRE} --only-binary=:all: \
      --target /opt/deps ${YTDLP_REQ} \
 && mkdir -p /opt/ytdlp \
 && mv /opt/deps/yt_dlp /opt/deps/yt_dlp-*.dist-info \
       /opt/deps/yt_dlp_ejs /opt/deps/yt_dlp_ejs-*.dist-info /opt/ytdlp/

# ---- runtime ----
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
LABEL dev.rwz.yt-dlp-docker=true \
      org.opencontainers.image.source=https://github.com/rwz/yt-dlp-docker \
      org.opencontainers.image.description="Transparent, always-latest yt-dlp CLI in Docker" \
      org.opencontainers.image.licenses=Unlicense
# CACHE_EPOCH is a daily-rotating value passed by CI (the UTC date). It only appears in
# this layer's cache key — changing it forces the apt-get upgrade/install below to
# actually re-run against the live Debian mirror instead of restoring a frozen cached
# layer. Without it, cache-from (type=gha) pins this layer to whatever package versions
# were current when it last executed, so security patches are never pulled and the Trivy
# gate goes red the day Debian publishes a fix. Reproducibility is preserved: identical
# packages still produce a byte-identical layer (the echo goes to the build log, not the
# image), so the pushed digest — and what clients re-download — changes only when a
# package actually changes.
ARG CACHE_EPOCH=0
# Also drop apt/dpkg logs, the ldconfig aux-cache and the fontconfig cache (not just apt
# lists): they embed build-time timestamps as file *content*, which the reproducible-build
# timestamp rewrite can't normalize — leaving them re-churns this layer's digest every
# rebuild. fontconfig is the expensive one: its ~21KB of *.cache-9 files bake in the font
# directories' mtimes, so this layer re-shipped all ~179MB to every client on *every*
# nightly — not just when a package changed — while 5846 of its 5850 files stayed
# byte-identical. That silently defeated the whole layer split. Dropping it costs nothing:
# fontconfig rebuilds the cache on demand (in $HOME/.cache when / is read-only), and
# ffmpeg's subtitle burn-in and drawtext still work. test/layer_stability.sh guards this.
#
# apt-get upgrade pulls Debian security patches for packages already baked into the
# digest-pinned base and their transitive deps (e.g. libssh2, in via aria2). The pin
# freezes the base layer, so without this an installed-but-vulnerable package never
# gets the fix and the Trivy gate (ignore-unfixed) goes red the day Debian publishes
# one. Still reproducible — the layer just legitimately re-ships when a pkg changes.
RUN echo "apt-epoch: ${CACHE_EPOCH}" \
    && apt-get update && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
      python3 ffmpeg aria2 atomicparsley ca-certificates tini \
    && rm -rf /var/lib/apt/lists/* /var/log/* /var/cache/ldconfig/aux-cache \
              /var/cache/fontconfig
# Deps first (heavy, slow-moving) then yt-dlp (thin, changes nightly), as two layers, so
# the big deps layer keeps its digest across nightlies and only the small one re-downloads.
COPY --from=builder /opt/deps /opt/deps
COPY --from=builder /opt/ytdlp /opt/ytdlp
COPY --from=builder /usr/local/bin/deno /usr/local/bin/deno
# pip --target writes no console script, so provide a trivial one. yt-dlp goes first on
# PYTHONPATH so the thin layer shadows the deps tree; python3 is the base image's (same
# debian digest as the builder → matching ABI for the compiled deps). DONTWRITEBYTECODE
# keeps --rm runs from littering the trees with throwaway .pyc.
# HOME=/tmp is a writable default for a bare `docker run`; the wrapper overrides it
# to a mounted dir so yt-dlp's cache (notably the yt-dlp-ejs JS solver) persists at
# $HOME/.cache/yt-dlp across runs instead of being thrown away with --rm.
ENV PYTHONPATH=/opt/ytdlp:/opt/deps \
    PYTHONDONTWRITEBYTECODE=1 \
    HOME=/tmp
RUN printf '#!/usr/bin/env python3\nimport sys\nfrom yt_dlp import main\nsys.exit(main())\n' \
      > /usr/local/bin/yt-dlp \
 && chmod +x /usr/local/bin/yt-dlp
RUN yt-dlp --version > /IMAGE_VERSION \
    && python3 -c 'import curl_cffi, Cryptodome' \
    && deno --version
ENTRYPOINT ["tini", "-g", "--", "yt-dlp"]
