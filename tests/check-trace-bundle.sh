#!/usr/bin/env bash
# Does a recorder's output directory hold exactly the trace bundle of the
# CodeTracer recorder CLI conventions ("Output Directory Structure")?
#
#   bash tests/check-trace-bundle.sh <out-dir> [--sidecar <name>]...
#
# The bundle is:
#   * `trace.ct`: a regular file holding a CTFS container, so it starts with
#     the CTFS magic bytes C0 DE 72 AC E2 (codetracer-trace-format-spec,
#     `ctfs-container.md`; `ct` finds a recording's container by them);
#   * `files/`: a directory, where the recorder copies the recorded sources;
#   * optionally, sidecar files beside the two. `ct` reads none of them, and
#     each recorder names the ones it may write: every `--sidecar <name>` is
#     one such name, and that entry must then be a regular file.
# Anything else at the top of <out-dir>, hidden entries included, breaks the
# layout: a container under another name (`<script>.ct`), a second
# container, a `trace-<n>/` directory holding the bundle one level down, a
# sidecar no `--sidecar` names, or a staging directory left behind.
#
# This is the one predicate for the layout: the cargo tests run it on what
# the launchers record, and on hand-made layouts it must reject, and it runs
# as it is on another recorder's output directory.
#
# Prints one line per violation on stdout. Exits 0 when <out-dir> conforms,
# 1 when it does not, and 2 on a usage error.

set -euo pipefail

usage() {
  echo "usage: $0 <out-dir> [--sidecar <name>]..." >&2
  exit 2
}

[[ $# -ge 1 ]] || usage
out_dir="$1"
shift

# An indexed list rather than an associative array, so that the script
# also runs under a Bash older than 4.0 (macOS's /bin/bash is 3.2).
allowed_sidecars=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sidecar)
      [[ $# -ge 2 && -n "$2" && "$2" != */* ]] \
        || { echo "$0: --sidecar takes a file name" >&2; usage; }
      [[ "$2" != trace.ct && "$2" != files && "$2" != . && "$2" != .. ]] \
        || { echo "$0: --sidecar $2 names a part of the bundle itself" >&2; usage; }
      allowed_sidecars+=("$2")
      shift 2
      ;;
    *)
      echo "$0: unknown argument: $1" >&2
      usage
      ;;
  esac
done

violations=()
violation() {
  violations+=("$*")
}

# is_allowed_sidecar <name>: is <name> one of the `--sidecar` names?
is_allowed_sidecar() {
  local allowed
  for allowed in ${allowed_sidecars[@]+"${allowed_sidecars[@]}"}; do
    [[ "${allowed}" == "$1" ]] && return 0
  done
  return 1
}

if [[ ! -d "${out_dir}" || -L "${out_dir}" ]]; then
  echo "${out_dir}: not a directory"
  exit 1
fi

# The container. `-L` first: a symbolic link is not the file `ct` is handed
# by a recorder, and `-f` alone would follow it.
container="${out_dir}/trace.ct"
if [[ -L "${container}" ]]; then
  violation "trace.ct is a symbolic link, not a regular file"
elif [[ -d "${container}" ]]; then
  violation "trace.ct is a directory, not a regular file"
elif [[ ! -e "${container}" ]]; then
  violation "trace.ct is missing"
elif [[ ! -f "${container}" ]]; then
  violation "trace.ct is not a regular file"
else
  # `od` is POSIX, so this reads the first five bytes the same way on
  # Linux, macOS and MSYS2: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/od.html
  magic="$(od -An -tx1 -N5 "${container}" | tr -d ' \n')"
  [[ "${magic}" == c0de72ace2 ]] \
    || violation "trace.ct does not start with the CTFS magic C0 DE 72 AC E2 (starts with '${magic}')"
fi

# The sources' copies.
if [[ -L "${out_dir}/files" ]]; then
  violation "files is a symbolic link, not a directory"
elif [[ ! -d "${out_dir}/files" ]]; then
  if [[ -e "${out_dir}/files" ]]; then
    violation "files is not a directory"
  else
    violation "files/ is missing"
  fi
fi

# Everything else must be a named sidecar. `dotglob` lists hidden entries,
# such as a staging directory, as well; `nullglob` makes an empty directory
# list nothing.
shopt -s dotglob nullglob
for entry in "${out_dir}"/*; do
  name="${entry##*/}"
  case "${name}" in
    trace.ct | files) continue ;;
  esac
  if is_allowed_sidecar "${name}"; then
    [[ -f "${entry}" && ! -L "${entry}" ]] \
      || violation "sidecar ${name} is not a regular file"
  elif [[ -d "${entry}" && ! -L "${entry}" ]]; then
    violation "unexpected directory ${name}/"
  elif [[ "${name}" == *.ct ]]; then
    violation "unexpected container ${name} (the bundle's container is trace.ct)"
  else
    violation "unexpected entry ${name} (not a sidecar this recorder may write)"
  fi
done
shopt -u dotglob nullglob

if ((${#violations[@]} > 0)); then
  for v in "${violations[@]}"; do
    echo "${out_dir}: ${v}"
  done
  exit 1
fi
exit 0
