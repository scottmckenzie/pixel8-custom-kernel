#!/bin/bash
#
# Sets up a Forgejo Runner with rootless podman on an Ubuntu PC, registered
# to one repository, to run the kernel-builder jobs in
# .forgejo/workflows/build-kernel.yml.
#
# Run from this directory as a user with sudo:
#   ./setup-runner.sh
# First create the runner in Forgejo (repo Settings -> Actions -> Runners ->
# Create new runner, named e.g. <hostname>-kernel-builder). The script asks
# for the UUID and token Forgejo shows, and writes them into the runner config.
#
# Environment overrides:
#   FORGEJO_URL     Forgejo instance (default https://forgejo.noizy.au)
#   BUILD_DIR       Host directory for cached kernel trees, about 150 GB free
#                   (default /home/runner/kernel-build)
#   RUNNER_VERSION  forgejo-runner release (default 13.3.0)

set -euo pipefail

readonly FORGEJO_URL="${FORGEJO_URL:-https://forgejo.noizy.au}"
readonly BUILD_DIR="${BUILD_DIR:-/home/runner/kernel-build}"
readonly RUNNER_VERSION="${RUNNER_VERSION:-13.3.0}"
readonly RUNNER_USER='runner'
readonly RUNNER_HOME="/home/${RUNNER_USER}"
readonly RUNNER_BIN='/usr/local/bin/forgejo-runner'
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

install_packages() {
  sudo apt-get update
  sudo apt-get install -y podman uidmap curl
}

create_user() {
  if id "${RUNNER_USER}" >/dev/null 2>&1; then
    echo "User ${RUNNER_USER} already exists"
  else
    # A normal (non-system) user gets /etc/subuid and /etc/subgid ranges,
    # which rootless podman needs.
    sudo useradd --create-home --shell /usr/sbin/nologin "${RUNNER_USER}"
  fi
  if ! grep -q "^${RUNNER_USER}:" /etc/subuid; then
    err "${RUNNER_USER} has no /etc/subuid range; rootless podman will not work"
    exit 1
  fi
  sudo install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" -m 0750 "${BUILD_DIR}"
}

install_runner() {
  local name="forgejo-runner-${RUNNER_VERSION}-linux-amd64"
  local url="https://code.forgejo.org/forgejo/runner/releases/download/v${RUNNER_VERSION}"
  local tmp
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand tmp now
  trap "rm -rf '${tmp}'" RETURN

  curl -fsSL -o "${tmp}/${name}" "${url}/${name}"
  curl -fsSL -o "${tmp}/${name}.sha256" "${url}/${name}.sha256"
  (cd "${tmp}" && sha256sum --check --strict "${name}.sha256")
  sudo install -m 0755 "${tmp}/${name}" "${RUNNER_BIN}"
  "${RUNNER_BIN}" --version
}

enable_podman_socket() {
  # Keep the runner user's systemd instance (and its podman socket) running
  # without a login session, so the runner starts at boot.
  sudo loginctl enable-linger "${RUNNER_USER}"
  sudo systemctl --user -M "${RUNNER_USER}@" enable --now podman.socket
}

#######################################
# Writes the runner config with this runner's connection to Forgejo.
# Reuses the UUID and token from an existing config, otherwise asks for
# the ones shown by Forgejo's "Create new runner".
#######################################
install_config() {
  local dest="${RUNNER_HOME}/runner-config.yml"
  local uuid=''
  local token=''

  if sudo test -f "${dest}"; then
    uuid="$(sudo sed -n 's/^ *uuid: *//p' "${dest}" | head -n 1)"
    token="$(sudo sed -n 's/^ *token: *//p' "${dest}" | head -n 1)"
  fi
  if [[ -n "${uuid}" && -n "${token}" ]]; then
    echo "Keeping the existing runner connection (UUID ${uuid})"
  else
    read -r -p "Runner UUID: " uuid
    read -r -s -p "Runner token: " token
    echo
    if [[ ! "${uuid}" =~ ^[0-9a-f-]{36}$ || ! "${token}" =~ ^[0-9a-f]{40}$ ]]; then
      err "Expected a 36-character UUID and a 40-character hex token"
      exit 1
    fi
  fi

  {
    sed "s|@BUILD_DIR@|${BUILD_DIR}|g" "${SCRIPT_DIR}/runner-config.yml"
    printf '\nserver:\n  connections:\n    forgejo:\n'
    printf '      url: %s\n      uuid: %s\n      token: %s\n' \
      "${FORGEJO_URL}" "${uuid}" "${token}"
  } | sudo tee "${dest}" >/dev/null
  sudo chown "${RUNNER_USER}:${RUNNER_USER}" "${dest}"
  # Holds the runner token.
  sudo chmod 0600 "${dest}"
}

install_service() {
  local uid
  uid="$(id -u "${RUNNER_USER}")"
  sed "s|@RUNNER_UID@|${uid}|g" "${SCRIPT_DIR}/forgejo-runner.service" \
    | sudo tee /etc/systemd/system/forgejo-runner.service >/dev/null
  sudo systemctl daemon-reload
  sudo systemctl enable --now forgejo-runner.service
  sudo systemctl --no-pager status forgejo-runner.service || true
}

main() {
  if [[ "$(uname -m)" != 'x86_64' ]]; then
    err "This script installs the linux-amd64 runner only"
    exit 1
  fi
  install_packages
  create_user
  install_runner
  enable_podman_socket
  install_config
  install_service
  echo "Done. Logs: journalctl -u forgejo-runner.service -f"
}

main "$@"
