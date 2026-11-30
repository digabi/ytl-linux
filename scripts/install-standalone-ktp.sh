#!/usr/bin/env bash
#
# install-standalone-ktp.sh
#
# Installs and starts an Abitti 2 exam server (KTP) on a plain Ubuntu host,
# such as an EC2 instance.
#
# Usage:
#   sudo ./install-standalone-ktp.sh <api_key>
#
# Arguments:
#   api_key   Abitti 2 installation key

set -euo pipefail

CREDENTIALS_URL="https://koe.ylioppilastutkinto.fi/get-credentials"
RELEASE_INFO_URL="https://static.abitti.fi/naksu2/digabi2-versions-v2.json"
RELEASE_CHANNEL="prod"
COMPOSE_GENERATOR_URL="https://85t03rgks5.execute-api.eu-north-1.amazonaws.com/production/generate-docker-compose"
WORKDIR="/opt/ktp"

# Checks that dependencies are installed.
check_dependencies() {
  local missing=0
  for tool in curl jq docker; do
    if ! command -v "$tool" > /dev/null; then
      echo "ERROR: $tool is not installed" >&2
      missing=1
    fi
  done
  if ! docker compose version > /dev/null 2>&1; then
    echo "ERROR: docker compose plugin is not installed" >&2
    missing=1
  fi
  [[ $missing -eq 0 ]]
}

# Validates the installation key and prints the ECR credentials response.
fetch_credentials() {
  local api_key="$1"
  local response status body

  response=$(curl --silent --show-error --max-time 30 \
    --write-out '\n%{http_code}' \
    --header "X-API-Key: $api_key" \
    "$CREDENTIALS_URL")

  status=${response##*$'\n'}
  body=${response%$'\n'*}

  if [[ "$status" != "200" ]]; then
    echo "ERROR: get-credentials returned HTTP $status: $body" >&2
    return 1
  fi

  echo "$body"
}

# Logs docker in to the ECR registry using the credentials response.
login_to_ecr() {
  local credentials="$1"
  local username password endpoint

  username=$(jq --raw-output '.username' <<< "$credentials")
  password=$(jq --raw-output '.password' <<< "$credentials")
  endpoint=$(jq --raw-output '.endpoint' <<< "$credentials")

  docker login --username "$username" --password-stdin "$endpoint" <<< "$password"
}

# Prints the newest server version in the release channel.
fetch_latest_version() {
  curl --silent --show-error --fail --max-time 30 "$RELEASE_INFO_URL" \
    | jq --raw-output --arg channel "$RELEASE_CHANNEL" '.versions[$channel][0].version'
}

# Calls Compose Generator and writes $WORKDIR/compose.yml.
download_compose_file() {
  local api_key="$1"
  local version="$2"
  local status

  status=$(curl --silent --show-error --max-time 120 \
    --output "$WORKDIR/compose.yml" \
    --write-out '%{http_code}' \
    --request POST \
    --header "X-API-Key: $api_key" \
    --header "Content-Type: application/json" \
    --data "{\"releaseChannel\":\"$RELEASE_CHANNEL\",\"version\":\"$version\"}" \
    "$COMPOSE_GENERATOR_URL")

  if [[ "$status" != "200" ]]; then
    echo "ERROR: compose generator returned HTTP $status: $(cat "$WORKDIR/compose.yml")" >&2
    rm -f "$WORKDIR/compose.yml"
    return 1
  fi
}

main() {
  local api_key="${1:-}"

  if [[ -z "$api_key" ]]; then
    echo "Usage: $0 <api_key>" >&2
    exit 1
  fi

  if [[ $EUID -ne 0 ]]; then
    echo "ERROR: run as root (sudo), $WORKDIR is created under /opt" >&2
    exit 1
  fi

  check_dependencies
  mkdir -p "$WORKDIR"

  echo "Checking installation key..."
  local credentials
  credentials=$(fetch_credentials "$api_key")

  echo "Logging in to ECR..."
  login_to_ecr "$credentials"

  echo "Resolving latest $RELEASE_CHANNEL server version..."
  local version
  version=$(fetch_latest_version)
  echo "$version"

  echo "Downloading compose file for $version..."
  download_compose_file "$api_key" "$version"
  echo "Wrote $WORKDIR/compose.yml"
}

main "$@"
