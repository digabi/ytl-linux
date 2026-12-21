#!/usr/bin/env bash
#
# install-standalone-ktp.sh
#
# Installs and starts an Abitti 2 exam server (KTP) on a plain Ubuntu host,
# such as an EC2 instance.
#
# NOTE: Running this script removes any previous KTP installation including its 
# database (exam data), and prunes all unused docker containers, images, volumes 
# and networks on the host.
#
# Usage:
#   sudo ./install-standalone-ktp.sh [--prepare-only] <api_key|-> <host_ip> [test_release_tag] [always_pass_device_check]
#
# Use an empty tag for the latest production release.
# Use - to read the installation key from stdin. The exam domain will point to host_ip.
# --prepare-only still removes the previous installation. It writes the connection
# details to /opt/ktp/connection.json (root only) instead of starting the services.

set -euo pipefail

CREDENTIALS_URL="https://koe.ylioppilastutkinto.fi/get-credentials"
RELEASE_INFO_URL="https://static.abitti.fi/naksu2/digabi2-versions-v2.json"
RELEASE_CHANNEL="prod"
COMPOSE_GENERATOR_URL="https://85t03rgks5.execute-api.eu-north-1.amazonaws.com/production/generate-docker-compose"
TEST_S3_BUCKET_URL="https://static.abitti.fi/naksu2/docker-compose-common"
WORKDIR="/opt/ktp"
CERT_CREATOR_IMAGE="863419159770.dkr.ecr.eu-north-1.amazonaws.com/certificate-creator-prod:v2.0.0"
INVIGILATOR_USERNAME="valvoja"
HEALTH_TIMEOUT_SECONDS=300
REQUIRED_SERVICES=(ktpjs nginx)

# Check that dependencies are installed.
check_dependencies() {
  local missing=0
  for tool in curl jq openssl docker; do
    if ! command -v "$tool" > /dev/null; then
      echo "ERROR: $tool is not installed" >&2
      missing=1
    fi
  done
  if ! docker compose version > /dev/null 2>&1; then
    echo "ERROR: docker compose plugin is not installed" >&2
    missing=1
  fi
  if ! docker info > /dev/null 2>&1; then
    echo "ERROR: docker daemon is not running" >&2
    missing=1
  fi
  [[ $missing -eq 0 ]]
}

# Validate the installation key and prints the ECR credentials response.
fetch_credentials() {
  local api_key="$1"
  local response status body

  response=$(curl --silent --show-error --max-time 30 \
    --write-out '\n%{http_code}' \
    --header @- \
    "$CREDENTIALS_URL" <<< "X-API-Key: $api_key")

  status=${response##*$'\n'}
  body=${response%$'\n'*}

  if [[ "$status" != "200" ]]; then
    echo "ERROR: get-credentials returned HTTP $status: $body" >&2
    return 1
  fi

  echo "$body"
}

# Log docker in to the ECR registry using the credentials response.
login_to_ecr() {
  local credentials="$1"
  local username password endpoint

  username=$(jq --raw-output '.username' <<< "$credentials")
  password=$(jq --raw-output '.password' <<< "$credentials")
  endpoint=$(jq --raw-output '.endpoint' <<< "$credentials")

  docker login --username "$username" --password-stdin "$endpoint" <<< "$password"
}

# Print the newest server version in the release channel.
fetch_latest_version() {
  curl --silent --show-error --fail --max-time 30 "$RELEASE_INFO_URL" \
    | jq --raw-output --arg channel "$RELEASE_CHANNEL" '.versions[$channel][0].version'
}

# Call Compose Generator and write $WORKDIR/compose.yml.
download_release_compose_file() {
  local api_key="$1"
  local version="$2"
  local status

  status=$(curl --silent --show-error --max-time 120 \
    --output "$WORKDIR/compose.yml" \
    --write-out '%{http_code}' \
    --request POST \
    --header @- \
    --header "Content-Type: application/json" \
    --data "{\"releaseChannel\":\"$RELEASE_CHANNEL\",\"version\":\"$version\"}" \
    "$COMPOSE_GENERATOR_URL" <<< "X-API-Key: $api_key")

  if [[ "$status" != "200" ]]; then
    echo "ERROR: compose generator returned HTTP $status: $(cat "$WORKDIR/compose.yml")" >&2
    rm -f "$WORKDIR/compose.yml"
    return 1
  fi
}

# Test releases are public static files. Do not send the installation key.
download_test_compose_file() {
  local test_release_tag="$1"
  local output="$2"

  if ! curl --silent --show-error --fail --globoff --max-time 120 \
    --output "$output" "$TEST_S3_BUCKET_URL.$test_release_tag.yml"; then
    echo "ERROR: could not download test release $test_release_tag" >&2
    return 1
  fi

  # A shared Compose fragment alone does not specify the KTP images.
  if ! docker compose -f "$output" config --no-interpolate --format json |
    jq -e '.services | [.ktpjs, .nginx, .collector, .couchdb] | all(.[]; (.image // "") != "")' >/dev/null; then
    echo "ERROR: test release $test_release_tag is missing a complete KTP Compose configuration" >&2
    return 1
  fi
}

# Request an exam domain and its TLS certificate.
create_certificate() {
  local api_key="$1"
  local host_ip="$2"

  API_KEY="$api_key" docker run --rm \
    --env "HOST_IP=$host_ip" \
    --env API_KEY \
    --volume "$WORKDIR/certs:/certificate/certs" \
    "$CERT_CREATOR_IMAGE" >&2

  chmod 600 "$WORKDIR/certs/key.pem"
  cat "$WORKDIR/certs/domain.txt"
}

# Create the invigilator credentials.
create_invigilator_account() {
  local password digest

  password=$(openssl rand -hex 8)
  digest=$(printf '%s' "$password" | openssl dgst -sha1 -binary | openssl base64)

  echo "$INVIGILATOR_USERNAME:{SHA}$digest" > "$WORKDIR/ktp-jako/htpasswd"
  echo "$password"
}

# Write .env, which docker compose reads.
write_env_file() {
  local api_key="$1"
  local credentials="$2"
  local domain="$3"
  local capabilities
  local always_pass_device_check="$4"

  # Turn capabilities array into a comma-separated string.
  capabilities=$(jq --raw-output '[.capabilities[] | select(. != "none")] | join(",")' <<< "$credentials")

  # todo: MACHINE_ID & SCHOOL_NUMBER are missing from here. We might want to add them later for telemetry.
  cat > "$WORKDIR/.env" << EOF
HOST_NAME=$domain
COUCHDB_USER=admin
COUCHDB_PASSWORD=$(openssl rand -hex 32)
ALWAYS_PASS_DEVICE_CHECK=$always_pass_device_check
KTP_CAPABILITIES=$capabilities
INSTALLATION_API_KEY=$api_key
EOF
  chmod 600 "$WORKDIR/.env"
}

# Keep the password out of command arguments and the installation log.
write_connection_file() {
  local domain="$1" password="$2" version="$3"
  local file="$WORKDIR/connection.json"

  install -m 600 /dev/null "$file"
  jq --raw-input --arg domain "$domain" --arg username "$INVIGILATOR_USERNAME" --arg version "$version" \
    '{domain: $domain, username: $username, password: ., version: $version}' <<< "$password" > "$file"
}

# Remove containers, networks, volumes and images of a previous installation.
destroy_server() {
  if [[ -f "$WORKDIR/compose.yml" ]]; then
    docker compose --project-directory "$WORKDIR" down \
      --remove-orphans \
      --volumes \
      --rmi all
  fi

  # Prune any leftover stuff
  docker container prune --force
  docker network prune --force
  docker image prune --all --force
  docker volume prune --all --force
}

# Pull the images and start all services.
start_server() {
  docker compose --project-directory "$WORKDIR" up \
    --detach \
    --pull missing \
    --force-recreate \
    --remove-orphans \
    --renew-anon-volumes
}

# Wait until the required services are healthy.
wait_for_services() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS))
  local status

  while (( SECONDS < deadline )); do

    # Print the health of a compose service OR the container state (e.g. exited) for services without a healthcheck.
    status=$(docker compose --project-directory "$WORKDIR" ps --all --format json "${REQUIRED_SERVICES[@]}" \
      | jq --raw-output '"\(.Service): \(if .Health != "" then .Health else .State end)"')
    echo "$status"

    if grep --quiet --extended-regexp ': (exited|restarting|unhealthy)$' <<< "$status"; then
      echo "ERROR: a service failed" >&2
      return 1
    fi
    if [[ $(grep --count ': healthy$' <<< "$status") -eq ${#REQUIRED_SERVICES[@]} ]]; then
      return 0
    fi
    sleep 5
  done

  echo "ERROR: server not healthy after $HEALTH_TIMEOUT_SECONDS seconds" >&2
  return 1
}

main() {
  local prepare_only=false
  if [[ "${1:-}" == "--prepare-only" ]]; then
    prepare_only=true
    shift
  fi

  local api_key="${1:-}"
  local host_ip="${2:-}"
  local test_release_tag="${3:-}"
  local always_pass_device_check="${4:-false}"

  if [[ "$api_key" == "-" ]]; then
    IFS= read -r api_key || :
  fi

  # Before test releases, the third argument was the DeviceCheck flag.
  if [[ $# -eq 3 && ( "$test_release_tag" == true || "$test_release_tag" == false ) ]]; then
    always_pass_device_check=$test_release_tag
    test_release_tag=''
  fi

  if [[ -z "$api_key" || -z "$host_ip" || $# -gt 4 || ! "$always_pass_device_check" =~ ^(true|false)$ ]]; then
    echo "Usage: $0 [--prepare-only] <api_key|-> <host_ip> [test_release_tag] [always_pass_device_check]" >&2
    exit 1
  fi

  if [[ $EUID -ne 0 ]]; then
    echo "ERROR: run as root (sudo), $WORKDIR is created under /opt" >&2
    exit 1
  fi

  check_dependencies

  echo "Checking installation key..."
  local credentials
  credentials=$(fetch_credentials "$api_key")

  mkdir -p "$WORKDIR"/{certs,ktp-jako,logs,answers-backups,screen-recordings}

  # Validate the test release before removing the existing installation.
  local test_compose="$WORKDIR/compose.test.yml"
  if [[ -n "$test_release_tag" ]]; then
    download_test_compose_file "$test_release_tag" "$test_compose"
  fi

  echo "Removing previous installation (if any)..."
  destroy_server

  echo "Logging in to ECR..."
  login_to_ecr "$credentials"

  local version
  if [[ -z "$test_release_tag" ]]; then
    echo "Resolving latest $RELEASE_CHANNEL server version..."
    version=$(fetch_latest_version)
    echo "Downloading compose file for $version..."
    download_release_compose_file "$api_key" "$version"
  else
    version=$test_release_tag
    mv "$test_compose" "$WORKDIR/compose.yml"
  fi
  echo "Wrote $WORKDIR/compose.yml"

  echo "Creating exam domain and certificate for $host_ip..."
  local domain
  domain=$(create_certificate "$api_key" "$host_ip")
  echo "Exam domain: $domain"

  echo "Creating invigilator account..."
  local invigilator_password
  invigilator_password=$(create_invigilator_account)
  if [[ "$prepare_only" == false ]]; then
    echo "Invigilator login: $INVIGILATOR_USERNAME / $invigilator_password"
  fi

  echo "Writing server environment variables..."
  write_env_file "$api_key" "$credentials" "$domain" "$always_pass_device_check"
  echo "Wrote $WORKDIR/.env"

  if [[ "$prepare_only" == true ]]; then
    write_connection_file "$domain" "$invigilator_password" "$version"
    return
  fi

  echo "Starting server..."
  start_server

  echo "Waiting for server to become healthy..."
  wait_for_services

  cat << EOF

  Server is up.

  Candidate address:  ${domain%%.*}
  Invigilator view:  https://$domain/
  Invigilator login:        $INVIGILATOR_USERNAME / $invigilator_password
EOF
}

main "$@"
