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

# Prints the newest server version in the release channel.
fetch_latest_version() {
  curl --silent --show-error --fail --max-time 30 "$RELEASE_INFO_URL" \
    | jq --raw-output --arg channel "$RELEASE_CHANNEL" '.versions[$channel][0].version'
}

main() {
  local api_key="${1:-}"

  if [[ -z "$api_key" ]]; then
    echo "Usage: $0 <api_key>" >&2
    exit 1
  fi

  echo "Checking installation key..."
  fetch_credentials "$api_key"

  echo "Resolving latest $RELEASE_CHANNEL server version..."
  fetch_latest_version
}

main "$@"
