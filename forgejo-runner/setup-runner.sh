#!/bin/bash
#
# Sets up a Forgejo Runner with rootless podman on an Ubuntu PC, registered
# to one repository, to run the kernel-builder jobs in
# .forgejo/workflows/build-kernel.yml.
#
# Run from this directory as a user with sudo:
#   ./setup-runner.sh
# It asks for the repository's runner registration token
# (repo Settings -> Actions -> Runners -> Create new runner).
#
# Environment overrides:
#   FORGEJO_URL     Forgejo instance (default https://forgejo.noizy.au)
#   BUILD_DIR       Host directory for cached kernel trees, about 150 GB free
#                   (default /home/runner/kernel-build)
#   RUNNER_NAME     Runner name shown in Forgejo (default: <hostname>-kernel-builder)
#   RUNNER_VERSION  forgejo-runner release (default 13.3.0)

set -euo pipefail

readonly FORGEJO_URL="${FORGEJO_URL:-https://forgejo.noizy.au}"
readonly BUILD_DIR="${BUILD_DIR:-/home/runner/kernel-build}"
readonly RUNNER_NAME="${RUNNER_NAME:-$(hostname -s)-kernel-builder}"
readonly RUNNER_VERSION="${RUNNER_VERSION:-13.3.0}"
readonly RUNNER_USER='runner'
readonly RUNNER_HOME="/home/${RUNNER_USER}"
readonly RUNNER_BIN='/usr/local/bin/forgejo-runner'
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

#######################################
# Runs a command as the runner user from its home directory.
# Arguments:
#   Command and arguments.
#######################################
as_runner() {
  sudo -u "${RUNNER_USER}" -H bash -c 'cd ~ && "$@"' _ "$@"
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

install_config() {
  local dest="${RUNNER_HOME}/runner-config.yml"
  sed "s|@BUILD_DIR@|${BUILD_DIR}|g" "${SCRIPT_DIR}/runner-config.yml" \
    | sudo tee "${dest}" >/dev/null
  sudo chown "${RUNNER_USER}:${RUNNER_USER}" "${dest}"
  sudo chmod 0640 "${dest}"
}

register_runner() {
  local token

  if sudo test -f "${RUNNER_HOME}/.runner"; then
    echo "Runner already registered (${RUNNER_HOME}/.runner); skipping"
    return
  fi
  read -r -s -p "Repository runner registration token: " token
  echo
  if [[ -z "${token}" ]]; then
    err "No token given"
    exit 1
  fi
  as_runner "${RUNNER_BIN}" register --no-interactive \
    --config "${RUNNER_HOME}/runner-config.yml" \
    --instance "${FORGEJO_URL}" \
    --token "${token}" \
    --name "${RUNNER_NAME}" \
    --labels 'kernel-builder:docker://ghcr.io/catthehacker/ubuntu:act-24.04'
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
  register_runner
  install_service
  echo "Done. Logs: journalctl -u forgejo-runner.service -f"
}

main "$@"
