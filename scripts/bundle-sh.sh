#!/usr/bin/env bash
# bundle-sh.sh — Inline scripts/lib/*.lib.sh sources into a .src.sh script.
#
# Usage:
#   bundle-sh.sh [-o OUTPUT] SOURCE.src.sh
#
# Writes a self-contained .sh script with libraries inlined at each source line.
# Shebang remains line 1; a GENERATED banner is inserted on line 2.

set -euo pipefail

usage() {
  cat <<'EOF' >&2
Usage: bundle-sh.sh [-o OUTPUT] SOURCE.src.sh

Bundle scripts/lib/*.lib.sh inclusions into a single executable script.
EOF
  exit 1
}

output_path=""
src_path=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -o)
      [[ $# -ge 2 ]] || usage
      output_path="$2"
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      [[ -z "${src_path}" ]] || usage
      src_path="$1"
      shift
      ;;
  esac
done

[[ -n "${src_path}" ]] || usage
[[ -f "${src_path}" ]] || { echo "bundle-sh: not found: ${src_path}" >&2; exit 1; }
[[ "${src_path}" == *.src.sh ]] || {
  echo "bundle-sh: source must be a .src.sh file: ${src_path}" >&2
  exit 1
}

src_abs="$(cd "$(dirname "${src_path}")" && pwd)/$(basename "${src_path}")"
src_dir="$(dirname "${src_abs}")"
src_base="$(basename "${src_abs}")"

declare -A BUNDLE_INCLUDED=()

bundle_canonical_path() {
  local path="$1"
  local canonical=""

  if command -v readlink >/dev/null 2>&1; then
    canonical="$(readlink -f "${path}" 2>/dev/null || true)"
    if [ -n "${canonical}" ]; then
      printf '%s' "${canonical}"
      return 0
    fi
  fi
  if command -v realpath >/dev/null 2>&1; then
    canonical="$(realpath "${path}" 2>/dev/null || true)"
    if [ -n "${canonical}" ]; then
      printf '%s' "${canonical}"
      return 0
    fi
  fi
  if [ -L "${path}" ]; then
    echo "bundle-sh: warning: cannot canonicalize symlink (readlink/realpath unavailable): ${path}" >&2
  fi
  printf '%s' "${path}"
}

bundle_resolve_path() {
  local ref="$1"
  local base_dir="$2"
  local candidate=""

  if [[ "${ref}" == /* ]]; then
    candidate="${ref}"
  elif [[ "${ref}" == ./* ]]; then
    candidate="${base_dir}/${ref#./}"
  elif [[ "${ref}" == ../* ]]; then
    candidate="$(cd "${base_dir}" && cd "$(dirname "${ref}")" && pwd)/$(basename "${ref}")"
  else
    candidate="${base_dir}/${ref}"
  fi

  candidate="$(cd "$(dirname "${candidate}")" && pwd)/$(basename "${candidate}")"
  if [[ -e "${candidate}" || -L "${candidate}" ]]; then
    candidate="$(bundle_canonical_path "${candidate}")"
  fi
  printf '%s' "${candidate}"
}

bundle_is_lib() {
  local path="$1"
  [[ "${path}" == */scripts/lib/*.lib.sh ]]
}

bundle_lib_body() {
  local lib_path="$1"
  local line
  local first=true
  local -a lines

  mapfile -t lines < "${lib_path}"
  for line in "${lines[@]}"; do
    if [[ "${first}" == true && "${line}" =~ ^#! ]]; then
      first=false
      continue
    fi
    first=false

    if [[ "${line}" =~ ^[[:space:]]*source[[:space:]]+(.+)[[:space:]]*$ ]]; then
      bundle_expand_source "${BASH_REMATCH[1]}" "$(dirname "${lib_path}")"
      continue
    fi

    printf '%s\n' "${line}"
  done
}

bundle_expand_source() {
  local raw_expr="$1"
  local base_dir="$2"
  local ref=""
  local resolved=""
  local rel_comment=""

  # Strip trailing inline comments before quote stripping so quoted paths
  # like `"lib/foo.lib.sh" # note` do not leave a dangling quote.
  ref="$(printf '%s' "${raw_expr}" | sed -E \
    -e 's/[[:space:]]+#.*$//' \
    -e 's/^[[:space:]]*"//; s/"[[:space:]]*$//' \
    -e 's/^[[:space:]]*'\''//; s/'\''[[:space:]]*$//' \
    -e 's/^\$\{SCRIPT_DIR[^}]*\}\///' \
    -e 's/^\$\{SCRIPT_DIR_POST[^}]*\}\///' \
    -e 's/^\$\{SCRIPT_DIR[^}]*\}//' \
    -e 's/^\$\{BASH_SOURCE\[0\]%\/\*\}\///' \
    -e 's/^\$\{BASH_SOURCE\[0\]%"\$\{BASH_SOURCE\[0\]##\*\/\}"\}//')"

  if [[ -z "${ref}" ]]; then
    echo "bundle-sh: unsupported source expression: ${raw_expr}" >&2
    exit 1
  fi

  if [[ "${ref}" == lib/* ]]; then
    resolved="$(bundle_resolve_path "${ref}" "${src_dir}")"
  else
    resolved="$(bundle_resolve_path "${ref}" "${base_dir}")"
  fi

  if ! bundle_is_lib "${resolved}"; then
    echo "bundle-sh: source outside scripts/lib/*.lib.sh: ${resolved}" >&2
    exit 1
  fi

  if [[ ! -f "${resolved}" ]]; then
    echo "bundle-sh: missing library: ${resolved}" >&2
    exit 1
  fi

  rel_comment="${resolved#"${src_dir}/"}"

  if [[ -n "${BUNDLE_INCLUDED[${resolved}]+x}" ]]; then
    printf '# (already bundled: %s)\n' "${rel_comment}"
    return 0
  fi

  BUNDLE_INCLUDED["${resolved}"]=1
  printf '# BEGIN bundled: %s\n' "${rel_comment}"
  bundle_lib_body "${resolved}"
  printf '# END bundled: %s\n' "${rel_comment}"
}

# A source carrying "# bundle-sh: parse-whole-file" is emitted as one brace
# group ending in exit so bash parses the entire file before running line 1.
BUNDLE_WRAP=false
grep -qxF '# bundle-sh: parse-whole-file' "${src_abs}" && BUNDLE_WRAP=true

BUNDLE_WRAP_OPEN=false
bundle_open_wrap() {
  [[ "${BUNDLE_WRAP}" == true ]] || return 0
  BUNDLE_WRAP_OPEN=true
  printf '{ # bundle-sh: parse-whole-file — the closing brace is the last line\n'
}

bundle_close_wrap() {
  [[ "${BUNDLE_WRAP_OPEN}" == true ]] || return 0
  printf 'exit\n}\n'
}

bundle_sha256_file() {
  local path="$1" hash=""
  if command -v sha256sum >/dev/null 2>&1; then
    read -r hash _ < <(sha256sum "${path}")
  elif command -v shasum >/dev/null 2>&1; then
    read -r hash _ < <(shasum -a 256 "${path}")
  else
    echo "bundle-sh: neither sha256sum nor shasum found" >&2
    exit 1
  fi
  [[ "${hash}" =~ ^[0-9a-f]{64}$ ]] || {
    echo "bundle-sh: unexpected sha256 output for ${path}" >&2
    exit 1
  }
  printf '%s' "${hash}"
}

bundle_expand_sha256() {
  local var="$1" rel="$2" resolved="" canon_src="" hash=""
  resolved="$(bundle_resolve_path "${rel}" "${src_dir}")"
  canon_src="$(bundle_canonical_path "${src_dir}")"
  if [[ "${resolved}" != "${canon_src}/"* ]]; then
    echo "bundle-sh: sha256 file outside ${src_dir}: ${rel}" >&2
    exit 1
  fi
  if [[ ! -f "${resolved}" ]]; then
    echo "bundle-sh: missing sha256 file: ${resolved}" >&2
    exit 1
  fi
  hash="$(bundle_sha256_file "${resolved}")"
  printf "%s='%s'\n" "${var}" "${hash}"
}

bundle_expand_embed() {
  local fn="$1" rel="$2" resolved="" canon_src="" total_bytes="" nonul_bytes="" last_hex="" hash="" delim=""
  resolved="$(bundle_resolve_path "${rel}" "${src_dir}")"
  canon_src="$(bundle_canonical_path "${src_dir}")"
  if [[ "${resolved}" != "${canon_src}/"* ]]; then
    echo "bundle-sh: embed file outside ${src_dir}: ${rel}" >&2
    exit 1
  fi
  if [[ ! -f "${resolved}" ]]; then
    echo "bundle-sh: missing embed file: ${resolved}" >&2
    exit 1
  fi
  total_bytes="$(LC_ALL=C wc -c < "${resolved}" | tr -d '[:space:]')"
  nonul_bytes="$(LC_ALL=C tr -d '\000' < "${resolved}" | wc -c | tr -d '[:space:]')"
  if [[ "${total_bytes}" != "${nonul_bytes}" ]]; then
    echo "bundle-sh: embed file contains a NUL byte: ${rel}" >&2
    exit 1
  fi
  last_hex="$(tail -c 1 "${resolved}" | od -An -tx1 | tr -d '[:space:]')"
  if [[ "${last_hex}" != "0a" ]]; then
    echo "bundle-sh: embed file must end with a newline: ${rel}" >&2
    exit 1
  fi
  hash="$(bundle_sha256_file "${resolved}")"
  delim="BUNDLE_EMBED_${hash:0:16}"
  if grep -qxF -- "${delim}" "${resolved}"; then
    echo "bundle-sh: embed file contains heredoc delimiter ${delim}: ${rel}" >&2
    exit 1
  fi
  printf '%s() {\n' "${fn}"
  printf "cat <<'%s'\n" "${delim}"
  cat -- "${resolved}"
  printf '%s\n}\n' "${delim}"
}

bundle_src_file() {
  local line=""
  local first=true
  local saw_shebang=false
  local -a lines

  mapfile -t lines < "${src_abs}"
  for line in "${lines[@]}"; do
    if [[ "${first}" == true && "${line}" =~ ^#! ]]; then
      printf '%s\n' "${line}"
      printf '# GENERATED from %s — DO NOT EDIT. Run: make script-build\n' "${src_base}"
      bundle_open_wrap
      saw_shebang=true
      first=false
      continue
    fi
    first=false

    if [[ "${line}" =~ ^[[:space:]]*#[[:space:]]*bundle-sh:[[:space:]]*sha256[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)[[:space:]]+([^[:space:]]+)[[:space:]]*$ ]]; then
      bundle_expand_sha256 "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
      continue
    fi

    if [[ "${line}" =~ ^[[:space:]]*#[[:space:]]*bundle-sh:[[:space:]]*embed[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)[[:space:]]+([^[:space:]]+)[[:space:]]*$ ]]; then
      bundle_expand_embed "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
      continue
    fi

    if [[ "${line}" =~ ^[[:space:]]*source[[:space:]]+(.+)[[:space:]]*$ ]]; then
      bundle_expand_source "${BASH_REMATCH[1]}" "${src_dir}"
      continue
    fi

    if [[ "${saw_shebang}" == false && "${line}" =~ ^#! ]]; then
      printf '%s\n' "${line}"
      printf '# GENERATED from %s — DO NOT EDIT. Run: make script-build\n' "${src_base}"
      bundle_open_wrap
      saw_shebang=true
      continue
    fi

    printf '%s\n' "${line}"
  done
  bundle_close_wrap
}

if [[ -n "${output_path}" ]]; then
  bundle_src_file > "${output_path}"
  chmod +x "${output_path}"
else
  bundle_src_file
fi
