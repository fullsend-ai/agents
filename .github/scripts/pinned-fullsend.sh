#!/usr/bin/env bash
# pinned-fullsend.sh — Resolve and install the fullsend CLI that go.mod pins.
#
# Usage:
#   pinned-fullsend.sh resolve [GO_MOD]
#     Prints version=<pin> and sha=<commit> lines for $GITHUB_OUTPUT. The pin
#     is read with Go tooling, so a standalone require directive and a
#     grouped require block both resolve. sha is set only for a
#     pseudo-version (a pin to an untagged commit), resolved through the
#     GitHub API, and is empty for a release tag.
#   pinned-fullsend.sh install VERSION [SOURCE_DIR]
#     Installs the CLI into ${RUNNER_TEMP}/fullsend and adds that directory
#     to $GITHUB_PATH. A release tag downloads the release asset and checks
#     it against checksums.txt. A pseudo-version has no release, so the CLI
#     is built from SOURCE_DIR, a checkout of the pinned commit (#2353).
#
# Used by the harness lint in lint.yml and release.yml.

set -euo pipefail

MODULE="github.com/fullsend-ai/fullsend"
REPO="fullsend-ai/fullsend"

# pseudo_commit VERSION — print the commit prefix of a Go pseudo-version
# (vX.0.0-TS-HASH, vX.Y.Z-pre.0.TS-HASH or vX.Y.(Z+1)-0.TS-HASH), or nothing
# for a release tag.
pseudo_commit() {
  if [[ "$1" =~ [-.][0-9]{14}-([0-9a-f]{12})$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}

resolve() {
  local gomod="${1:-go.mod}" json version commit sha=""
  json="$(go mod edit -json "${gomod}")"
  if [[ "$(jq --arg m "${MODULE}" '[.Replace[]? | select(.Old.Path == $m)] | length' <<<"${json}")" != 0 ]]; then
    echo "ERROR: ${gomod} replaces ${MODULE}; the harness lint needs a published pin" >&2
    return 1
  fi
  version="$(jq -r --arg m "${MODULE}" '.Require[]? | select(.Path == $m) | .Version' <<<"${json}")"
  if [[ -z "${version}" ]]; then
    echo "ERROR: ${gomod} does not require ${MODULE}" >&2
    return 1
  fi
  commit="$(pseudo_commit "${version}")"
  if [[ -n "${commit}" ]]; then
    sha="$(gh api "repos/${REPO}/commits/${commit}" --jq .sha)"
    if [[ ! "${sha}" =~ ^[0-9a-f]{40}$ || "${sha}" != "${commit}"* ]]; then
      echo "ERROR: could not resolve ${version} to a ${REPO} commit (got '${sha}')" >&2
      return 1
    fi
  fi
  printf 'version=%s\nsha=%s\n' "${version}" "${sha}"
}

install() {
  local version="${1:?VERSION required}" src="${2:-}" dir commit asset
  dir="${RUNNER_TEMP:?RUNNER_TEMP not set}/fullsend"
  mkdir -p "${dir}"
  commit="$(pseudo_commit "${version}")"
  if [[ -n "${commit}" ]]; then
    if [[ -z "${src}" || ! -f "${src}/go.mod" ]]; then
      echo "ERROR: ${version} is a pseudo-version; pass a checkout of ${commit} as SOURCE_DIR" >&2
      return 1
    fi
    if ! grep -qx "module ${MODULE}" "${src}/go.mod"; then
      echo "ERROR: ${src} is not a ${MODULE} checkout" >&2
      return 1
    fi
    if [[ "$(git -C "${src}" rev-parse HEAD)" != "${commit}"* ]]; then
      echo "ERROR: ${src} is not checked out at ${commit}" >&2
      return 1
    fi
    (cd "${src}" && go build \
      -ldflags "-X ${MODULE}/internal/buildinfo.version=${version}" \
      -o "${dir}/fullsend" ./cmd/fullsend)
  else
    asset="fullsend_${version#v}_linux_amd64.tar.gz"
    gh release download "${version}" -R "${REPO}" -D "${dir}" -p "${asset}" -p checksums.txt
    (cd "${dir}" && sha256sum -c --ignore-missing checksums.txt)
    tar xzf "${dir}/${asset}" -C "${dir}" fullsend
  fi
  echo "${dir}" >> "${GITHUB_PATH:?GITHUB_PATH not set}"
  "${dir}/fullsend" --version
}

case "${1:-}" in
  resolve) shift; resolve "$@" ;;
  install) shift; install "$@" ;;
  *)
    echo "usage: $0 resolve [GO_MOD] | install VERSION [SOURCE_DIR]" >&2
    exit 2
    ;;
esac
