#!/usr/bin/env bash
# End-to-end test of the "dependency directories in dev" guidance:
# scripts/deps-guard.sh, scripts/audit_compose.py and the VOLUME check of
# scripts/audit_dockerfile.py, against real containers.
#
# Maintainer tool; not installed with the skill. Needs Docker and network
# access (it pulls node:22-alpine, python:3.12-slim, ghcr.io/astral-sh/uv:0.9
# and docker:29-dind).
#
# Everything runs inside a throwaway Docker-in-Docker daemon whose storage is a
# tmpfs, so the test creates no volume, image or container on the host daemon
# that outlives it -- the test is about volumes piling up, and it must not be
# one more source of them.
#
# Usage:  tools/test-volumes.sh            # exit status = number of failures
set -uo pipefail

if [ "${1:-}" != "--inner" ]; then
  REPO=$(cd "$(dirname "$0")/.." && pwd)
  NAME="dskill-test-volumes-$$"
  docker run -d --rm --privileged --name "$NAME" \
    --tmpfs /var/lib/docker:exec,size=6g \
    -v "$REPO:/repo:ro" docker:29-dind >/dev/null || exit 1
  trap 'docker rm -f "$NAME" >/dev/null 2>&1' EXIT
  for _ in $(seq 60); do docker exec "$NAME" docker info >/dev/null 2>&1 && break; sleep 1; done
  docker exec "$NAME" sh -c 'apk add -q bash python3 >/dev/null' || exit 1
  docker exec "$NAME" bash /repo/tools/test-volumes.sh --inner
  exit $?
fi

# ---------------------------------------------------------------- inner part
FAIL=0
pass() { echo "  ok   $*"; }
fail() { echo "  FAIL $*"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
nvol() { docker volume ls -q | wc -l; }
# wait_log <compose dir> <service> <pattern> <seconds>
wait_log() {
  for _ in $(seq "$4"); do
    (cd "$1" && docker compose logs --no-log-prefix "$2" 2>&1) | grep -q "$3" && return 0
    sleep 1
  done
  return 1
}
count_log() { (cd "$1" && docker compose logs --no-log-prefix 2>&1) | grep -c "$2"; }

W=$(mktemp -d)
for img in node:22-alpine python:3.12-slim ghcr.io/astral-sh/uv:0.9 ghcr.io/astral-sh/uv:0.9-python3.12-bookworm-slim; do
  docker pull -q "$img" >/dev/null || { echo "cannot pull $img"; exit 1; }
done

echo "== A. control: an anonymous volume leaks one volume per down/up"
mkdir -p "$W/anon" && cd "$W/anon"
cat > compose.yaml <<'EOF'
name: anon
services:
  a: {image: "node:22-alpine", command: sleep 600, volumes: ["/app/node_modules"]}
EOF
v0=$(nvol)
for _ in 1 2 3; do docker compose up -d >/dev/null 2>&1; docker compose down >/dev/null 2>&1; done
check "3 cycles left 3 orphaned anonymous volumes" '[ $(( $(nvol) - v0 )) -eq 3 ]'
python3 /repo/scripts/audit_compose.py --no-images >out.txt; rc=$?
check "audit_compose flags anon-volume" 'grep -q "(anon-volume)" out.txt && [ $rc -gt 0 ]'
docker volume prune -f >/dev/null

echo "== B. Node: named node_modules volume + deps-guard, two services share it"
mkdir -p "$W/node/docker" && cd "$W/node"
cp /repo/scripts/deps-guard.sh docker/
echo '{"name":"fx","version":"1.0.0","private":true,"dependencies":{"ms":"2.1.3"}}' > package.json
echo "console.log('ms version', require('ms/package.json').version); setInterval(() => {}, 1e9);" > index.js
relock() { docker run --rm -v "$PWD:/app" -w /app node:22-alpine \
  sh -c "sed -i 's/\"ms\":\"[0-9.]*\"/\"ms\":\"$1\"/' package.json && npm install --package-lock-only --no-audit --no-fund" >/dev/null 2>&1; }
relock 2.1.3
cat > Dockerfile <<'EOF'
# syntax=docker/dockerfile:1
FROM node:22-alpine AS deps
WORKDIR /app
COPY --chmod=0755 docker/deps-guard.sh /usr/local/bin/deps-guard.sh
ENV DEPS_DIR=/app/node_modules \
    DEPS_LOCKFILES="package.json package-lock.json" \
    DEPS_INSTALL="npm ci --no-audit --no-fund" \
    DEPS_FINGERPRINT="node --version"
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm deps-guard.sh true

FROM deps AS dev
ENTRYPOINT ["deps-guard.sh"]
CMD ["node", "index.js"]
EOF
cat > compose.yaml <<'EOF'
name: fxnode
x-dev: &dev
  build: {context: ., target: dev}
  init: true
  restart: unless-stopped
  environment: {DEPS_WATCH: "2"}
  volumes: ["./:/app", "node_modules:/app/node_modules"]
services:
  app: *dev
  worker: *dev
volumes:
  node_modules: {}
EOF
docker compose up -d --build >/dev/null 2>&1
check "first start serves the image's install (ms 2.1.3)" 'wait_log . app "ms version 2.1.3" 30'
check "first start does not reinstall" '[ $(count_log . "dependencies differ") -eq 0 ]'
for _ in 1 2 3; do docker compose down >/dev/null 2>&1; docker compose up -d >/dev/null 2>&1; done
check "3 down/up cycles: only the one named volume exists" '[ "$(docker volume ls -q)" = "fxnode_node_modules" ]'
python3 /repo/scripts/audit_compose.py >out.txt; rc=$?
check "audit_compose is clean on this layout" '[ $rc -eq 0 ]' || cat out.txt
wait_log . app "ms version 2.1.3" 30
before=$(count_log . "dependencies installed")
relock 2.1.2   # the lockfile changes under a running stack; nobody restarts anything
check "running app picks up the new lockfile by itself (ms 2.1.2)" 'wait_log . app "ms version 2.1.2" 90'
check "worker too" 'wait_log . worker "ms version 2.1.2" 60'
sleep 3
check "the shared volume was installed exactly once (flock)" '[ $(( $(count_log . "dependencies installed") - before )) -eq 1 ]'
docker compose restart >/dev/null 2>&1; sleep 3
check "a plain restart with an unchanged lockfile does not reinstall" '[ $(( $(count_log . "dependencies installed") - before )) -eq 1 ]'
relock 2.1.1; docker compose up -d --build >/dev/null 2>&1
check "rebuilt image + old volume: guard reinstalls (ms 2.1.1)" 'wait_log . app "ms version 2.1.1" 90'
docker compose down >/dev/null 2>&1
check "still only the one named volume" '[ "$(docker volume ls -q)" = "fxnode_node_modules" ]'
docker volume rm fxnode_node_modules >/dev/null

echo "== C. Python/uv: venv outside the bind mount, no volume at all"
mkdir -p "$W/py/docker" && cd "$W/py"
cp /repo/scripts/deps-guard.sh docker/
printf '[project]\nname = "fx"\nversion = "0.1.0"\nrequires-python = ">=3.12"\ndependencies = ["six==1.17.0"]\n' > pyproject.toml
echo 'import six, time; print("six version", six.__version__, flush=True); time.sleep(10**6)' > app.py
pylock() { docker run --rm -v "$PWD:/app" -w /app ghcr.io/astral-sh/uv:0.9-python3.12-bookworm-slim uv lock -q >/dev/null 2>&1; }
pylock
cat > Dockerfile <<'EOF'
# syntax=docker/dockerfile:1
FROM python:3.12-slim AS deps
COPY --from=ghcr.io/astral-sh/uv:0.9 /uv /usr/local/bin/uv
WORKDIR /app
COPY --chmod=0755 docker/deps-guard.sh /usr/local/bin/deps-guard.sh
ENV UV_PROJECT_ENVIRONMENT=/opt/venv PATH=/opt/venv/bin:$PATH UV_LINK_MODE=copy \
    DEPS_DIR=/opt/venv \
    DEPS_LOCKFILES="pyproject.toml uv.lock" \
    DEPS_INSTALL="uv sync --locked --no-install-project" \
    DEPS_FINGERPRINT="python -VV"
COPY pyproject.toml uv.lock ./
RUN --mount=type=cache,target=/root/.cache/uv deps-guard.sh true

FROM deps AS dev
ENTRYPOINT ["deps-guard.sh"]
CMD ["python", "app.py"]
EOF
cat > compose.yaml <<'EOF'
name: fxpy
services:
  app:
    build: {context: ., target: dev}
    init: true
    restart: unless-stopped
    environment: {DEPS_WATCH: "2"}
    volumes: ["./:/app"]
EOF
v0=$(nvol)
docker compose up -d --build >/dev/null 2>&1
check "first start (six 1.17.0)" 'wait_log . app "six version 1.17.0" 30'
for _ in 1 2 3; do docker compose down >/dev/null 2>&1; docker compose up -d >/dev/null 2>&1; done
check "3 down/up cycles created no volume" '[ $(nvol) -eq $v0 ]'
python3 /repo/scripts/audit_compose.py >out.txt; rc=$?
check "audit_compose is clean (no venv-in-bind-mount)" '[ $rc -eq 0 ] && ! grep -q venv-in-bind-mount out.txt' || cat out.txt
sed -i 's/six==1.17.0/six==1.16.0/' pyproject.toml; pylock
check "running app picks up the new lockfile by itself (six 1.16.0)" 'wait_log . app "six version 1.16.0" 90'
check "the host tree got no .venv" '[ ! -e .venv ]'
docker compose down >/dev/null 2>&1

echo "== D. audit_compose catches the leaks and the stale layouts"
mkdir -p "$W/bad/src" && cd "$W/bad"
echo '{}' > package.json; echo '{}' > composer.json
cat > compose.yaml <<'EOF'
name: bad
services:
  web:
    image: node:22-alpine
    working_dir: /app
    volumes: ["./:/app"]
    develop: {watch: [{path: ./src, action: sync, target: /app/src}]}
  php:
    image: php:8.3-cli-alpine
    command: php artisan serve
    volumes: ["./:/var/www", "vendor:/var/www/vendor"]
  db:
    image: postgres:17-alpine
volumes: {vendor: {}}
EOF
docker pull -q postgres:17-alpine >/dev/null; docker pull -q php:8.3-cli-alpine >/dev/null
python3 /repo/scripts/audit_compose.py >out.txt
for id in "db (image-volume-uncovered)" "web (deps-shadowed)" "web (watch-overlap)" "php (deps-volume-unguarded)"; do
  check "flags $id" 'grep -qF "$id" out.txt'
done
check "no node_modules finding on the PHP service (runtime-aware)" '! grep -q "php (deps-shadowed).*node_modules" out.txt'

mkdir -p "$W/pip" && cd "$W/pip"
echo 'flask==3.0.0' > requirements.txt; touch pyproject.toml
printf 'name: pip\nservices:\n  api: {image: "python:3.12-slim", command: python app.py, volumes: ["./:/app"]}\n' > compose.yaml
python3 /repo/scripts/audit_compose.py >out.txt
check "no venv finding for a system-pip project (no uv.lock, no .venv)" '! grep -q venv-in-bind-mount out.txt'
mkdir .venv; python3 /repo/scripts/audit_compose.py >out.txt
check "venv finding once a .venv exists in the tree" 'grep -q venv-in-bind-mount out.txt'

echo "== E. audit_dockerfile flags VOLUME"
printf 'FROM alpine:3.22\nVOLUME /data\n' > "$W/Dockerfile"
python3 /repo/scripts/audit_dockerfile.py "$W/Dockerfile" >out.txt
check "volume-instruction" 'grep -q "(volume-instruction)" out.txt'

echo
echo "$FAIL failure(s)"
exit "$FAIL"
