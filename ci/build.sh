#!/bin/sh
# Build both image variants and push all tags.
# Requires: docker with buildx and a completed docker login.
#   IMAGE      - image name without a tag, e.g. user/claude-code
#   APK_VER    - apk package version to build, e.g. 2.1.330-r1 (see check.sh)
#   MOVING_TAGS - shared tags this build takes, a space-separated list out
#                of "<major>.<minor>", "<major>" and "latest" (see check.sh).
#                Empty: only the tags of this version. Unset: all three.
#   PLATFORMS  - defaults to linux/amd64,linux/arm64
set -eu

: "${IMAGE:?IMAGE is not set}"
: "${APK_VER:?APK_VER is not set}"
PLATFORMS="${PLATFORMS:-linux/amd64,linux/arm64}"

# Only digits, dots, "-" and "r" (no whitespace or newlines), in the apk shape
case "$APK_VER" in
  *[!0-9.r-]*) valid=false ;;
  *) valid=true ;;
esac
if [ "$valid" != true ] || ! echo "$APK_VER" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$'; then
  echo "APK_VER does not look like an apk version: '$APK_VER'" >&2
  exit 1
fi

VER=${APK_VER%-r*}     # 2.1.330
MINOR=${VER%.*}        # 2.1
MAJOR=${VER%%.*}       # 2

# Multi-arch builder. The runner is amd64, so only arm64 needs an emulator.
docker run --privileged --rm tonistiigi/binfmt --install arm64 >/dev/null
docker buildx create --name ci-builder --use >/dev/null 2>&1 \
  || docker buildx use ci-builder

build() {
  target=$1
  shift
  tags=""
  for t in "$@"; do
    tags="$tags -t $IMAGE:$t"
  done
  # shellcheck disable=SC2086
  docker buildx build --pull \
    --platform "$PLATFORMS" \
    --target "$target" \
    --build-arg "CLAUDE_CODE_VERSION=$APK_VER" \
    $tags --push .
}

# Shared tags: "latest" is called "full" in the full variant, the others
# get the -full suffix.
MOVING_TAGS="${MOVING_TAGS-$MINOR $MAJOR latest}"
base_tags="$APK_VER $VER"
full_tags="$APK_VER-full $VER-full"
for t in $MOVING_TAGS; do
  if [ "$t" = "latest" ]; then
    base_tags="$base_tags latest"
    full_tags="$full_tags full"
  elif [ "$t" = "$MINOR" ] || [ "$t" = "$MAJOR" ]; then
    base_tags="$base_tags $t"
    full_tags="$full_tags $t-full"
  else
    echo "MOVING_TAGS has a tag that does not belong to $VER: '$t'" >&2
    exit 1
  fi
done

# The -full variant goes last: check.sh treats its tag as "published"
# shellcheck disable=SC2086
build base $base_tags
# shellcheck disable=SC2086
build full $full_tags

echo "Published: $IMAGE:$APK_VER and $IMAGE:$APK_VER-full"
