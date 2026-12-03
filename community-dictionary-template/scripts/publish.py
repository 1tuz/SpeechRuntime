#!/usr/bin/env python3
"""Run only on the dedicated dictionary repo's trusted default branch.

No issue text is evaluated as code. An explicit maintainer approval of the
SHA-256 of the current issue body is required; edits invalidate approval.
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import unicodedata
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[1]
MAX_TERMS = 1000
MAX_BODY = 24_000
APPROVAL = re.compile(r"approve-dictionary ([0-9a-f]{64})\s*\Z")


def encoded(value):
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode("utf-8")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def key(value):
    return unicodedata.normalize("NFC", " ".join(value.split())).casefold()


def term(value):
    if not isinstance(value, str) or not (1 <= len(value) <= 200):
        raise ValueError("invalid term length")
    if value != value.strip() or len(value.split()) > 7:
        raise ValueError("invalid term boundaries")
    if any(unicodedata.category(c).startswith("C") or c in "\r\n\u2028\u2029" for c in value):
        raise ValueError("control or format character")
    if not any(c.isalpha() or c.isnumeric() for c in value):
        raise ValueError("no letters or numbers")
    return unicodedata.normalize("NFC", value)


def pair(value):
    if not isinstance(value, dict) or set(value) != {"source", "target"}:
        raise ValueError("unexpected correction fields")
    source, target = term(value["source"]), term(value["target"])
    if key(source) == key(target):
        raise ValueError("identical source and target")
    return source, target


def submission(issue):
    body = issue.get("body")
    if not isinstance(body, str) or len(body.encode("utf-8")) > MAX_BODY:
        raise ValueError("invalid issue body size")
    data = json.loads(body)
    if not isinstance(data, dict) or set(data) != {"schema", "batchID", "corrections"} or type(data["schema"]) is not int or data["schema"] != 1:
        raise ValueError("unsupported submission schema")
    batch = str(uuid.UUID(data["batchID"]))
    if issue.get("title") != "[dictionary] " + batch:
        raise ValueError("batch ID does not match issue title")
    corrections = data["corrections"]
    if not isinstance(corrections, list) or not 1 <= len(corrections) <= 25:
        raise ValueError("invalid batch size")
    author = issue.get("user", {}).get("id")
    if type(author) is not int or author <= 0:
        raise ValueError("missing authenticated author")
    return f"{author}:{batch}", sha(body.encode("utf-8")), [pair(x) for x in corrections]


def approved(issue, comments, approvers):
    body = issue.get("body")
    if not isinstance(body, str):
        return False
    digest = sha(body.encode("utf-8"))
    return any(
        (c.get("user") or {}).get("login", "").casefold() in approvers
        and c.get("author_association") in {"OWNER", "MEMBER", "COLLABORATOR"}
        and (match := APPROVAL.fullmatch(c.get("body") or "")) is not None
        and match.group(1) == digest
        for c in comments
    )


def reduce_candidates(document, processed, candidates, revoked):
    """All-or-nothing approval per batch. Existing rules win, conflicts among
    new approved batches remain pending. Revoked pairs cannot be reintroduced.
    candidates: iterable of (issue number, author/batch ID, digest, pairs).
    """
    revoked = {(key(a), key(b)) for a, b in revoked}
    groups = {}
    for entry in document.get("entries", []):
        canonical = entry["canonical"]
        aliases = {key(a): a for a in entry["aliases"] if (key(a), key(canonical)) not in revoked}
        if aliases:
            groups[key(canonical)] = (canonical, aliases)
    claims = {}
    claimed_targets = set()
    for number, ident, digest, pairs in candidates:
        if ident in processed:
            continue
        for source, target in pairs:
            claims.setdefault(key(source), set()).add(key(target))
            claimed_targets.add(key(target))
    ready = []
    for number, ident, digest, pairs in sorted(candidates):
        if ident in processed:
            if processed[ident] == digest:
                ready.append(number)
            continue
        trial = {k: (v[0], dict(v[1])) for k, v in groups.items()}
        valid = True
        for source, target in pairs:
            s, t = key(source), key(target)
            if (s, t) in revoked or len(claims.get(s, ())) != 1 or s in claimed_targets or t in claims:
                valid = False; break
            owners = {k: k for k in trial}
            owners.update({a: k for k, (_, aliases) in trial.items() for a in aliases})
            if (s in owners and owners[s] != t) or (t in owners and owners[t] != t):
                valid = False; break
            canonical, aliases = trial.setdefault(t, (target, {}))
            aliases.setdefault(s, source)
            if sum(1 + len(a) for _, a in trial.values()) > MAX_TERMS:
                valid = False; break
        if valid:
            groups = trial
            processed[ident] = digest
            ready.append(number)
    entries = [
        {"id": "c-" + sha(k.encode())[:48], "canonical": canonical,
         "aliases": [aliases[a] for a in sorted(aliases)], "enabled": True, "suggestSimilar": False}
        for k, (canonical, aliases) in sorted(groups.items())
    ]
    return entries, processed, ready


def gh(path, *, paginate=False, method=None, fields=()):
    command = ["gh", "api", path]
    if paginate:
        command += ["--paginate", "--slurp"]
    if method:
        command += ["--method", method]
    for f in fields:
        command += ["-f", f]
    result = json.loads(subprocess.check_output(command))
    if paginate:
        return [item for page in result for item in page]
    return result


def load(path, default):
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else default


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    data = encoded(value)
    if len(data) > 1_048_576:
        raise ValueError("snapshot or ledger exceeds 1 MiB")
    path.write_bytes(data)
    return data


def publish(repo, approvers):
    manifest_path = ROOT / "manifest.json"
    manifest = load(manifest_path, None)
    previous = {"version": 1, "revision": 0, "entries": []}
    if manifest:
        digest = manifest["sha256"]
        if not re.fullmatch(r"[a-f0-9]{64}", digest):
            raise ValueError("invalid previous digest")
        raw = (ROOT / "dictionary" / (digest + ".json")).read_bytes()
        if sha(raw) != digest:
            raise ValueError("previous snapshot hash mismatch")
        previous = json.loads(raw)
        if previous["version"] != 1 or previous["revision"] != manifest["revision"]:
            raise ValueError("previous snapshot schema mismatch")
    processed = load(ROOT / "processed.json", {})
    revoked = [pair(x) for x in load(ROOT / "revoked.json", [])]
    candidates = []
    # Moderation is explicit: the owner adds the review label manually, then
    # comments with the body hash. Issues alone never update the dictionary.
    issues = gh(f"repos/{repo}/issues?state=open&labels=dictionary-review&per_page=100", paginate=True)
    for issue in issues:
        if "pull_request" in issue:
            continue
        try:
            ident, digest, pairs = submission(issue)
        except (ValueError, TypeError, KeyError, AttributeError):
            continue
        comments = gh(f"repos/{repo}/issues/{issue['number']}/comments?per_page=100", paginate=True)
        if approved(issue, comments, approvers):
            candidates.append((issue["number"], ident, digest, pairs))
    entries, processed, ready = reduce_candidates(previous, processed, candidates, revoked)
    if not manifest or entries != previous["entries"]:
        document = {"version": 1, "revision": previous["revision"] + 1, "entries": entries}
        digest = sha(encoded(document))
        write(ROOT / "dictionary" / (digest + ".json"), document)
        write(manifest_path, {"version": 1, "revision": document["revision"], "sha256": digest})
    write(ROOT / "processed.json", processed)
    pathlib.Path(os.environ.get("READY_FILE", "/tmp/sr-dictionary-ready.json")).write_text(json.dumps(ready))


def close(repo):
    # Invoked only after git push succeeds; crash/retry is harmless.
    numbers = json.loads(pathlib.Path(os.environ.get("READY_FILE", "/tmp/sr-dictionary-ready.json")).read_text())
    for n in numbers:
        if type(n) is not int or n <= 0:
            raise ValueError("invalid issue number")
        gh(f"repos/{repo}/issues/{n}", method="PATCH", fields=("state=closed", "state_reason=completed"))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("publish", "close", "digest"))
    args = parser.parse_args()
    if args.command == "digest":
        body = json.load(sys.stdin)["body"]
        print("approve-dictionary " + sha(body.encode("utf-8")))
        return
    repo = os.environ["GITHUB_REPOSITORY"]
    approvers = {x.strip().casefold() for x in os.environ.get("APPROVER_LOGINS", repo.split("/")[0]).split(",") if x.strip()}
    if args.command == "publish":
        publish(repo, approvers)
    else:
        close(repo)


if __name__ == "__main__":
    main()
