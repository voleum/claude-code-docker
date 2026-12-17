#!/bin/sh
# Decide whether an image has to be built and which tags it gets.
# Requires: curl, tar, and docker with buildx. For a private repository a
# docker login has to be done first.
#   IMAGE      - image name without a tag, e.g. user/claude-code
#   FORCE      - 1 or true: build even if the version tag is already published
#   VERSION    - build this version instead of the newest one, e.g. 2.1.349
#                or 2.1.349-r1
#   PLATFORMS  - defaults to linux/amd64,linux/arm64
#
# Prints the decision. In GitHub Actions it also sets the step outputs
#   build    - true or false
#   version  - apk package version to build, e.g. 2.1.330-r1
#   moving   - the shared tags this build should take, as a space-separated
#              list out of "<major>.<minor>", "<major>" and "latest". A tag
#              is listed only when no newer version exists in its line, so
#              a late build of an older version never moves a tag backwards.
set -eu

: "${IMAGE:?IMAGE is not set}"
PLATFORMS="${PLATFORMS:-linux/amd64,linux/arm64}"
FORCE="${FORCE:-}"
VERSION="${VERSION:-}"
MOVING=""

# An unset secret in the workflow leaves an image name like "/claude-code"
case "$IMAGE" in
  /* | */)
    echo "IMAGE is not a valid image name: '$IMAGE'" >&2
    exit 1
    ;;
esac

case "$VERSION" in
  "") ;;
  *[!0-9.r-]*)
    echo "VERSION does not look like a version: '$VERSION'" >&2
    exit 1
    ;;
  *)
    if ! echo "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-r[0-9]+)?$'; then
      echo "VERSION does not look like a version: '$VERSION'" >&2
      exit 1
    fi
    ;;
esac

# Report the decision and stop
finish() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "build=$1" >> "$GITHUB_OUTPUT"
    echo "version=${APK_VER:-}" >> "$GITHUB_OUTPUT"
    echo "moving=$MOVING" >> "$GITHUB_OUTPUT"
  fi
  exit 0
}

# Escape the dots of a version for use in a grep pattern
pattern() {
  echo "$1" | sed 's/\./\\./g'
}

# 1. Which version to build: the newest one in the apk "latest" channel, or
#    the requested one. It has to be there for every target platform.
APK_REPO=https://downloads.claude.ai/claude-code/apk/latest

# All claude-code versions in the apk index of one architecture, oldest first
apk_versions() {
  index=$(mktemp)
  if ! curl -fsSL --retry 3 -o "$index" "$APK_REPO/$1/APKINDEX.tar.gz"; then
    rm -f "$index"
    echo "Cannot download the apk index for $1" >&2
    return 1
  fi
  tar -xzO -f "$index" APKINDEX \
    | awk -F: '$1 == "P" { p = $2 } $1 == "V" && p == "claude-code" { print $2 }' \
    | sort -V
  rm -f "$index"
}

APK_VER=""
COMMON=""   # versions available for every platform, oldest first
for platform in $(echo "$PLATFORMS" | tr ',' ' '); do
  case "$platform" in
    linux/amd64) arch=x86_64 ;;
    linux/arm64) arch=aarch64 ;;
    *) echo "Unsupported platform: $platform" >&2; exit 1 ;;
  esac
  all=$(apk_versions "$arch")
  v=$(echo "$all" | tail -n 1)
  if ! echo "$v" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$'; then
    echo "Cannot read the claude-code version from the apk index for $arch: '$v'" >&2
    exit 1
  fi
  if [ -n "$VERSION" ]; then
    # Exact package version, or the newest revision of a plain version
    case "$VERSION" in
      *-r*) v=$(echo "$all" | grep -Fx -- "$VERSION" || true) ;;
      *) v=$(echo "$all" | grep -E "^$(pattern "$VERSION")-r[0-9]+\$" | tail -n 1 || true) ;;
    esac
    if [ -z "$v" ]; then
      echo "Version $VERSION is not in the apk index for $arch" >&2
      exit 1
    fi
    echo "Requested Claude Code version for $arch: $v"
  else
    echo "Claude Code in the latest channel for $arch: $v"
  fi
  # A release may reach the architectures at different times. Building now
  # would fail for the one that lags behind, so wait for the next run.
  if [ -n "$APK_VER" ] && [ "$v" != "$APK_VER" ]; then
    if [ -n "$VERSION" ] || [ "$FORCE" = "1" ] || [ "$FORCE" = "true" ]; then
      echo "Package versions differ between architectures, this build is not possible now" >&2
      exit 1
    fi
    echo "Package versions differ between architectures, waiting for the next run"
    finish false
  fi
  APK_VER=$v
  if [ -z "$COMMON" ]; then
    COMMON=$all
  else
    list=$(mktemp)
    echo "$all" > "$list"
    COMMON=$(echo "$COMMON" | grep -Fx -f "$list" || true)
    rm -f "$list"
  fi
done

# 2. Which shared tags follow this build: only those whose line has nothing
#    newer than this version.
VER=${APK_VER%-r*}     # 2.1.330
MINOR=${VER%.*}        # 2.1
MAJOR=${VER%%.*}       # 2
newest_minor=$(echo "$COMMON" | grep -E "^$(pattern "$MINOR")\\." | tail -n 1 || true)
newest_major=$(echo "$COMMON" | grep -E "^$MAJOR\\." | tail -n 1 || true)
newest=$(echo "$COMMON" | tail -n 1)
[ "$newest_minor" = "$APK_VER" ] && MOVING="$MINOR"
[ "$newest_major" = "$APK_VER" ] && MOVING="$MOVING $MAJOR"
[ "$newest" = "$APK_VER" ] && MOVING="$MOVING latest"
MOVING=$(echo $MOVING)   # trim
echo "Shared tags for $APK_VER: ${MOVING:-none}"

# 3. Already published? Check the tag with the full apk version, so a
#    repackaged release (-r2) is rebuilt too. The -full variant is pushed
#    last, so a build that failed halfway is retried on the next run.
if [ "$FORCE" = "1" ] || [ "$FORCE" = "true" ]; then
  echo "Forced rebuild of $APK_VER"
  finish true
fi

# The lookup goes through docker, so it uses the current login and works
# for public and private repositories alike.
if out=$(docker buildx imagetools inspect "$IMAGE:$APK_VER-full" 2>&1); then
  echo "$IMAGE:$APK_VER-full already exists, nothing to build"
  finish false
fi

# Only a plain "not found" means the tag is missing. Anything else (no
# access, registry or network trouble) must not trigger a rebuild.
case "$out" in
  *": not found"*)
    echo "$IMAGE:$APK_VER-full is not published yet, build needed"
    finish true
    ;;
  *)
    echo "Cannot check $IMAGE:$APK_VER-full in the registry:" >&2
    echo "$out" >&2
    exit 1
    ;;
esac
