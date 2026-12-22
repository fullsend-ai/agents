#!/usr/bin/env bash
# pin-ls-remote-shim.sh REAL_GIT ARGS... — test-only stand-in for the target
# pin's `git ls-remote -- <push-url> <ref>` (run outside the repository) and
# `git fetch -- <push-url> <refspec>` (run inside it).
#
# Fixtures whose mock git ignores `remote set-url` keep origin on a local
# bare remote, and the credentialed forge URL the pin builds does not exist.
# Swap that URL for origin's configured URL (read literally, without
# url.*.insteadOf expansion) of the repository in the caller's working
# directory; everything else passes through unchanged.
real_git="$1"
shift
args=()
for arg in "$@"; do
  case "${arg}" in
    https://x-access-token:*|https://oauth2:*|https://*/*.git)
      if [[ -n "${PIN_SHIM_ORIGIN_URL:-}" ]]; then
        arg="${PIN_SHIM_ORIGIN_URL}"
      elif [[ -f "${PWD}/.git/.test-fixture-origin" ]]; then
        arg="$(cat "${PWD}/.git/.test-fixture-origin")"
      else
        arg="$("${real_git}" -C "${PWD}" config --local --get remote.origin.url)" || exit 1
      fi
      ;;
  esac
  args+=("${arg}")
done
exec "${real_git}" "${args[@]}"
