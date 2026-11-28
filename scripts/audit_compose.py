#!/usr/bin/env python3
"""Audit a Compose project for volumes that pile up or go stale.

Part of docker-image-playbook (scaffolding-from-zero.md, "Dependency
directories in dev"). It reads the *rendered* project -- `docker compose
config --format json`, so overrides, profiles and env interpolation are
already applied -- and, when the images exist locally, their config
(`docker image inspect`). Read-only: it creates, starts and removes nothing.

Checks:
  anon-volume              a service mounts a volume with no name. Every
                           `docker compose down` + `up` leaves the old one
                           behind and creates a new one -- the disk grows
                           with every cycle.
  image-volume-uncovered   the image declares VOLUME at a path the service
                           does not mount: an anonymous volume per container,
                           same leak, invisible in the compose file
                           (postgres, mariadb, redis, mongo all declare one).
  deps-shadowed            a bind mount covers the project, and the
                           dependency directory the runtime needs *inside*
                           the project (node_modules, vendor) has no volume
                           of its own: the host's copy -- or its absence --
                           hides the one the image installed.
  deps-volume-unguarded    a named volume holds dependencies but nothing
                           reinstalls them when the lockfile changes. Docker
                           copies the image's content into a named volume
                           only once, when it is empty; after that a rebuilt
                           image is shadowed by the old dependencies.
  venv-in-bind-mount       (INFO) a Python project is bind-mounted, it uses
                           uv or already has a .venv, and the venv would be
                           created inside it, i.e. in the host's directory.
  watch-overlap            a develop.watch path is also under a bind mount;
                           Compose warns once and then does not watch it.

Usage:
    python3 audit_compose.py [-f compose.yaml ...] [--project-dir DIR]
    python3 audit_compose.py --json rendered.json     # no docker needed

Exit code is the number of WARN-level findings (0 = clean). Advisory: a
heuristic over the rendered config, not proof that the stack behaves.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

# Dependency directories that the runtime resolves relative to the project, so
# they cannot be moved out of a bind-mounted tree with an env var.
IN_PROJECT_DEPS = {
    "package.json": "node_modules",
    "composer.json": "vendor",
}
# How to tell which runtime a service actually runs, so a Laravel tree (both
# package.json and composer.json) does not get a node_modules finding on its
# PHP service: the official images export <LANG>_VERSION, and the command
# names the tool.
RUNTIME_HINTS = {
    "package.json": (("NODE_VERSION", "BUN_INSTALL"), ("node", "npm", "npx", "pnpm", "yarn", "bun")),
    "composer.json": (("PHP_VERSION",), ("php", "composer", "artisan")),
    "python": (("PYTHON_VERSION", "VIRTUAL_ENV", "UV_PROJECT_ENVIRONMENT"),
               ("python", "uv", "uvicorn", "gunicorn", "fastapi", "flask", "django", "celery")),
}
# Evidence that a venv lands inside the project: uv creates `.venv` next to
# uv.lock by default, and an existing `.venv` in the tree means something
# already put one there. A plain `pip install` into the image's system Python
# creates no venv, so requirements.txt/pyproject.toml alone are not evidence.
PY_IN_TREE_VENV = ("uv.lock", ".venv")
GUARD_ENV = "DEPS_DIR"
GUARD_NAME = "deps-guard"


@dataclass
class Finding:
    service: str
    severity: str  # "WARN" or "INFO"
    check_id: str
    message: str


def run(cmd: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True)


def render(files: list[str], project_dir: str | None) -> dict:
    cmd = ["docker", "compose"]
    for f in files:
        cmd += ["-f", f]
    if project_dir:
        cmd += ["--project-directory", project_dir]
    cmd += ["config", "--format", "json"]
    p = run(cmd)
    if p.returncode != 0:
        sys.exit(f"docker compose config failed:\n{p.stderr.strip()}")
    return json.loads(p.stdout)


def image_config(ref: str) -> dict | None:
    p = run(["docker", "image", "inspect", ref, "--format", "{{json .Config}}"])
    if p.returncode != 0:
        return None
    try:
        return json.loads(p.stdout) or {}
    except json.JSONDecodeError:
        return None


def under(path: str, root: str) -> bool:
    p, r = PurePosixPath(path), PurePosixPath(root)
    return p == r or r in p.parents


def as_list(v) -> list[str]:
    if v is None:
        return []
    if isinstance(v, str):
        return [v]
    return [str(x) for x in v]


def env_map(service: dict, img: dict | None) -> dict[str, str]:
    env: dict[str, str] = {}
    for item in (img or {}).get("Env") or []:
        k, _, v = item.partition("=")
        env[k] = v
    svc_env = service.get("environment") or {}
    if isinstance(svc_env, list):
        svc_env = dict(e.partition("=")[::2] for e in svc_env)
    env.update({k: ("" if v is None else str(v)) for k, v in svc_env.items()})
    return env


def runtime(kind: str, env: dict[str, str], entry: str, ref: str) -> bool | None:
    """True/False when the service's runtime is known, None when it is not
    (the image was not inspected and nothing in the command names a tool)."""
    env_keys, words = RUNTIME_HINTS[kind]
    text = f"{entry} {ref}".lower()
    tokens = set(text.replace("/", " ").replace(":", " ").replace("-", " ").split())
    if any(k in env for k in env_keys) or tokens & set(words):
        return True
    return None if not env else False


def audit(cfg: dict, inspect_images: bool = True) -> list[Finding]:
    findings: list[Finding] = []
    project = cfg.get("name", "")
    for name, svc in (cfg.get("services") or {}).items():
        mounts = svc.get("volumes") or []
        targets = {m.get("target") for m in mounts}
        binds = [m for m in mounts if m.get("type") == "bind"]

        ref = svc.get("image") or (f"{project}-{name}" if svc.get("build") else None)
        img = image_config(ref) if (inspect_images and ref) else None

        for m in mounts:
            if m.get("type") == "volume" and not m.get("source"):
                findings.append(Finding(name, "WARN", "anon-volume",
                    f"anonymous volume at {m.get('target')}: every `down` + `up` "
                    "orphans it and creates another. Give it a name "
                    f"(`<name>:{m.get('target')}` plus a top-level `volumes:` entry)."))

        if inspect_images and ref:
            if img is None:
                findings.append(Finding(name, "INFO", "image-not-inspected",
                    f"image {ref} is not present locally, so its VOLUME paths and "
                    "entrypoint were not checked. Build or pull it and re-run."))
            else:
                for path in sorted((img.get("Volumes") or {}).keys()):
                    if path not in targets:
                        findings.append(Finding(name, "WARN", "image-volume-uncovered",
                            f"image {ref} declares VOLUME {path} and this service mounts "
                            f"nothing there: one new anonymous volume per container. "
                            f"Mount a named volume at {path}."))

        entry = " ".join(as_list(svc.get("entrypoint")) + as_list(svc.get("command"))
                         + as_list((img or {}).get("Entrypoint")) + as_list((img or {}).get("Cmd")))
        env = env_map(svc, img)
        guarded = GUARD_NAME in entry or GUARD_ENV in env

        for b in binds:
            src = Path(b.get("source", ""))
            tgt = b.get("target", "")
            if not src.is_dir():
                continue
            for manifest, depdir in IN_PROJECT_DEPS.items():
                if (src / manifest).is_file():
                    dep_target = str(PurePosixPath(tgt) / depdir)
                    uses = runtime(manifest, env, entry, ref or "")
                    if dep_target not in targets and uses is not False:
                        findings.append(Finding(name, "WARN" if uses else "INFO", "deps-shadowed",
                            f"{src} is bind-mounted at {tgt} and has {manifest}, but "
                            f"{dep_target} has no volume: the host's {depdir} (or its "
                            "absence) hides the container's. Mount a *named* volume there "
                            "and guard it (scripts/deps-guard.sh)."))
            if any((src / f).exists() for f in PY_IN_TREE_VENV) and runtime("python", env, entry, ref or "") is not False:
                venv = env.get("UV_PROJECT_ENVIRONMENT") or env.get("VIRTUAL_ENV") or ""
                if not venv or under(venv, tgt):
                    findings.append(Finding(name, "INFO", "venv-in-bind-mount",
                        f"Python project bind-mounted at {tgt}; the venv "
                        f"({venv or tgt + '/.venv by default'}) lands in the host's "
                        "directory. Set UV_PROJECT_ENVIRONMENT (or VIRTUAL_ENV) to a path "
                        "outside the mount, e.g. /opt/venv -- then no volume is needed."))

        for m in mounts:
            tgt = m.get("target", "")
            if m.get("type") == "volume" and m.get("source") and \
                    PurePosixPath(tgt).name in IN_PROJECT_DEPS.values() and not guarded:
                findings.append(Finding(name, "WARN", "deps-volume-unguarded",
                    f"named volume {m['source']} at {tgt} holds dependencies but nothing "
                    "reinstalls them when the lockfile changes (no deps-guard entrypoint, "
                    f"no {GUARD_ENV}). Docker fills a named volume from the image only "
                    "while it is empty, so after a dependency change the container keeps "
                    "the old ones."))

        for rule in ((svc.get("develop") or {}).get("watch") or []):
            wpath = rule.get("path", "")
            for b in binds:
                if wpath and under(wpath, b.get("source", "")):
                    findings.append(Finding(name, "WARN", "watch-overlap",
                        f"develop.watch path {wpath} is under bind mount {b.get('source')}: "
                        "Compose skips watching it. Use one mechanism for that path."))
    return findings


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("-f", "--file", action="append", default=[], help="compose file (repeatable)")
    ap.add_argument("--project-dir", help="passed to docker compose --project-directory")
    ap.add_argument("--json", help="read an already rendered `docker compose config --format json`")
    ap.add_argument("--no-images", action="store_true", help="skip `docker image inspect`")
    a = ap.parse_args(argv)

    cfg = json.loads(Path(a.json).read_text()) if a.json else render(a.file, a.project_dir)
    findings = audit(cfg, inspect_images=not a.no_images)

    print(f"== compose project {cfg.get('name', '?')} ==")
    if not findings:
        print("  clean -- no volume that piles up or goes stale was found")
    for f in sorted(findings, key=lambda f: (f.service, f.severity != "WARN", f.check_id)):
        print(f"  [{f.severity}] {f.service} ({f.check_id}): {f.message}")
    warns = sum(1 for f in findings if f.severity == "WARN")
    print(f"\n{warns} WARN-level finding(s). Heuristic over the rendered config; "
          "`docker run`/`compose run` without --rm and `up -V` also orphan volumes "
          "and cannot be seen here.")
    return warns


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
