#!/usr/bin/env bash
# forge-push-url.lib.sh — Shared builder for the credentialed push URL.
#
# GitHub uses x-access-token with the server URL; GitLab uses oauth2 with the
# trusted origin. The shape is identical otherwise, so both forge families
# build through _forge_push_url_build instead of duplicating the format.

# shellcheck shell=bash

[[ -n "${FORGE_PUSH_URL_SH_LOADED:-}" ]] && return 0
FORGE_PUSH_URL_SH_LOADED=1

# _forge_push_url_build <user> <host> <token> — print
#   https://<user>:<token>@<host>/<REPO_FULL_NAME>.git
# <host> must carry no scheme. REPO_FULL_NAME comes from the environment.
_forge_push_url_build() {
  local user="$1" host="$2" token="$3"
  printf '%s\n' "https://${user}:${token}@${host}/${REPO_FULL_NAME}.git"
}
