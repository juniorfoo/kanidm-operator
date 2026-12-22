#!/usr/bin/env bash
# Install the kanidm CLI at a pinned version (must match the Kanidm server image).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ $# -ge 1 && -n "${1:-}" ]]; then
  KANIDM_VERSION="$1"
elif [[ -n "${KANIDM_VERSION:-}" ]]; then
  :
else
  KANIDM_VERSION="$(
    python3 -c "import pathlib, re; m=re.search(r'^KANIDM_VERSION = \"([^\"]+)\"', pathlib.Path('${repo_root}/tests/helpers.py').read_text()); assert m; print(m.group(1))"
  )"
fi

INSTALL_DIR="${KANIDM_CLI_INSTALL_DIR:-${repo_root}/.bin}"
mkdir -p "${INSTALL_DIR}"
BIN="${INSTALL_DIR}/kanidm"

if [[ "$(id -u)" -eq 0 ]]; then
  SUDO=()
else
  SUDO=(sudo)
fi

# Digest-pinned official kanidm/tools images (when the Ubuntu PPA no longer ships a release).
kanidm_tools_image_for_version() {
  case "$1" in
    1.10.5)
      echo "kanidm/tools@sha256:a78f2a7fb00214522caa3b272132d3f2bdf19da6fd4ba0a5f178a97387588a68"
      ;;
    *)
      return 1
      ;;
  esac
}

kanidm_cli_version_line() {
  local bin="$1"
  if out="$("${bin}" version 2>&1)"; then
    echo "${out}" | head -1
    return 0
  fi
  if out="$("${bin}" --version 2>&1)"; then
    echo "${out}" | head -1
    return 0
  fi
  dpkg-query -W -f='kanidm ${Version}' kanidm 2>/dev/null || echo "kanidm (version unknown)"
}

cli_major_minor_from_line() {
  local line="$1"
  local ver
  ver="$(echo "${line}" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)"
  if [[ -z "${ver}" ]]; then
    return 1
  fi
  echo "${ver}" | awk -F. '{print $1"."$2}'
}

INSTALL_SOURCE=""
PKG_VERSION=""

echo "Looking for kanidm Debian package ${KANIDM_VERSION} in the kanidm PPA (Ubuntu)..."
curl -fsSL "https://kanidm.github.io/kanidm_ppa/kanidm_ppa.asc" \
  | "${SUDO[@]}" tee /etc/apt/trusted.gpg.d/kanidm_ppa.asc >/dev/null
curl -fsSL --compressed "https://kanidm.github.io/kanidm_ppa/kanidm_ppa.list" \
  | grep "$( ( . /etc/os-release && echo "$VERSION_CODENAME") )" | grep stable \
  | "${SUDO[@]}" tee /etc/apt/sources.list.d/kanidm_ppa.list >/dev/null

"${SUDO[@]}" apt-get update -qq

PKG_VERSION="$(
  apt-cache madison kanidm 2>/dev/null \
    | awk -v want="${KANIDM_VERSION}" '$3 ~ "^"want"-" {print $3; exit}'
)"

if [[ -n "${PKG_VERSION}" ]]; then
  echo "Installing kanidm=${PKG_VERSION} from PPA..."
  DEBIAN_FRONTEND=noninteractive "${SUDO[@]}" apt-get install -y "kanidm=${PKG_VERSION}"
  cp -f "$(command -v kanidm)" "${BIN}"
  chmod +x "${BIN}"
  INSTALL_SOURCE="kanidm PPA (${PKG_VERSION})"
else
  echo "No kanidm Debian package matching ${KANIDM_VERSION} in the PPA; trying official container image..."

  TOOLS_IMAGE="${KANIDM_TOOLS_IMAGE:-}"
  if [[ -z "${TOOLS_IMAGE}" ]]; then
    if ! TOOLS_IMAGE="$(kanidm_tools_image_for_version "${KANIDM_VERSION}")"; then
      echo "ERROR: no kanidm Debian package matching ${KANIDM_VERSION} in the kanidm PPA." >&2
      echo "ERROR: no digest-pinned kanidm/tools image configured for ${KANIDM_VERSION}." >&2
      echo "Rolling 'stable' installs the newest release and must not be used for e2e." >&2
      exit 1
    fi
  fi

  if ! command -v docker >/dev/null 2>&1; then
    echo "ERROR: docker is required to install kanidm CLI ${KANIDM_VERSION} when the PPA lacks that version." >&2
    exit 1
  fi

  echo "Pulling ${TOOLS_IMAGE} and extracting /usr/sbin/kanidm..."
  docker pull "${TOOLS_IMAGE}"
  cid="$(docker create "${TOOLS_IMAGE}")"
  cleanup() {
    docker rm -f "${cid}" >/dev/null 2>&1 || true
  }
  trap cleanup EXIT
  docker cp "${cid}:/usr/sbin/kanidm" "${BIN}"
  cleanup
  trap - EXIT
  chmod +x "${BIN}"
  INSTALL_SOURCE="${TOOLS_IMAGE}"
  PKG_VERSION="${KANIDM_VERSION}"
fi

CLI_VERSION_LINE="$(kanidm_cli_version_line "${BIN}")"
echo "Installed kanidm CLI: ${CLI_VERSION_LINE}"

want_mm="$(echo "${KANIDM_VERSION}" | awk -F. '{print $1"."$2}')"
got_mm="$(cli_major_minor_from_line "${CLI_VERSION_LINE}" || true)"

if [[ -z "${got_mm}" || "${got_mm}" != "${want_mm}" ]]; then
  echo "ERROR: kanidm CLI major.minor is ${got_mm:-unknown}; server under test is ${want_mm} (${KANIDM_VERSION})." >&2
  exit 1
fi

if ! echo "${CLI_VERSION_LINE}" | grep -qF "${KANIDM_VERSION}"; then
  echo "ERROR: kanidm CLI does not report version ${KANIDM_VERSION}: ${CLI_VERSION_LINE}" >&2
  exit 1
fi

if [[ -n "${GITHUB_ENV:-}" ]]; then
  echo "KANIDM_EXEC=${BIN}" >> "${GITHUB_ENV}"
  echo "KANIDM_CLI_VERSION=${KANIDM_VERSION}" >> "${GITHUB_ENV}"
  echo "KANIDM_CLI_SOURCE=${INSTALL_SOURCE}" >> "${GITHUB_ENV}"
fi

echo "kanidm CLI ${KANIDM_VERSION} (${INSTALL_SOURCE}) installed at ${BIN}"
