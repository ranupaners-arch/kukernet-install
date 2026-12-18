#!/usr/bin/env bash
# KukerNet installer for a fresh Linux server (Ubuntu/Debian recommended).
#
#   Install:  curl -fsSL https://raw.githubusercontent.com/ranupaners-arch/kukernet-install/main/install.sh | sudo bash
#   Uninstall: curl -fsSL https://raw.githubusercontent.com/ranupaners-arch/kukernet-install/main/install.sh | sudo bash -s uninstall [--yes]
#   Update:   curl -fsSL https://raw.githubusercontent.com/ranupaners-arch/kukernet-install/main/install.sh | sudo bash -s update [vX.Y.Z]
#
# The public copy lives in ranupaners-arch/kukernet-install; keep it in sync with this file.
# Detailed output of every step goes to /var/log/kukernet-install.log.
#
# Optional environment variables:
#   KUKERNET_IMAGE           Panel image repository without tag (default ghcr.io/ranupaners-arch/kukernet)
#   KUKERNET_AGENT_IMAGE     Agent image repository without tag (default ghcr.io/ranupaners-arch/kukernet-agent)
#   KUKERNET_VERSION         Image tag to install (default latest)
#   REGISTRY_USERNAME        Registry user for private images (GitHub user for ghcr.io)
#   REGISTRY_TOKEN           Registry token (GitHub PAT with read:packages for ghcr.io)
#   ADVERTISE_ADDR           Swarm advertise address (default: private IP of this server)
#   KUKERNET_PORT            Panel port (default 3000)
set -euo pipefail

KUKERNET_IMAGE="${KUKERNET_IMAGE:-ghcr.io/ranupaners-arch/kukernet}"
KUKERNET_AGENT_IMAGE="${KUKERNET_AGENT_IMAGE:-ghcr.io/ranupaners-arch/kukernet-agent}"
KUKERNET_VERSION="${KUKERNET_VERSION:-latest}"
KUKERNET_PORT="${KUKERNET_PORT:-3000}"
TRAEFIK_VERSION="${TRAEFIK_VERSION:-3.8.0}"
POSTGRES_IMAGE="postgres:16"
BASE_PATH="/etc/kukernet"
NETWORK="kukernet-network"
LOG_FILE="/var/log/kukernet-install.log"

STEP=0
TOTAL_STEPS=6

fail() {
	printf '\n\033[1;31m✗ %s\033[0m\n' "$*" >&2
	if [ -s "$LOG_FILE" ]; then
		printf '\nLast lines of %s:\n' "$LOG_FILE" >&2
		tail -n 15 "$LOG_FILE" >&2
	fi
	exit 1
}

step() {
	STEP=$((STEP + 1))
	printf '\033[1;34m[%d/%d]\033[0m %s\n' "$STEP" "$TOTAL_STEPS" "$*"
	printf '\n===== [%d/%d] %s =====\n' "$STEP" "$TOTAL_STEPS" "$*" >>"$LOG_FILE"
}

# Runs a command with its output in the log file only.
quiet() {
	"$@" >>"$LOG_FILE" 2>&1 || fail "Failed: $*"
}

require_root() {
	[ "$(id -u)" = "0" ] || { echo "Run as root (sudo)." >&2; exit 1; }
	[ "$(uname -s)" = "Linux" ] || { echo "KukerNet only runs on Linux." >&2; exit 1; }
	if [ -f /.dockerenv ]; then
		echo "Run this on the host, not inside a container." >&2
		exit 1
	fi
	: >"$LOG_FILE"
}

port_in_use() {
	ss -ltnH "sport = :$1" 2>/dev/null | grep -q . ||
		ss -lunH "sport = :$1" 2>/dev/null | grep -q .
}

registry_host() {
	local first="${1%%/*}"
	case "$first" in
	*.* | *:* | localhost) echo "$first" ;;
	*) echo "docker.io" ;;
	esac
}

registry_login() {
	if [ -n "${REGISTRY_USERNAME:-}" ] && [ -n "${REGISTRY_TOKEN:-}" ]; then
		printf '%s' "$REGISTRY_TOKEN" |
			quiet docker login "$(registry_host "$KUKERNET_IMAGE")" -u "$REGISTRY_USERNAME" --password-stdin
	fi
}

private_ip() {
	ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}'
}

create_secret() {
	if ! docker secret inspect "$1" >/dev/null 2>&1; then
		openssl rand -hex 32 | quiet docker secret create "$1" -
	fi
}

apt_install() {
	quiet apt-get update -y
	DEBIAN_FRONTEND=noninteractive quiet apt-get install -y "$@"
}

install() {
	require_root
	printf '\n\033[1mKukerNet installer\033[0m\n\n'

	step "Checking the server"
	# A re-run on an existing install keeps its ports, so only fresh installs are checked.
	if ! docker service inspect kukernet >/dev/null 2>&1; then
		for port in 80 443 "$KUKERNET_PORT"; do
			if port_in_use "$port"; then
				fail "Port ${port} is already in use. KukerNet needs ports 80, 443 and ${KUKERNET_PORT}."
			fi
		done
	fi
	command -v curl >/dev/null 2>&1 || apt_install curl
	command -v openssl >/dev/null 2>&1 || apt_install openssl
	local addr="${ADVERTISE_ADDR:-$(private_ip)}"
	[ -n "$addr" ] || fail "Could not detect an IP address. Set ADVERTISE_ADDR."

	step "Installing Docker"
	if ! command -v docker >/dev/null 2>&1; then
		curl -fsSL https://get.docker.com -o /tmp/get-docker.sh || fail "Could not download the Docker installer."
		quiet sh /tmp/get-docker.sh
		rm -f /tmp/get-docker.sh
		quiet systemctl enable --now docker
	fi

	step "Preparing Docker Swarm and network"
	if [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" != "active" ]; then
		quiet docker swarm init --advertise-addr "$addr"
	fi
	if ! docker network inspect "$NETWORK" >/dev/null 2>&1; then
		quiet docker network create --driver overlay --attachable "$NETWORK"
	fi
	mkdir -p "$BASE_PATH" /root/.docker
	chmod 777 "$BASE_PATH"
	create_secret kukernet_postgres_password
	create_secret kukernet_auth_secret

	step "Downloading images (this can take a few minutes)"
	registry_login
	quiet docker pull "$POSTGRES_IMAGE"
	quiet docker pull "traefik:v${TRAEFIK_VERSION}"
	quiet docker pull "${KUKERNET_IMAGE}:${KUKERNET_VERSION}"
	docker pull "${KUKERNET_AGENT_IMAGE}:latest" >>"$LOG_FILE" 2>&1 ||
		echo "      Agent image not available; monitoring stays off until it is."

	step "Starting KukerNet"
	if ! docker service inspect kukernet-postgres >/dev/null 2>&1; then
		quiet docker service create --detach \
			--name kukernet-postgres \
			--constraint 'node.role==manager' \
			--network "$NETWORK" \
			--env POSTGRES_USER=kukernet \
			--env POSTGRES_DB=kukernet \
			--env POSTGRES_PASSWORD_FILE=/run/secrets/postgres_password \
			--secret source=kukernet_postgres_password,target=/run/secrets/postgres_password \
			--mount type=volume,source=kukernet-postgres,target=/var/lib/postgresql/data \
			"$POSTGRES_IMAGE"
	fi
	if ! docker service inspect kukernet >/dev/null 2>&1; then
		quiet docker service create --detach --with-registry-auth \
			--name kukernet \
			--replicas 1 \
			--network "$NETWORK" \
			--constraint 'node.role==manager' \
			--mount type=bind,source=/var/run/docker.sock,target=/var/run/docker.sock \
			--mount type=bind,source="$BASE_PATH",target="$BASE_PATH" \
			--mount type=bind,source=/root/.docker,target=/root/.docker \
			--secret source=kukernet_postgres_password,target=/run/secrets/postgres_password \
			--secret source=kukernet_auth_secret,target=/run/secrets/auth_secret \
			--publish "published=${KUKERNET_PORT},target=3000,mode=host" \
			--update-parallelism 1 \
			--update-order stop-first \
			--env ADVERTISE_ADDR="$addr" \
			--env POSTGRES_PASSWORD_FILE=/run/secrets/postgres_password \
			--env BETTER_AUTH_SECRET_FILE=/run/secrets/auth_secret \
			--env APP_IMAGE="$KUKERNET_IMAGE" \
			--env AGENT_IMAGE="${KUKERNET_AGENT_IMAGE}:latest" \
			"${KUKERNET_IMAGE}:${KUKERNET_VERSION}"
	fi

	step "Starting Traefik"
	# The panel writes traefik.yml on its first start; Traefik needs that file.
	for _ in $(seq 1 90); do
		[ -f "$BASE_PATH/traefik/traefik.yml" ] && break
		sleep 2
	done
	if [ ! -f "$BASE_PATH/traefik/traefik.yml" ]; then
		docker service logs --tail 30 kukernet >>"$LOG_FILE" 2>&1 || true
		fail "KukerNet did not start. Check: docker service logs kukernet"
	fi
	if ! docker container inspect kukernet-traefik >/dev/null 2>&1; then
		quiet docker run -d \
			--name kukernet-traefik \
			--restart always \
			--network "$NETWORK" \
			-v "$BASE_PATH/traefik/traefik.yml:/etc/traefik/traefik.yml" \
			-v "$BASE_PATH/traefik/dynamic:$BASE_PATH/traefik/dynamic" \
			-v /var/run/docker.sock:/var/run/docker.sock \
			-p 80:80/tcp -p 443:443/tcp -p 443:443/udp \
			"traefik:v${TRAEFIK_VERSION}"
	fi

	local public_ip
	public_ip="$(curl -4fs --max-time 5 https://ifconfig.io 2>/dev/null || echo "$addr")"
	printf '\n\033[1;32m✓ KukerNet is installed.\033[0m\n'
	printf '  Open http://%s:%s to create the owner account.\n' "$public_ip" "$KUKERNET_PORT"
	printf '  Install log: %s\n\n' "$LOG_FILE"
}

update() {
	require_root
	TOTAL_STEPS=2
	local version="${1:-latest}"
	step "Downloading ${KUKERNET_IMAGE}:${version}"
	registry_login
	quiet docker pull "${KUKERNET_IMAGE}:${version}"
	step "Restarting KukerNet"
	quiet docker service update --force --with-registry-auth --image "${KUKERNET_IMAGE}:${version}" kukernet
	printf '\n\033[1;32m✓ KukerNet updated to %s.\033[0m\n\n' "$version"
}

uninstall() {
	require_root
	TOTAL_STEPS=3
	printf '\n\033[1;31mThis deletes KukerNet, every app deployed with it, its database, all unused Docker volumes and %s.\033[0m\n' "$BASE_PATH"
	printf 'Docker itself stays installed. Type "hapus" to continue: '
	local answer=""
	if [ "${1:-}" = "--yes" ]; then
		answer="hapus"
		echo "--yes given"
	else
		read -r answer </dev/tty || true
	fi
	[ "$answer" = "hapus" ] || { echo "Cancelled. To skip this question run: ... | bash -s uninstall --yes"; exit 1; }

	step "Removing services and containers"
	docker service ls -q 2>/dev/null | xargs -r docker service rm >>"$LOG_FILE" 2>&1 || true
	docker rm -f kukernet-traefik >>"$LOG_FILE" 2>&1 || true
	# Swarm tasks take a moment to stop before their networks and volumes can go.
	sleep 10
	docker ps -aq --filter "label=com.docker.swarm.service.name" | xargs -r docker rm -f >>"$LOG_FILE" 2>&1 || true
	docker ps -aq --filter "label=com.docker.compose.project" | xargs -r docker rm -f >>"$LOG_FILE" 2>&1 || true

	step "Removing secrets, networks and volumes"
	docker secret ls -q 2>/dev/null | xargs -r docker secret rm >>"$LOG_FILE" 2>&1 || true
	docker swarm leave --force >>"$LOG_FILE" 2>&1 || true
	docker network prune -f >>"$LOG_FILE" 2>&1 || true
	docker volume prune -af >>"$LOG_FILE" 2>&1 || true

	step "Removing files"
	rm -rf "$BASE_PATH"
	printf '\n\033[1;32m✓ KukerNet removed.\033[0m\n\n'
}

case "${1:-install}" in
install) install ;;
update) update "${2:-latest}" ;;
uninstall) uninstall "${2:-}" ;;
*) echo "Usage: install.sh [install|update [version]|uninstall]" >&2; exit 1 ;;
esac
