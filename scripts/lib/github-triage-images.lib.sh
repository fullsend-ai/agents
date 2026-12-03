#!/usr/bin/env bash
# shellcheck shell=bash
# github-triage-images.lib.sh — Stage authorized issue images for the triage
# and code agents.
#
# Bundled into pre-triage.sh and pre-code.sh. On GitHub, triage looks at the images attached
# to the issue body and its comments (agents/triage.md Step 1a). Only images
# posted by the issue author, or by a user whose role on the repository is
# admin, maintain or write, may reach the model (#2172). This runs on the
# runner, before the sandbox exists: it checks each poster, downloads the
# allowed images and writes them, with a manifest, to
# ${RUNNER_TEMP}/fullsend-triage-images. harness/triage.yaml copies each file
# into the sandbox with an optional host_files entry; the sandbox itself has
# no route to the image hosts.
#
# An image is left out when its poster lacks the role and when the
# permission lookup fails. The manifest counts those images so the triage
# comment can report them.
#
# The code agent (code_stage_issue_images, #1922) gets the same poster check
# and the same download, and writes to ${RUNNER_TEMP}/fullsend-code-images.
# It keeps a file only when its leading bytes are a PNG, JPEG, GIF or WebP
# signature: the server's content type and the file extension are not trusted,
# so an SVG, or HTML named .png, never reaches the agent. Its manifest says
# what the agent got and what it did not get.
#
# Expected globals (set by tracker_parse_issue_url):
#   REPO         — owner/repo
#   ISSUE_NUMBER — issue number
#
# Expected env vars:
#   GH_TOKEN     — GitHub token that can read the issue and its comments
#   RUNNER_TEMP  — runner temp directory (set by GitHub Actions)

[[ -n "${GITHUB_TRIAGE_IMAGES_SH_LOADED:-}" ]] && return 0
GITHUB_TRIAGE_IMAGES_SH_LOADED=1

# harness/triage.yaml mounts manifest.json and image-1 .. image-10 from this
# directory; keep the names and the limit in sync with it.
TRIAGE_IMAGES_MAX=10

# _triage_image_role_allows ROLE_NAME PERMISSION — succeed for admin,
# maintain and write. The collaborator permission endpoint reports maintain
# as permission "write" and triage as "read", so built-in role names are
# cross-checked against permission and a custom role falls back to its base
# permission, as fullsend's e2e gate does (internal/e2eauth/role.go).
_triage_image_role_allows() {
  local role_name="$1" permission="$2"
  case "${role_name}" in
    admin) [[ "${permission}" == "admin" ]] ;;
    maintain|write) [[ "${permission}" == "write" ]] ;;
    triage|read) return 1 ;;
    *) [[ "${permission}" == "admin" || "${permission}" == "write" ]] ;;
  esac
}

# _triage_image_poster_allowed LOGIN — succeed when LOGIN has the admin,
# maintain or write role on REPO. A login that is not a plain user name
# (empty for a deleted account, or a bot) and a failed lookup both fail.
_triage_image_poster_allowed() {
  local login="$1" fields role_name permission
  [[ "${login}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || return 1
  fields=$(gh api "repos/${REPO}/collaborators/${login}/permission" \
    --jq '[(.role_name // ""), (.permission // "")] | @tsv' 2>/dev/null) || return 1
  IFS=$'\t' read -r role_name permission <<< "${fields}"
  _triage_image_role_allows "${role_name}" "${permission}"
}

# _triage_image_poster_ok POSTER AUTHOR — succeed when POSTER is the issue
# author or has the admin, maintain or write role. Each login is looked up
# once: the caller declares the newline-delimited lists allowed_logins and
# denied_logins (both starting as $'\n') that this function appends to.
_triage_image_poster_ok() {
  local poster="$1" author="$2"
  [[ -n "${author}" && "${poster}" == "${author}" ]] && return 0
  [[ "${denied_logins}" == *$'\n'"${poster}"$'\n'* ]] && return 1
  if [[ "${allowed_logins}" != *$'\n'"${poster}"$'\n'* ]]; then
    if _triage_image_poster_allowed "${poster}"; then
      allowed_logins+="${poster}"$'\n'
    else
      denied_logins+="${poster}"$'\n'
      return 1
    fi
  fi
  return 0
}

# _triage_image_list_posts WORK COMMENT_SOURCE_JQ — fetch the rendered issue
# and comments and write WORK/posts.tsv (poster, source, URL; a deleted
# account's empty login is written as "-" so the fields stay aligned). The
# source of a body image is "issue body"; COMMENT_SOURCE_JQ is the jq
# expression for a comment's source, evaluated with the comment as $c. Sets
# the caller's local `author` to the issue author. Fails when the issue or
# its comments cannot be read.
_triage_image_list_posts() {
  local work="$1" comment_source="$2"
  local issue_json="${work}/issue.json" comments_json="${work}/comments.json"
  local posts="${work}/posts.tsv"
  local imgs='def imgs: [(.body_html // "") | scan("src=\"(https://(?:private-)?user-images\\.githubusercontent\\.com/[A-Za-z0-9._~%&;=?/:+-]+)\"") | .[0] | gsub("&amp;"; "&")] | unique | .[];'
  gh api -H "Accept: application/vnd.github.html+json" \
      "repos/${REPO}/issues/${ISSUE_NUMBER}" > "${issue_json}" 2>/dev/null \
    && gh api --paginate -H "Accept: application/vnd.github.html+json" \
      "repos/${REPO}/issues/${ISSUE_NUMBER}/comments" > "${comments_json}" 2>/dev/null \
    && author=$(jq -r '.user.login // ""' "${issue_json}" 2>/dev/null) \
    && jq -r "${imgs}"' . as $i | ($i | imgs) | [(if ($i.user.login // "") == "" then "-" else $i.user.login end), "issue body", .] | @tsv' \
      "${issue_json}" > "${posts}" 2>/dev/null \
    && jq -r "${imgs}"' .[] | . as $c | ($c | imgs) | [(if ($c.user.login // "") == "" then "-" else $c.user.login end), '"${comment_source}"', .] | @tsv' \
      "${comments_json}" >> "${posts}" 2>/dev/null
}

# _triage_image_download URL OUT — download URL to OUT without credentials
# and print its content type. Never prints the URL: private image URLs carry
# a signed token.
_triage_image_download() {
  local url="$1" out="$2"
  curl --fail --silent --proto '=https' --max-time 60 --max-filesize 20000000 \
    --output "${out}" --write-out '%{content_type}' "${url}" 2>/dev/null
}

# triage_stage_issue_images — write the allowed images and manifest.json to
# ${RUNNER_TEMP}/fullsend-triage-images. Never fails the run: when the images
# cannot be listed, no manifest is written and triage runs without images.
triage_stage_issue_images() {
  if [[ -z "${RUNNER_TEMP:-}" ]]; then
    echo "::warning::RUNNER_TEMP is not set — no issue images staged for triage"
    return 0
  fi
  local dir="${RUNNER_TEMP}/fullsend-triage-images"
  # A runner that reuses its host could keep an earlier run's images.
  rm -rf "${dir}"
  if ! mkdir -p "${dir}"; then
    echo "::warning::Cannot create the issue image directory — no issue images staged for triage"
    return 0
  fi

  local work
  if ! work=$(mktemp -d); then
    echo "::warning::Cannot create a work directory — no issue images staged for triage"
    return 0
  fi
  local posts="${work}/posts.tsv" entries="${work}/entries.jsonl"
  local author
  if ! _triage_image_list_posts "${work}" '"comment"'; then
    echo "::warning::Cannot list the images attached to the issue — no issue images staged for triage"
    rm -rf "${work}"
    return 0
  fi
  : > "${entries}"

  local url_re='^https://(private-)?user-images\.githubusercontent\.com/[A-Za-z0-9._~%&;=?/:+-]+$'
  local allowed_logins=$'\n' denied_logins=$'\n'
  local omitted=0 unreadable=0 attempted=0 staged=0
  local poster source url path ext ctype out
  while IFS=$'\t' read -r poster source url; do
    [[ "${url}" =~ ${url_re} ]] || continue
    path="${url%%\?*}"
    ext="${path##*.}"
    case "$(printf '%s' "${ext}" | tr '[:upper:]' '[:lower:]')" in
      svg|mp4|mov|webm) continue ;;
    esac

    if ! _triage_image_poster_ok "${poster}" "${author}"; then
      omitted=$((omitted + 1))
      continue
    fi

    [[ "${attempted}" -lt "${TRIAGE_IMAGES_MAX}" ]] || continue
    attempted=$((attempted + 1))
    out="${dir}/image-${attempted}"
    ctype=""
    if ctype=$(_triage_image_download "${url}" "${out}"); then
      ctype="$(printf '%s' "${ctype%%;*}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    else
      ctype=""
    fi
    case "${ctype}" in
      image/png|image/jpeg|image/gif|image/webp)
        jq -nc --arg file "image-${attempted}" --arg source "${source}" \
          --arg posted_by "${poster}" --arg content_type "${ctype}" \
          '{file: $file, source: $source, posted_by: $posted_by, content_type: $content_type}' >> "${entries}"
        staged=$((staged + 1))
        ;;
      *)
        rm -f "${out}"
        unreadable=$((unreadable + 1))
        ;;
    esac
  done < "${posts}"

  if ! jq -n --slurpfile images "${entries}" --argjson omitted "${omitted}" \
      --argjson unreadable "${unreadable}" \
      '{images: $images, omitted: $omitted, unreadable: $unreadable}' > "${dir}/manifest.json"; then
    echo "::warning::Cannot write the issue image manifest — no issue images staged for triage"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  rm -rf "${work}"
  echo "Issue images: ${staged} staged, ${omitted} left out (poster not authorized), ${unreadable} unreadable"
}

# harness/code.yaml mounts manifest.json and image-1 .. image-10 from
# ${RUNNER_TEMP}/fullsend-code-images; keep the names and the limit in sync
# with it.
CODE_IMAGES_MAX=10
# At most this many downloads are tried in total, kept or failed, so an
# issue author cannot make the runner download any number of files that fail
# the type check.
CODE_IMAGES_MAX_ATTEMPTS=20

# _code_image_type FILE — print the image type found from FILE's leading
# bytes and succeed for PNG, JPEG, GIF and WebP only. Neither the server's
# content type nor the file name is consulted, so SVG, HTML named .png and an
# empty file all fail.
_code_image_type() {
  local sig
  sig=$(od -An -tx1 -N12 -v "$1" 2>/dev/null | tr -d ' \n') || return 1
  if [[ "${sig}" =~ ^89504e470d0a1a0a ]]; then
    echo image/png
  elif [[ "${sig}" =~ ^ffd8ff ]]; then
    echo image/jpeg
  elif [[ "${sig}" =~ ^474946383[79]61 ]]; then
    echo image/gif
  elif [[ "${sig}" =~ ^52494646.{8}57454250 ]]; then
    echo image/webp
  else
    return 1
  fi
}

# code_stage_issue_images — write the allowed raster images and manifest.json
# to ${RUNNER_TEMP}/fullsend-code-images for the code agent. Expects REPO and
# ISSUE_NUMBER like triage_stage_issue_images. Never fails the run: when the
# images cannot be listed, no manifest is written and the agent works without
# images.
#
# manifest.json: {images: [{file, source, posted_by, type, attachment_id}],
# not_authorized, failed, over_limit}. source is "issue body" or the
# comment's link; type comes from the file's bytes; attachment_id is the last
# part of the image URL's path (no query), which maps the file back to its
# link in the issue. not_authorized counts images left out because of who
# posted them (or a failed role lookup), failed counts downloads that failed
# or files that are not PNG, JPEG, GIF or WebP, and over_limit counts
# authorized images beyond the first CODE_IMAGES_MAX kept or after
# CODE_IMAGES_MAX_ATTEMPTS downloads were tried. Signed URLs are
# never written to the manifest or the log.
code_stage_issue_images() {
  if [[ -z "${RUNNER_TEMP:-}" ]]; then
    echo "::warning::RUNNER_TEMP is not set — no issue images staged for the code agent"
    return 0
  fi
  local dir="${RUNNER_TEMP}/fullsend-code-images"
  # A runner that reuses its host could keep an earlier run's images.
  rm -rf "${dir}"
  if ! mkdir -p "${dir}"; then
    echo "::warning::Cannot create the issue image directory — no issue images staged for the code agent"
    return 0
  fi

  local work
  if ! work=$(mktemp -d); then
    echo "::warning::Cannot create a work directory — no issue images staged for the code agent"
    return 0
  fi
  local posts="${work}/posts.tsv" entries="${work}/entries.jsonl"
  local author
  if ! _triage_image_list_posts "${work}" '($c.html_url // "comment")'; then
    echo "::warning::Cannot list the images attached to the issue — no issue images staged for the code agent"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  : > "${entries}"

  local url_re='^https://(private-)?user-images\.githubusercontent\.com/[A-Za-z0-9._~%&;=?/:+-]+$'
  local allowed_logins=$'\n' denied_logins=$'\n'
  local not_authorized=0 failed=0 over_limit=0 staged=0 attempted=0
  local poster source url path out type
  while IFS=$'\t' read -r poster source url; do
    [[ "${url}" =~ ${url_re} ]] || continue
    path="${url%%\?*}"

    if ! _triage_image_poster_ok "${poster}" "${author}"; then
      not_authorized=$((not_authorized + 1))
      continue
    fi
    if [[ "${staged}" -ge "${CODE_IMAGES_MAX}" \
        || "${attempted}" -ge "${CODE_IMAGES_MAX_ATTEMPTS}" ]]; then
      over_limit=$((over_limit + 1))
      continue
    fi

    attempted=$((attempted + 1))
    out="${dir}/image-$((staged + 1))"
    if _triage_image_download "${url}" "${out}" > /dev/null \
        && type=$(_code_image_type "${out}"); then
      staged=$((staged + 1))
      jq -nc --arg file "image-${staged}" --arg source "${source}" \
        --arg posted_by "${poster}" --arg type "${type}" \
        --arg attachment_id "${path##*/}" \
        '{file: $file, source: $source, posted_by: $posted_by, type: $type, attachment_id: $attachment_id}' >> "${entries}"
    else
      rm -f "${out}"
      failed=$((failed + 1))
    fi
  done < "${posts}"

  if ! jq -n --slurpfile images "${entries}" --argjson not_authorized "${not_authorized}" \
      --argjson failed "${failed}" --argjson over_limit "${over_limit}" \
      '{images: $images, not_authorized: $not_authorized, failed: $failed, over_limit: $over_limit}' > "${dir}/manifest.json"; then
    echo "::warning::Cannot write the issue image manifest — no issue images staged for the code agent"
    rm -rf "${dir}" "${work}"
    return 0
  fi
  rm -rf "${work}"
  echo "Issue images: ${staged} staged, ${not_authorized} left out (poster not authorized), ${failed} failed, ${over_limit} over the limit"
}
