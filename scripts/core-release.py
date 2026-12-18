#!/usr/bin/env python3
"""Offline candidate for Core. Run an external copy with python3 -I.

Trusted inputs live outside the dedicated checkout. Supply a fixed remote,
a signer file containing one "core ssh-ed25519 BASE64" line, and a private
state directory seeded explicitly with release.json:
{"accepted": [0, null, "<known-good full SHA>"], "pending": null}

Request core-N using increasing positive integers. Before signing, require
passing Mainframe and Obelisk arm64 staging records for that direct commit,
including all named checks on the expected hosts and zero fixture changes.
The signature conveys the operator's decision. Core has no staging credentials.
After interruption retry the same name. Preserve conflicts for manual repair.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ENV = {"PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1",
       "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_NO_REPLACE_OBJECTS": "1",
       "GIT_TERMINAL_PROMPT": "0"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def git(*args, lock=None):
    # Writers must retain the same flock if the updater dies before Git exits.
    inherited = (lock.fileno(),) if lock is not None else ()
    return subprocess.check_output(
        ["git", "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
         "-c", "http.followRedirects=false", *args], env=ENV, pass_fds=inherited
    ).decode().strip()


def preflight(repo):
    require((repo / ".git").is_dir() and not (repo / ".git").is_symlink(),
            "need a dedicated checkout")
    keys = git("config", "--local", "--no-includes", "--name-only", "--list")
    for key in keys.splitlines():
        require(re.fullmatch(
            r"core\.(repositoryformatversion|filemode|bare|logallrefupdates|ignorecase|precomposeunicode)"
            r"|remote\.origin\.(url|fetch)|branch\.master\.(remote|merge)|user\.(name|email)",
            key), "unsupported checkout config: " + key)
    require(not Path(".git/info/grafts").exists(), "local ancestry override")
    require(not any(Path(".git", item).exists() for item in
                    ("index.lock", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
                     "rebase-apply", "rebase-merge", "sequencer")), "unfinished Git operation")
    require(git("rev-parse", "--is-shallow-repository") == "false", "need full history")
    require(git("symbolic-ref", "HEAD") == "refs/heads/master", "wrong branch")
    for root, dirs, files in os.walk(repo, onerror=raise_error):
        for name in [".", *dirs, *files]:
            path = Path(root) / name
            info = path.lstat()
            require(info.st_uid == os.getuid(), "foreign ownership")
            if ".git" not in path.relative_to(repo).parts:
                require(info.st_mode & 0o200, "unwritable worktree")


def raise_error(error):
    raise error


def clean_head():
    require(all(entry.startswith("H ") for entry in git("ls-files", "-v").splitlines()),
            "unsupported index flags")
    require(not git("status", "--porcelain", "--untracked-files=all", "--ignored"),
            "dirty checkout")
    return git("rev-parse", "HEAD")


def validate(record):
    require(isinstance(record, list) and len(record) == 3, "invalid release record")
    number, tag, commit = record
    require(type(number) is int and number >= 0, "invalid release number")
    require(re.fullmatch("[a-f0-9]{40}", commit), "invalid commit")
    if number == 0:
        require(tag is None, "invalid bootstrap")
    else:
        require(re.fullmatch("[a-f0-9]{40}", tag), "invalid tag object")


def save(path, accepted, pending):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        out.write(json.dumps({"accepted": accepted, "pending": pending}).encode())
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, path)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def candidate(remote, signer, number, lock):
    name = f"core-{number}"
    git("fetch", "--atomic", "--no-tags", "--no-recurse-submodules", "--", remote,
        "+refs/heads/master:refs/core/master", f"+refs/tags/{name}:refs/core/candidate",
        lock=lock)
    tag = git("rev-parse", "refs/core/candidate")
    require(git("cat-file", "-t", tag) == "tag", "annotated tag required")
    raw = subprocess.check_output(["git", "cat-file", "tag", tag], env=ENV)
    header = raw.split(b"\n\n", 1)[0].splitlines()
    require(len(header) == 4 and header[1] == b"type commit"
            and header[2] == b"tag " + name.encode() and header[3].startswith(b"tagger "),
            "wrong signed name or indirect target")
    commit = git("rev-parse", tag + "^{}")
    require(header[0] == b"object " + commit.encode()
            and git("cat-file", "-t", commit) == "commit", "invalid direct target")
    payload, marker, signature = raw.partition(b"-----BEGIN SSH SIGNATURE-----")
    require(marker and payload.endswith(b"\n"), "SSH signature required")
    with tempfile.NamedTemporaryFile() as sig:
        sig.write(marker + signature)
        sig.flush()
        subprocess.run(["ssh-keygen", "-Y", "verify", "-n", "git", "-I", "core",
                        "-f", str(signer), "-s", sig.name], env=ENV, input=payload,
                       check=True, stdout=subprocess.DEVNULL)
    git("merge-base", "--is-ancestor", commit, "refs/core/master")
    return [number, tag, commit]


def update(args):
    repo = args.repo.resolve(strict=True)
    state = args.state.resolve(strict=True)
    signer = args.signer.resolve(strict=True)
    for path in (state, signer, Path(__file__).resolve()):
        require(repo != path and repo not in path.parents, "must be external to checkout")
    require(re.fullmatch(r"core ssh-ed25519 [A-Za-z0-9+/]+={0,2}\n?", signer.read_text()),
            "need one trusted SSH signer")
    require(args.remote.startswith(("https://", "/")), "need absolute remote")
    require(re.fullmatch(r"core-[1-9][0-9]*", args.release), "invalid release name")
    os.chdir(repo)
    with (state / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        preflight(repo)
        path = state / "release.json"
        require(not path.is_symlink(), "unexpected state symlink")
        data = json.loads(path.read_text())
        require(set(data) == {"accepted", "pending"}, "invalid state")
        accepted, pending = data["accepted"], data["pending"]
        validate(accepted)
        head = clean_head()
        if pending is not None:
            validate(pending)
            require(pending[0] > accepted[0] and head in (accepted[2], pending[2]),
                    "contradictory journal")
        else:
            require(head == accepted[2], "HEAD differs from last good")
        target = candidate(args.remote, signer, int(args.release[5:]), lock)
        if pending is not None:
            require(target == pending, "resume the exact pending release first")
        elif target == accepted:
            return
        require(target[0] > accepted[0] and target[2] != accepted[2], "replayed release")
        git("merge-base", "--is-ancestor", accepted[2], target[2])
        require(clean_head() == head, "checkout changed during verification")
        if pending is None:
            save(path, accepted, target)
        if head != target[2]:
            git("merge", "--ff-only", "--no-overwrite-ignore", target[2], lock=lock)
        require(clean_head() == target[2], "checkout did not reach verified commit")
        # One synced rename commits acceptance and clears pending together.
        save(path, target, None)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("repo", "state", "signer"):
        parser.add_argument("--" + arg, type=Path, required=True)
    parser.add_argument("--remote", required=True)
    parser.add_argument("release")
    try:
        update(parser.parse_args())
    except (OSError, ValueError, TypeError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Core release refused: {exc}")
