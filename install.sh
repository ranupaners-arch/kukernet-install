#!/usr/bin/env bash
# KukerNet installer for a fresh Linux server (Ubuntu/Debian recommended).
#
#   Install:  curl -fsSL https://raw.githubusercontent.com/ranupaners-arch/kukernet-install/main/install.sh | sudo bash
#   Update:   curl -fsSL https://raw.githubusercontent.com/ranupaners-arch/kukernet-install/main/install.sh | sudo bash -s update [vX.Y.Z]
#
# The public copy lives in ranupaners-arch/kukernet-install; keep it in sync with this file.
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

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31mError:\033[0m %s\n' "$*" >&2; exit 1; }

require_root() {
	[ "$(id -u)" = "0" ] || fail "Run as root (sudo)."
	[ "$(uname -s)" = "Linux" ] || fail "KukerNet only runs on Linux."
	if [ -f /.dockerenv ]; then
		fail "Run this on the host, not inside a container."
	fi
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
		local host
		host="$(registry_host "$KUKERNET_IMAGE")"
		log "Logging in to ${host}"
		printf '%s' "$REGISTRY_TOKEN" | docker login "$host" -u "$REGISTRY_USERNAME" --password-stdin >/dev/null
	fi
}

private_ip() {
	ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}'
}

random_secret() { openssl rand -hex 32; }

create_secret() {
	local name="$1"
	if ! docker secret inspect "$name" >/dev/null 2>&1; then
		random_secret | docker secret create "$name" - >/dev/null
		log "Created docker secret ${name}"
	fi
}

install_docker() {
	if command -v docker >/dev/null 2>&1; then
		log "Docker already installed: $(docker --version)"
		return
	fi
	log "Installing Docker"
	command -v curl >/dev/null 2>&1 || { apt-get update -y && apt-get install -y curl; }
	curl -fsSL https://get.docker.com | sh
	systemctl enable --now docker
}

install() {
	require_root

	for port in 80 443 "$KUKERNET_PORT"; do
		if port_in_use "$port"; then
			fail "Port ${port} is already in use. KukerNet needs ports 80, 443 and ${KUKERNET_PORT}."
		fi
	done

	install_docker
	command -v openssl >/dev/null 2>&1 || { apt-get update -y && apt-get install -y openssl; }

	local addr="${ADVERTISE_ADDR:-$(private_ip)}"
	[ -n "$addr" ] || fail "Could not detect an IP address. Set ADVERTISE_ADDR."

	if [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" != "active" ]; then
		log "Initializing Docker Swarm on ${addr}"
		docker swarm init --advertise-addr "$addr" >/dev/null
	fi

	if ! docker network inspect "$NETWORK" >/dev/null 2>&1; then
		docker network create --driver overlay --attachable "$NETWORK" >/dev/null
		log "Created network ${NETWORK}"
	fi

	mkdir -p "$BASE_PATH" /root/.docker
	chmod 777 "$BASE_PATH"

	create_secret kukernet_postgres_password
	create_secret kukernet_auth_secret

	registry_login

	if ! docker service inspect kukernet-postgres >/dev/null 2>&1; then
		log "Starting kukernet-postgres"
		docker service create --detach \
			--name kukernet-postgres \
			--constraint 'node.role==manager' \
			--network "$NETWORK" \
			--env POSTGRES_USER=kukernet \
			--env POSTGRES_DB=kukernet \
			--env POSTGRES_PASSWORD_FILE=/run/secrets/postgres_password \
			--secret source=kukernet_postgres_password,target=/run/secrets/postgres_password \
			--mount type=volume,source=kukernet-postgres,target=/var/lib/postgresql/data \
			"$POSTGRES_IMAGE" >/dev/null
	fi

	log "Pulling ${KUKERNET_IMAGE}:${KUKERNET_VERSION}"
	docker pull "${KUKERNET_IMAGE}:${KUKERNET_VERSION}"
	docker pull "${KUKERNET_AGENT_IMAGE}:latest" || log "Agent image not pulled; monitoring stays off until it is available."

	if ! docker service inspect kukernet >/dev/null 2>&1; then
		log "Starting kukernet"
		docker service create --detach --with-registry-auth \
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
			"${KUKERNET_IMAGE}:${KUKERNET_VERSION}" >/dev/null
	fi

	# The panel writes traefik.yml on first start; Traefik needs it before it runs.
	log "Waiting for KukerNet to write the Traefik config"
	for _ in $(seq 1 90); do
		[ -f "$BASE_PATH/traefik/traefik.yml" ] && break
		sleep 2
	done
	[ -f "$BASE_PATH/traefik/traefik.yml" ] ||
		fail "KukerNet did not start. Check: docker service logs kukernet"

	if ! docker container inspect kukernet-traefik >/dev/null 2>&1; then
		log "Starting kukernet-traefik"
		docker run -d \
			--name kukernet-traefik \
			--restart always \
			--network "$NETWORK" \
			-v "$BASE_PATH/traefik/traefik.yml:/etc/traefik/traefik.yml" \
			-v "$BASE_PATH/traefik/dynamic:$BASE_PATH/traefik/dynamic" \
			-v /var/run/docker.sock:/var/run/docker.sock \
			-p 80:80/tcp -p 443:443/tcp -p 443:443/udp \
			"traefik:v${TRAEFIK_VERSION}" >/dev/null
	fi

	local public_ip
	public_ip="$(curl -4fs --max-time 5 https://ifconfig.io 2>/dev/null || echo "$addr")"
	log "KukerNet is starting. Open http://${public_ip}:${KUKERNET_PORT} to create the owner account."
}

update() {
	require_root
	local version="${1:-latest}"
	registry_login
	log "Updating kukernet to ${KUKERNET_IMAGE}:${version}"
	docker pull "${KUKERNET_IMAGE}:${version}"
	docker service update --force --with-registry-auth --image "${KUKERNET_IMAGE}:${version}" kukernet
}

case "${1:-install}" in
install) install ;;
update) update "${2:-latest}" ;;
*) fail "Usage: install.sh [install|update [version]]" ;;
esac
