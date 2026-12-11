#!/bin/bash
# Install PowerShell outside the project, to run the PowerShell scripts.
#
# Purpose: run scripts/eval-windows.ps1 on Linux for a check.  Windows
#          behaviors (Windows PowerShell 5.1, taskkill, GUI frames) are not
#          reproduced.
# Usage:   bash scripts/setup-pwsh.sh
#          then: /tmp/elpreload_pwsh/pwsh -NoProfile -File \
#                  scripts/eval-windows.ps1 -EmacsPath "$(command -v emacs)" \
#                  -InitDir DIR -OutputDir DIR -Mode batch -Runs 1
#          (-Mode gui needs a terminal.)
# Depends: curl, tar, sha256sum, realpath of GNU coreutils, network access to
#          github.com; x86_64.
#
# The release and the SHA-256 of the archive are pinned here (SUM is the
# value of hashes.sha256 and of the asset on the release page of GitHub);
# change both together.  It goes to /tmp/elpreload_pwsh (ELPRELOAD_PWSH_DIR),
# which a new container does not have: run this script again then.  A
# directory that is not empty is replaced only if this script created it.
#
# Copyright (C) 2026 twofaults
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This file is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this file.  If not, see <https://www.gnu.org/licenses/>.

readonly VERSION="7.7.0"
readonly ARCHIVE="powershell-${VERSION}-linux-x64.tar.gz"
readonly SUM="c89d9c682d2c403dfe726f3df948e359675235a5bd6fab535776de69729ca0cb"
readonly RELEASES="https://github.com/PowerShell/PowerShell/releases"
readonly BASE_URL="${RELEASES}/download/v${VERSION}"
readonly MARKER=".elpreload-generated"

download_dir=""

#######################################
# エラーのメッセージを、日時を付けて STDERR に出力する。
# Arguments:
#   出力するメッセージ。
#######################################
err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

#######################################
# ダウンロード用の一時ディレクトリを削除する（EXIT の trap から呼ぶ）。
# Globals:
#   download_dir
#######################################
cleanup() {
  if [[ -n "${download_dir}" ]]; then
    rm -rf "${download_dir:?}"
  fi
}

#######################################
# 固定した版の PowerShell を、検証してから展開する。
# Globals:
#   ELPRELOAD_PWSH_DIR, HOME
# Outputs:
#   展開した PowerShell の版を STDOUT に出力する。
# Returns:
#   0: 成功、1: 取得・検証・展開の失敗、2: 展開先か環境が不適切。
#######################################
main() {
  local pwsh_dir="${ELPRELOAD_PWSH_DIR:-/tmp/elpreload_pwsh}"
  local project home_dir

  # Compare the real paths: "..", links and a name that only starts like the
  # project must not decide.
  project="$(cd "$(dirname "$0")/.." && pwd -P)" || return 2
  home_dir="$(realpath -m -- "${HOME:-/}")" || return 2
  if ! pwsh_dir="$(realpath -m -- "${pwsh_dir}")"; then
    err "ELPRELOAD_PWSH_DIR cannot be resolved"
    return 2
  fi
  case "${pwsh_dir}" in
    "${project}" | "${project}"/*)
      err "ELPRELOAD_PWSH_DIR must be outside the project"
      return 2
      ;;
    / | /tmp | "${home_dir}")
      err "ELPRELOAD_PWSH_DIR must not be ${pwsh_dir}"
      return 2
      ;;
  esac

  # The directory is removed below: it must be new, empty, or ours.
  if [[ -e "${pwsh_dir}" && ! -f "${pwsh_dir}/${MARKER}" ]] \
      && ! [[ -d "${pwsh_dir}" && -z "$(ls -A -- "${pwsh_dir}")" ]]; then
    err "not empty and not created by this script: ${pwsh_dir}"
    return 2
  fi

  if [[ "$(uname -m)" != "x86_64" ]]; then
    err "only x86_64 is supported"
    return 2
  fi

  download_dir="$(mktemp -d)" || return 1
  if ! curl -fsSL -o "${download_dir}/${ARCHIVE}" "${BASE_URL}/${ARCHIVE}"; then
    err "PowerShell could not be downloaded"
    return 1
  fi
  if ! (cd "${download_dir}" \
          && printf '%s  %s\n' "${SUM}" "${ARCHIVE}" | sha256sum -c -); then
    err "the archive does not match the pinned hash"
    return 1
  fi

  rm -rf "${pwsh_dir:?}"
  mkdir -p "${pwsh_dir}" || return 1
  : > "${pwsh_dir}/${MARKER}" || return 1
  if ! tar -xzf "${download_dir}/${ARCHIVE}" -C "${pwsh_dir}"; then
    err "the archive could not be unpacked"
    return 1
  fi
  chmod +x "${pwsh_dir}/pwsh" || return 1
  "${pwsh_dir}/pwsh" -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
}

trap cleanup EXIT
main "$@"
