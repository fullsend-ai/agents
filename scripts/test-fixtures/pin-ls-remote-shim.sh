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
    https://x-access-token:*|https://oauth2:*)
      arg="$("${real_git}" -C "${PWD}" config --local --get remote.origin.url)" || exit 1
      ;;
  esac
  args+=("${arg}")
done
exec "${real_git}" "${args[@]}"
