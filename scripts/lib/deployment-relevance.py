#!/usr/bin/env python3
"""Which files under apps/<app>/ a deploy actually uses.

Owner of the shared deployment-relevant input set for deploy, reconcile, and
merge-time auto-deploy classification. Callers treat an unreadable or unknown
set as "needs deploy" (fail closed). This module never talks to Docker.
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path
from typing import Any, Iterable

LIVE_INFRA_ROOT = Path("/srv/homelab/infra")

COMPOSE_FILENAMES = (
    "compose.yaml",
    "compose.yml",
    "docker-compose.yaml",
    "docker-compose.yml",
    "compose.override.yaml",
    "compose.override.yml",
)

# Prefixes that are always deployment inputs, whether or not Compose names them.
# operations/ holds preflight/backup/reload hooks and the helpers they call.
# config/ is copied into appdata by hooks (homepage) even when not bind-mounted.
ALWAYS_PREFIXES = (
    "operations",
    "config",
    ".env",
    "backup.sh",
    "reload.sh",
    "deploy.sh",
) + COMPOSE_FILENAMES


class UnknownInputs(Exception):
    """Compose, Dockerfile, or included file could not be classified safely."""


def _norm(relative: str) -> str:
    text = relative.replace("\\", "/").lstrip("/")
    while text.startswith("./"):
        text = text[2:]
    if text in (".", ""):
        return "."
    return text


def path_is_under(path: str, prefix: str) -> bool:
    path_n = _norm(path)
    prefix_n = _norm(prefix)
    if prefix_n == ".":
        return True
    return path_n == prefix_n or path_n.startswith(prefix_n + "/")


def path_matches_inputs(relative: str, inputs: Iterable[str]) -> bool:
    return any(path_is_under(relative, item) for item in inputs)


def _lexical_absolute(path: Path) -> Path:
    try:
        return Path(os.path.normpath(os.path.abspath(path)))
    except OSError as exc:
        raise UnknownInputs(f"cannot resolve {path}") from exc


def _contains_symlink(path: Path, stop_at: Path) -> bool:
    """True when *path* or an ancestor below *stop_at* is a symlink."""
    current = path
    while True:
        if current == stop_at or current.parent == current:
            return False
        try:
            if current.is_symlink():
                return True
        except OSError as exc:
            raise UnknownInputs(f"cannot inspect {current}") from exc
        current = current.parent


def _load_yaml(path: Path) -> Any:
    try:
        import yaml
    except ImportError as exc:
        raise UnknownInputs("python3-yaml is unavailable") from exc
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise UnknownInputs(f"cannot read {path}") from exc
    try:
        return yaml.safe_load(text)
    except yaml.YAMLError as exc:
        raise UnknownInputs(f"invalid YAML: {path}") from exc


def _reject_interpolation(value: str) -> str:
    if "${" in value or "$(" in value:
        raise UnknownInputs(f"unresolved interpolation in path: {value}")
    return value


def _as_list(value: Any) -> list[Any]:
    if value is None:
        return []
    if isinstance(value, list):
        return value
    return [value]


def resolve_host_path(
    raw: str,
    *,
    app_dir: Path,
    repo_root: Path,
    app: str,
) -> str | None:
    """Return an app-relative path when *raw* lives in this app tree, else None.

    Paths are matched lexically so a symlink is not followed out of the app
    tree and then dropped. A symlink in an app-tree host path is unknown.
    """
    text = _reject_interpolation(str(raw).strip())
    if not text:
        raise UnknownInputs("empty host path")
    try:
        app_dir_abs = _lexical_absolute(app_dir)
        repo_app_abs = _lexical_absolute(repo_root / "apps" / app)
        if text.startswith("/") or (len(text) > 1 and text[1] == ":"):
            host = _lexical_absolute(Path(text))
        else:
            host = _lexical_absolute(app_dir / text)
    except OSError as exc:
        raise UnknownInputs(f"cannot resolve {text}") from exc

    candidates = [
        app_dir_abs,
        repo_app_abs,
        LIVE_INFRA_ROOT / "apps" / app,
    ]
    for base in candidates:
        try:
            rel = host.relative_to(base)
        except ValueError:
            continue
        if _contains_symlink(host, base):
            raise UnknownInputs(f"symlink in host path: {text}")
        return _norm(rel.as_posix())
    return None


def _volume_source(entry: Any) -> str | None:
    if isinstance(entry, str):
        text = entry.strip()
        if not text or text.startswith("#"):
            return None
        if "${" in text or "$(" in text or "$" in text.split(":", 1)[0]:
            raise UnknownInputs(f"unresolved interpolation in volume: {text}")
        # Named volumes have no slash and no ./ prefix in the source field.
        source = text.split(":", 1)[0]
        if source.startswith("./") or source.startswith("/") or source.startswith("../"):
            return source
        if "/" in source or source in (".", ".."):
            return source
        return None
    if isinstance(entry, dict):
        vol_type = entry.get("type")
        if vol_type in (None, ""):
            raise UnknownInputs("volume mapping is missing type")
        if vol_type != "bind":
            return None
        source = entry.get("source")
        if not isinstance(source, str) or not source.strip():
            raise UnknownInputs("bind volume is missing source")
        return source
    raise UnknownInputs(f"unsupported volume entry: {type(entry).__name__}")


def _env_file_path(entry: Any) -> str | None:
    if isinstance(entry, str):
        return entry
    if isinstance(entry, dict):
        path = entry.get("path")
        if isinstance(path, str):
            return path
        raise UnknownInputs("env_file mapping is missing path")
    raise UnknownInputs(f"unsupported env_file entry: {type(entry).__name__}")


def _build_spec(build: Any) -> tuple[str, str | None]:
    if isinstance(build, str):
        return build, None
    if isinstance(build, dict):
        context = build.get("context", ".")
        if not isinstance(context, str) or not context.strip():
            raise UnknownInputs("build.context is missing")
        dockerfile = build.get("dockerfile")
        if dockerfile is not None and not isinstance(dockerfile, str):
            raise UnknownInputs("build.dockerfile is not a string")
        extra = build.get("additional_contexts")
        if extra:
            raise UnknownInputs("build.additional_contexts is unsupported")
        return context, dockerfile
    raise UnknownInputs(f"unsupported build spec: {type(build).__name__}")


def _dockerfile_copy_sources(dockerfile: Path) -> set[str]:
    try:
        lines = dockerfile.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        raise UnknownInputs(f"cannot read Dockerfile {dockerfile}") from exc
    sources: set[str] = set()
    continued = ""
    for raw in lines:
        line = raw.rstrip()
        if continued:
            line = continued + line
            continued = ""
        if line.endswith("\\"):
            continued = line[:-1] + " "
            continue
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        parts = stripped.split()
        instruction = parts[0].upper()
        if instruction not in {"COPY", "ADD"}:
            continue
        args = parts[1:]
        if args and args[0].startswith("--from="):
            continue
        while args and args[0].startswith("--"):
            flag = args.pop(0)
            if flag in {"--from", "--link"} and "=" not in flag and args:
                args.pop(0)
        if not args:
            raise UnknownInputs(f"unreadable {instruction} in {dockerfile}")
        if args[0].startswith("["):
            # JSON form: COPY ["src", "dest"] — treat unknown extras as fail-closed
            # if we cannot see a local source.
            joined = " ".join(args)
            if "*" in joined or joined.find('"."') != -1 or joined.find("'.'") != -1:
                sources.add(".")
                continue
            raise UnknownInputs(f"JSON {instruction} in {dockerfile} is unsupported")
        if len(args) < 2:
            raise UnknownInputs(f"{instruction} is missing a destination in {dockerfile}")
        for src in args[:-1]:
            if src.startswith("http://") or src.startswith("https://"):
                continue
            if src in {".", ".."} or "*" in src or "?" in src:
                sources.add(".")
            else:
                sources.add(src)
    return sources


def _add_app_path(inputs: set[str], relative: str | None) -> None:
    if relative is None:
        return
    inputs.add(_norm(relative))


def collect_compose_paths(
    compose_path: Path,
    *,
    app_dir: Path,
    repo_root: Path,
    app: str,
    seen: set[Path] | None = None,
) -> set[str]:
    seen = seen if seen is not None else set()
    resolved = compose_path.resolve()
    if resolved in seen:
        return set()
    seen.add(resolved)
    data = _load_yaml(compose_path)
    if data is None:
        data = {}
    if not isinstance(data, dict):
        raise UnknownInputs(f"{compose_path} is not a mapping")

    inputs: set[str] = set()
    try:
        rel_compose = resolved.relative_to(app_dir.resolve()).as_posix()
    except ValueError:
        rel_compose = compose_path.name
    inputs.add(_norm(rel_compose))

    for include in _as_list(data.get("include")):
        if isinstance(include, str):
            include_path = include
        elif isinstance(include, dict) and isinstance(include.get("path"), str):
            include_path = include["path"]
        else:
            raise UnknownInputs(f"unsupported include in {compose_path}")
        included = (compose_path.parent / _reject_interpolation(include_path)).resolve()
        if not included.is_file():
            raise UnknownInputs(f"missing include {included}")
        inputs |= collect_compose_paths(
            included, app_dir=app_dir, repo_root=repo_root, app=app, seen=seen
        )

    services = data.get("services")
    if services is None:
        services = {}
    if not isinstance(services, dict):
        raise UnknownInputs(f"{compose_path} services is not a mapping")

    for name, service in services.items():
        if not isinstance(service, dict):
            raise UnknownInputs(f"service {name} is not a mapping")
        for volume in _as_list(service.get("volumes")):
            source = _volume_source(volume)
            if source is None:
                continue
            _add_app_path(
                inputs,
                resolve_host_path(source, app_dir=app_dir, repo_root=repo_root, app=app),
            )
        for env_file in _as_list(service.get("env_file")):
            source = _env_file_path(env_file)
            if source is None:
                continue
            _add_app_path(
                inputs,
                resolve_host_path(source, app_dir=app_dir, repo_root=repo_root, app=app),
            )
        if "build" in service:
            context, dockerfile = _build_spec(service["build"])
            context_rel = resolve_host_path(
                context, app_dir=app_dir, repo_root=repo_root, app=app
            )
            if context_rel is None:
                raise UnknownInputs(f"build context {context} is outside the app tree")
            dockerfile_name = dockerfile or "Dockerfile"
            if context_rel != ".":
                dockerfile_rel = _norm(f"{context_rel}/{dockerfile_name}")
            else:
                dockerfile_rel = _norm(dockerfile_name)
            inputs.add(dockerfile_rel)
            dockerignore_rel = (
                _norm(f"{context_rel}/.dockerignore")
                if context_rel != "."
                else ".dockerignore"
            )
            inputs.add(dockerignore_rel)
            dockerfile_path = app_dir / dockerfile_rel
            if dockerfile_path.is_file():
                for src in _dockerfile_copy_sources(dockerfile_path):
                    copy_rel = _norm(src) if context_rel == "." else _norm(f"{context_rel}/{src}")
                    inputs.add(copy_rel)
            elif dockerfile is not None:
                raise UnknownInputs(f"missing Dockerfile {dockerfile_path}")
        extends = service.get("extends")
        if isinstance(extends, dict) and isinstance(extends.get("file"), str):
            extended = (compose_path.parent / _reject_interpolation(extends["file"])).resolve()
            if not extended.is_file():
                raise UnknownInputs(f"missing extends file {extended}")
            inputs |= collect_compose_paths(
                extended, app_dir=app_dir, repo_root=repo_root, app=app, seen=seen
            )
        elif extends not in (None, "") and not isinstance(extends, (dict, str)):
            raise UnknownInputs("unsupported extends value")

    for field in ("configs", "secrets"):
        if field not in data:
            continue
        block = data[field]
        if not isinstance(block, dict):
            raise UnknownInputs(f"{field} is not a mapping")
        for item in block.values():
            if not isinstance(item, dict):
                raise UnknownInputs(f"{field} entry is not a mapping")
            file_path = item.get("file")
            if file_path is None:
                continue
            if not isinstance(file_path, str) or not file_path.strip():
                raise UnknownInputs(f"{field} file is not a string")
            _add_app_path(
                inputs,
                resolve_host_path(
                    file_path, app_dir=app_dir, repo_root=repo_root, app=app
                ),
            )

    return inputs


def collect_inputs(repo_root: Path, app: str) -> tuple[set[str], bool]:
    """Return (inputs, authoritative).

    authoritative False means the caller must treat every app-tree path as
    relevant. Missing Compose is unknown, not an empty input set.
    """
    app_dir = repo_root / "apps" / app
    compose_path = None
    for name in COMPOSE_FILENAMES:
        candidate = app_dir / name
        if candidate.is_file():
            compose_path = candidate
            break
    if compose_path is None:
        return set(), False
    try:
        inputs = set(ALWAYS_PREFIXES)
        inputs |= collect_compose_paths(
            compose_path, app_dir=app_dir, repo_root=repo_root, app=app
        )
        return inputs, True
    except UnknownInputs:
        return set(), False
    except Exception:
        return set(), False


def path_is_relevant(repo_root: Path, app: str, relative: str) -> bool:
    inputs, authoritative = collect_inputs(repo_root, app)
    if not authoritative:
        return True
    return path_matches_inputs(relative, inputs)


def _app_relative(app: str, path: str) -> str | None:
    prefix = f"apps/{app}/"
    if path == f"apps/{app}":
        return "."
    if path.startswith(prefix):
        return path[len(prefix) :]
    return path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("inputs", "relevant", "filter"))
    parser.add_argument("--root", required=True)
    parser.add_argument("--app", required=True)
    parser.add_argument("--path", default="")
    args = parser.parse_args(argv)
    repo_root = Path(args.root)
    inputs, authoritative = collect_inputs(repo_root, args.app)
    if args.command == "inputs":
        if not authoritative:
            return 2
        for item in sorted(inputs):
            print(item)
        return 0
    if args.command == "filter":
        if not authoritative:
            return 2
        found = False
        for raw in sys.stdin:
            path = raw.strip()
            if not path:
                continue
            relative = _app_relative(args.app, path)
            if relative is None:
                continue
            if path_matches_inputs(relative, inputs):
                print(path)
                found = True
        return 0 if found else 1
    if not args.path:
        print("relevant requires --path", file=sys.stderr)
        return 2
    if not authoritative or path_matches_inputs(args.path, inputs):
        return 0
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        os._exit(0)
    except Exception:
        sys.exit(2)
