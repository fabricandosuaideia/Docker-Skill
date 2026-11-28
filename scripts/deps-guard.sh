#!/bin/sh
# deps-guard.sh -- dev-container entrypoint that keeps installed dependencies
# in step with the lockfile, with nobody having to remember anything.
#
# Part of docker-image-playbook (scaffolding-from-zero.md, "Dependency
# directories in dev"). Copy it into the project (e.g. docker/deps-guard.sh)
# and use it as the ENTRYPOINT of the *dev* stage only. Production images bake
# their dependencies at build time and never need it.
#
# What it does, on every container start:
#   1. hashes the lockfile(s), the install command, and an optional toolchain
#      fingerprint (runtime version + CPU arch: native modules depend on both);
#   2. compares the hash with the stamp left inside DEPS_DIR by the last
#      successful install;
#   3. if they differ, runs DEPS_INSTALL, and writes the new stamp only if the
#      install succeeded; then
#   4. execs the container's command (so signals reach it -- PID 1 semantics).
#
# Unchanged lockfile -> a sub-second no-op. Changed lockfile (git pull, a
# teammate's commit, a manifest edit) -> reinstall on the next start, which is
# what the user wants. A failed install leaves no stamp, so the next start
# retries instead of running with half-installed dependencies.
#
# Configuration (ENV in the dev stage of the Dockerfile):
#   DEPS_DIR          where the installed dependencies live; the stamp goes
#                     here. Required.
#   DEPS_LOCKFILES    space-separated paths, relative to the working directory,
#                     whose content defines the dependency set. Required.
#   DEPS_INSTALL      the frozen/locked install command. Required.
#   DEPS_FINGERPRINT  optional shell command whose output joins the hash, e.g.
#                     "node --version" or "python -VV".
#   DEPS_WATCH        optional seconds between checks while the app runs; on a
#                     lockfile change the app is stopped so the restart policy
#                     brings it back through step 3. Needs `init: true` and
#                     `restart: unless-stopped` on the service.
#
# Run it once at build time (`RUN ... /usr/local/bin/deps-guard.sh true`) right
# after the install, so the image already carries a matching stamp and the
# first container start does not reinstall what the build just installed.
set -eu

: "${DEPS_DIR:?deps-guard: DEPS_DIR is not set}"
: "${DEPS_LOCKFILES:?deps-guard: DEPS_LOCKFILES is not set}"
: "${DEPS_INSTALL:?deps-guard: DEPS_INSTALL is not set}"

stamp="$DEPS_DIR/.deps-guard.sha256"

fingerprint() {
    for f in $DEPS_LOCKFILES; do
        if [ -f "$f" ]; then printf 'file %s\n' "$f"; cat "$f"; else printf 'missing %s\n' "$f"; fi
    done
    printf 'install %s\n' "$DEPS_INSTALL"
    if [ -n "${DEPS_FINGERPRINT:-}" ]; then sh -c "$DEPS_FINGERPRINT" 2>&1 || true; fi
    uname -m
}

want=$(fingerprint | sha256sum | cut -d' ' -f1)

if [ "$(cat "$stamp" 2>/dev/null || true)" != "$want" ]; then
    # Two services sharing one dependency volume must not install at the same
    # time. flock is in util-linux (Debian/Ubuntu images) and in BusyBox
    # (Alpine); without it, give each service its own volume. Only lock when
    # DEPS_DIR already exists (a volume mountpoint always does): creating it
    # here would hand the installer an empty directory, which some refuse
    # (uv: "not a valid Python environment").
    if [ -d "$DEPS_DIR" ] && command -v flock >/dev/null 2>&1; then
        exec 9>>"$DEPS_DIR/.deps-guard.lock"
        flock 9
    fi
    # Re-check: another container may have finished the install while we waited.
    if [ "$(cat "$stamp" 2>/dev/null || true)" != "$want" ]; then
        echo "deps-guard: dependencies differ from $DEPS_LOCKFILES -- running: $DEPS_INSTALL" >&2
        rm -f "$stamp"
        sh -c "$DEPS_INSTALL"
        mkdir -p "$DEPS_DIR"
        printf '%s\n' "$want" > "$stamp"
        echo "deps-guard: dependencies installed" >&2
    fi
    exec 9>&- 2>/dev/null || true
fi

# Optional: notice a lockfile change while the container is running (a
# `git pull` on the bind-mounted tree, `compose exec app npm install foo`) and
# stop the app, so the restart policy brings the container back and step 3
# installs. Needs `restart: unless-stopped` (or `always`) and `init: true` in
# compose: without an init, the app is PID 1, which ignores signals it has no
# handler for, and cannot be killed from inside its own container.
if [ -n "${DEPS_WATCH:-}" ]; then
    main=$$
    (
        while sleep "$DEPS_WATCH"; do
            [ "$(fingerprint | sha256sum | cut -d' ' -f1)" = "$want" ] && continue
            echo "deps-guard: $DEPS_LOCKFILES changed while running -- stopping so the restart installs it" >&2
            kill -TERM "$main" 2>/dev/null || exit 0
            sleep 10
            kill -KILL "$main" 2>/dev/null || exit 0
            echo "deps-guard: could not stop PID $main -- set 'init: true' on this service" >&2
            exit 1
        done
    ) &
fi

exec "$@"
