#!/usr/bin/env bash
# Bring up a complete local development stack with seeded data:
# Docker infra (Postgres, ClickHouse, Redis, MinIO), the migration and client
# tools the database scripts need, migrations, seed data and the built
# workspace packages that `pnpm run dev` imports.
#
# Safe to rerun: nothing is reset or dropped, and seeding runs only while the
# seed user does not exist yet. Use `pnpm run dx` to wipe and reseed instead.
#
# Usage: bash scripts/agents/setup-local-stack.sh [--start]
#   --start  run `pnpm run dev` (web :3000, worker :3030) when setup is done

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

start_dev=false
[ "${1:-}" = "--start" ] && start_dev=true

log() { printf '\n==> %s\n' "$*"; }

as_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

ensure_docker() {
  if docker info >/dev/null 2>&1; then
    return 0
  fi
  log "Starting the Docker daemon"
  if command -v systemctl >/dev/null 2>&1 && systemctl list-units >/dev/null 2>&1; then
    as_root systemctl start docker || true
  elif command -v service >/dev/null 2>&1 && [ -x /etc/init.d/docker ]; then
    as_root service docker start || true
  fi
  # Containers without an init system: run dockerd directly.
  if ! docker info >/dev/null 2>&1 && command -v dockerd >/dev/null 2>&1; then
    as_root sh -c 'nohup dockerd >/tmp/dockerd.log 2>&1 &'
  fi
  for _ in $(seq 1 60); do
    docker info >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "Docker is not reachable. Start Docker Desktop or dockerd and rerun." >&2
  exit 1
}

ensure_golang_migrate() {
  command -v migrate >/dev/null 2>&1 && return 0
  log "Installing golang-migrate (ClickHouse migrations)"
  if [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "x86_64" ]; then
    bash scripts/ci/install-golang-migrate.sh
  elif command -v brew >/dev/null 2>&1; then
    brew install golang-migrate
  else
    echo "Install golang-migrate: https://github.com/golang-migrate/migrate" >&2
    exit 1
  fi
}

ensure_clickhouse_client() {
  command -v clickhouse >/dev/null 2>&1 && return 0
  log "Installing the ClickHouse client (used by ch:dev-tables)"
  if command -v brew >/dev/null 2>&1 && [ "$(uname -s)" = "Darwin" ]; then
    brew install --cask clickhouse
    return 0
  fi
  local tmpdir
  tmpdir="$(mktemp -d)"
  (cd "$tmpdir" && curl -fsSL https://clickhouse.com/ | sh >/dev/null)
  if as_root install -m 0755 "$tmpdir/clickhouse" /usr/local/bin/clickhouse; then
    :
  else
    mkdir -p "$HOME/.local/bin"
    install -m 0755 "$tmpdir/clickhouse" "$HOME/.local/bin/clickhouse"
    export PATH="$HOME/.local/bin:$PATH"
  fi
  rm -rf "$tmpdir"
}

seed_user_exists() {
  docker compose -f docker-compose.dev.yml exec -T postgres \
    psql -U postgres -d postgres -Atc \
    "select 1 from users where email = 'demo@langfuse.com'" 2>/dev/null |
    grep -q 1
}

log "Installing dependencies and env files"
bash scripts/agents/setup.sh

ensure_docker
ensure_golang_migrate
ensure_clickhouse_client

log "Starting infrastructure containers"
pnpm run infra:dev:up

log "Applying Postgres and ClickHouse migrations"
pnpm --filter=shared run db:deploy
pnpm --filter=shared run ch:up

if seed_user_exists; then
  log "Seed data already present; skipping seeding"
else
  log "Seeding Postgres and ClickHouse"
  pnpm --filter=shared run ch:seed
  pnpm --filter=shared run ch:dev-tables
  pnpm --filter=shared run db:seed:examples
fi

# web and worker import the compiled `dist` of these packages; building them
# first avoids "Cannot find module '@langfuse/shared'" on the first dev start.
log "Building workspace packages used by web and worker"
pnpm exec turbo run build --filter=@langfuse/shared --filter=@langfuse/ee \
  --output-logs errors-only

cat <<'EOF'

Local stack is ready.
  Start:   pnpm run dev   (web http://localhost:3000, worker http://localhost:3030)
  Sign in: demo@langfuse.com / password
  Data:    pnpm run seed -- list   (add scenario data)
EOF

if [ "$start_dev" = true ]; then
  exec pnpm run dev
fi
