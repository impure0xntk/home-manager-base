#!/usr/bin/env python3
"""
Compress directory structure for LLM prompt injection.

Design philosophy
-----------------
This script produces a compact, project-agnostic summary of a repository
that an LLM agent can consume as a pre-loaded map. It is intentionally
*not* a full code-graph builder: tree-sitter based indexes become
prohibitively slow on large monorepos, and every added tunable knob
increases the burden of per-project configuration. Instead, we combine
several *weak* signals derived only from `git ls-files` and `git log`,
each of which requires no project-specific tuning:

  1. Directory tree + extension summary
     Cheap structural skeleton. Direct files are counted per extension;
     1-2 files are named explicitly; submodules are always named because
     they are meaningful boundaries. Submodule internals are explored
     recursively so that files hidden behind a gitlink are visible.

  2. Last-commit annotation per directory
     Answers "is this area hot right now?" without reading any file.
     For directories inside a submodule, the submodule's own history is
     queried, and the annotation is prefixed with `<submodule>@` so the
     origin repository is unambiguous. The first occurrence of a commit
     is shown in full; later occurrences are collapsed to `^<sha>` to
     avoid repeating long subjects.

  3. Co-change coupling (optional, on by default with --history)
     Pairs of files that tend to change together reveal hidden
     dependencies that static analysis cannot see. Independent research
     confirms that dependency structure and change coupling are
     complementary views: neither alone captures the full picture of
     software architecture [1]. A recent study of 752 real bug-fix
     commits found that 47% of co-edited file pairs are structurally
     unrelated [2], which is precisely why history must be mined
     rather than inferred from the AST.

     The raw co-change count is dominated by mechanical commits (bulk
     updates, formatter sweeps, dependency bumps) that touch many files
     at once. To surface meaningful couplings without adding tunables,
     we blend the following *normalized* signals:

       a. Jaccard similarity
          count(A,B) / (count(A) + count(B) - count(A,B))
          Frequency-independent: a rare pair that always moves together
          outranks a frequent pair that merely rides along with bulk
          updates.

       b. Structural bonus (same-directory proximity)
          Pairs inside the same directory are slightly boosted. This is
          a tree-sitter-free proxy for structural coupling. Empirical
          work shows that structural and co-change signals overlap only
          partially, so combining even a crude structural prior helps
          [1][3].

       c. Bug-fix weighting
          Commits whose subject matches fix|bug|hotfix|revert are
          weighted more than feature commits. A pair repeatedly repaired
          together is stronger evidence than a pair that merely
          co-evolves. The regex follows the Conventional Commits
          convention (widely adopted across ecosystems) and free-form
          subjects.

       d. Temporal spread
          A pair co-changing many times within a short window is weaker
          evidence than the same count spread over months. We track the
          number of distinct commits as a conservative proxy for
          temporal spread and scale the score by min(n, 5)/5.

       e. Minimum evidence floor
          A pair seen in only one commit is not reported at all.

       f. Pointer attenuation
          Pairs involving pointer-like sides (git submodule gitlink or
          *.lock file) are attenuated. Two pointers -> halved; one
          pointer -> sqrt(0.5) ~ 0.71. Such pairs are almost always
          updated by mechanical dependency bumps and carry little
          semantic signal. The rule is expressed in generic terms
          (gitlink mode / .lock suffix) rather than by naming specific
          files, so it works unchanged across ecosystems.

     All components are combined multiplicatively into a single score.
     Bulk commits (very many files) are dropped automatically; there is
     no per-project knob for this threshold.

     Co-change output can be suppressed entirely with --no-cochange.
     This is useful when only the hot-area annotations are wanted, or
     when the co-change list would be dominated by mechanical updates
     even after attenuation.

     Note: co-change is computed from the root repository's `git log`
     and, recursively, from each submodule's own `git log`. Paths from
     submodules are rebased onto the root path space (e.g. a file
     `pkgs/foo/default.nix` inside `submodules/nix-pkgs` is reported as
     `submodules/nix-pkgs/pkgs/foo/default.nix`). Evidence strings for
     submodule pairs are prefixed with `<submodule>@` so the origin
     repository is unambiguous. Submodules that are uninitialized (no
     .git inside) are skipped silently.

  4. Evidence annotation
     For each reported pair, the subject of the most recent commit that
     *contributed to the pair's co-change count* is attached as a
     one-line hint. The first occurrence of a commit is shown in full;
     later occurrences are collapsed to `^<sha>`, sharing the same
     registry as the tree annotations.
     This is distinct from "the most recent commit that
     happened to touch both files": the latter can pick up unrelated
     changes, while the former explains why the pair is reported at
     all. The evidence is collected during the same pass that builds
     the counters, so no extra `git log` calls are made.

     This directly addresses the "context utility dilution" problem
     described in [4]: a selected piece of context must carry the
     evidence needed for the task, not merely look related.

  5. Exclusion by path component
     `--exclude` remains the only project-specific escape hatch and is
     optional. Everything else is designed to work unmodified on any
     repository.

  6. Submodule internals
     Gitlinks (mode 160000) are expanded by running `git ls-files -s`
     inside each submodule and merging the result into the same tree.
     Exploration is recursive: submodules inside submodules are also
     expanded. Uninitialized submodules (empty directory, no .git) are
     skipped silently; only the gitlink path itself remains visible,
     which matches the pre-expansion behavior. Exclusions apply to
     submodule paths and to files inside them.

The output is deliberately line-oriented and comment-prefixed so that
it can be pasted into a prompt without breaking downstream parsers.

References
----------
[1] M. D'Ambros, H. Gall, M. Lanza, and M. Pinzger, "Analysing
    Software Repositories to Understand Software Evolution," in
    Software Evolution, Springer, 2008.

[2] Stratum: Mining Historical Evidence for Bug-Fix Localization.
    arXiv:2610.36153. (47% of co-edited pairs are structurally
    unrelated; history must be mined.)

[3] RepoMem: Improving Code Localization with Repository Memory.
    arXiv:2510.01003. (Commit history as complementary signal;
    larger benefit in repositories with rich history.)

[4] Rivet: Repository-Level Coding Agents and Context Utility.
    arXiv:2610.34967. (Context utility dilution; selected context
    must carry task-relevant evidence.)

Usage:
    python dtree.py [max_depth] [options]

options:
    --exclude PATTERN   Exclusion pattern (multiple allowed, fnmatch)
    --legend            Emit legend and wrap output in a code block
    --history           Add last-commit info and co-change section
    --no-cochange       With --history, suppress the co-change section
                        (keep only per-directory last-commit annotations)
    --cochange-min F    Minimum blended score to report (default: 0.05)
    --cochange-top N    Max co-change pairs to report (default: 10)
    --history-depth N   Depth of dirs to annotate (default: 2)
    --history-commits N Commits scanned for co-change per repo (default: 200)

Examples:
    python dtree.py 2
    python dtree.py 3 --exclude vendor --exclude third_party --legend
    python dtree.py 3 --history
    python dtree.py 3 --history --no-cochange
"""

import argparse
import re
import subprocess
import sys
from collections import Counter, defaultdict
from fnmatch import fnmatch
from itertools import combinations

# ---- Parse arguments with argparse ----
parser = argparse.ArgumentParser(
    description="Compress directory structure for LLM prompt injection.",
    formatter_class=argparse.RawDescriptionHelpFormatter,
)
parser.add_argument(
    "max_depth",
    nargs="?",
    type=int,
    default=99,
    help="maximum directory depth to display (default: 99)",
)
parser.add_argument(
    "--exclude",
    action="append",
    default=[],
    metavar="PATTERN",
    help="exclusion pattern (multiple allowed, fnmatch)",
)
parser.add_argument(
    "--legend",
    action="store_true",
    help="emit legend and wrap output in a code block",
)
parser.add_argument(
    "--history",
    action="store_true",
    help="add last-commit info and co-change section",
)
parser.add_argument(
    "--no-cochange",
    action="store_true",
    help="with --history, suppress the co-change section",
)
parser.add_argument(
    "--cochange-min",
    type=float,
    default=0.05,
    metavar="F",
    help="minimum blended co-change score to report (default: 0.05)",
)
parser.add_argument(
    "--cochange-top",
    type=int,
    default=10,
    metavar="N",
    help="max co-change pairs to report (default: 10)",
)
parser.add_argument(
    "--history-depth",
    type=int,
    default=2,
    metavar="N",
    help="depth of dirs to annotate with last commit (default: 2)",
)
parser.add_argument(
    "--history-commits",
    type=int,
    default=200,
    metavar="N",
    help="number of commits scanned for co-change per repo (default: 200)",
)
args = parser.parse_args()

depth_limit = args.max_depth
excludes = args.exclude
show_legend = args.legend
show_history = args.history
show_cochange = not args.no_cochange
cochange_min = args.cochange_min
cochange_top = args.cochange_top
history_depth = args.history_depth
history_commits = args.history_commits


# Registry shared by tree annotations and co-change evidence: a commit
# shown in full once is thereafter referred to as `^<sha>`.
_commit_full_printed: set[str] = set()


def _commit_ref(sha: str, date: str, subject: str) -> str:
    """
    Return a compact reference for a commit.

    The first occurrence of `sha` in the output is rendered in full as
    `<sha> <date> <subject>` (date omitted when empty). Later
    occurrences are collapsed to `^<sha>`, which points back to the
    first occurrence in the same output. `sha` may carry a
    `<submodule>@` prefix; the anchor preserves it so submodule commits
    with coincidentally equal short hashes remain distinguishable.
    """
    if sha in _commit_full_printed:
        return f"^{sha}"
    _commit_full_printed.add(sha)
    if date:
        return f"{sha} {date} {subject}"
    return f"{sha} {subject}" if subject else sha


def is_excluded(path: str) -> bool:
    """Return True if any path component matches an exclude pattern."""
    for p in path.split("/"):
        for pat in excludes:
            if fnmatch(p, pat):
                return True
    return False


# ---- Collect entries from a repo (root or submodule) ----
def collect_entries(prefix: str) -> list[tuple[str, str, bool]]:
    """
    Run `git ls-files -s` in the repo at `prefix` ('' means root) and
    return [(full_path, mode, is_gitlink), ...]. Returns an empty list
    when the submodule is uninitialized or git fails.
    """
    cmd = ["git"]
    if prefix:
        cmd += ["-C", prefix]
    cmd += ["ls-files", "-s"]
    try:
        out = subprocess.run(
            cmd, capture_output=True, text=True, check=True
        ).stdout.splitlines()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return []

    entries = []
    for line in out:
        meta, _, p = line.partition("\t")
        mode = meta.split()[0] if meta else ""
        full = f"{prefix}/{p}" if prefix else p
        entries.append((full, mode, mode == "160000"))
    return entries


# ---- Build tree from git ls-files -s, expanding submodules ----
tree: dict = {}
file_entries: dict[str, list] = defaultdict(list)
gitlink_paths: set[str] = set()
visited_submodules: set[str] = set()
# Ordered list of (repo_prefix, display_prefix) used for history mining.
# The root repo is represented by ("", "").
# display_prefix is used to prefix evidence and last-commit annotations;
# it is non-empty for submodules so the origin is unambiguous.
repo_prefixes: list[tuple[str, str]] = [("", "")]


def merge_entries(entries: list[tuple[str, str, bool]]) -> None:
    """Merge entries into the global tree / file_entries / gitlink_paths."""
    for full_path, mode, is_gitlink in entries:
        if is_excluded(full_path):
            continue
        if is_gitlink:
            gitlink_paths.add(full_path)
        parts = full_path.split("/")
        node = tree
        for d in parts[:-1]:
            node = node.setdefault(d, {})
        parent = "/".join(parts[:-1])
        fname = parts[-1]
        ext = fname.rsplit(".", 1)[-1] if "." in fname and not is_gitlink else ""
        file_entries[parent].append((fname, ext, is_gitlink))


# Root repo first
merge_entries(collect_entries(""))

# Then expand submodules breadth-first, skipping already-visited ones.
# A gitlink path is added to visited_submodules *before* its contents are
# collected, which prevents infinite recursion if a submodule somehow
# points back at an ancestor. Submodules nested inside submodules are
# pushed onto the same queue.
queue: list[str] = sorted(p for p in gitlink_paths if p not in visited_submodules)
while queue:
    sub = queue.pop(0)
    if sub in visited_submodules:
        continue
    visited_submodules.add(sub)
    sub_entries = collect_entries(sub)
    if sub_entries:
        # Only register repos that actually have a readable history.
        repo_prefixes.append((sub, sub))
    merge_entries(sub_entries)
    for full_path, _, is_gitlink in sub_entries:
        if is_gitlink and full_path not in visited_submodules:
            queue.append(full_path)


def owner_repo(path: str) -> tuple[str, str]:
    """
    Return (repo_prefix, rel_path) for the repository that owns `path`.
    The longest matching submodule prefix wins; otherwise the root repo
    owns the path. `rel_path` is the path relative to that repository.
    """
    best = ""
    for sub, _ in repo_prefixes[1:]:
        if (path == sub or path.startswith(sub + "/")) and len(sub) > len(best):
            best = sub
    if best:
        rel = path[len(best) + 1 :] if path.startswith(best + "/") else ""
        return best, rel
    return "", path


def ext_summary(entries: list) -> str:
    if not entries:
        return ""
    gitlinks = [f for f, _, g in entries if g]
    regular = [(f, e) for f, e, g in entries if not g]
    parts = [f"{f} (submodule)" for f in gitlinks]
    if regular:
        if len(regular) <= 2:
            parts.extend(f for f, _ in regular)
        else:
            counter = Counter(e for _, e in regular)
            items = counter.most_common(4)
            body = ", ".join(f"{'*.' + e if e else 'noext'}×{n}" for e, n in items)
            if len(counter) > 4:
                body += f", ...+{len(counter) - 4}"
            parts.append(body)
    return f"  [{', '.join(parts)}]" if parts else ""


# ---- History helpers (only run when --history) ----
def git(*cmd: str, cwd: str | None = None) -> str:
    """Run a git command, return stdout. Empty string on failure."""
    try:
        return subprocess.run(
            ["git", *cmd], capture_output=True, text=True, check=True, cwd=cwd
        ).stdout
    except (subprocess.CalledProcessError, FileNotFoundError):
        return ""


def last_commit_per_dir() -> dict[str, tuple[str, str, str]]:
    """
    Map directory path -> (sha, date, subject) of the most recent commit.

    For a directory inside a submodule, the submodule's own history is
    queried and the sha is prefixed with `<submodule>@`. For a
    directory in the root repo, the root history is queried (no prefix).
    The prefix disambiguates which repository the commit belongs to,
    since submodule SHAs live in a different object store. The caller
    (`emit`) collapses repeated commits to `^<sha>` via `_commit_ref`.

    The scan depth is `max(history_depth, min(depth_limit, 5))` so that
    directories displayed by emit() get their own history even when the
    user asked for a deeper tree than history_depth. The hard cap at 5
    keeps the number of `git log -1` calls bounded.
    """
    if not show_history:
        return {}
    dirs: list[str] = []
    scan_depth = max(history_depth, min(depth_limit, 5))

    dirs.append("")

    def walk(node: dict, prefix: str, depth: int):
        for name in sorted(node):
            abs_path = f"{prefix}{name}"
            d = depth + 1
            if d <= scan_depth:
                dirs.append(abs_path)
            walk(node[name], abs_path + "/", d)

    walk(tree, "", 0)

    result: dict[str, tuple[str, str, str]] = {}
    for d in dirs:
        owner, rel = owner_repo(d)
        # `rel` is "" when d is exactly a submodule root; in that case
        # query the submodule repo itself rather than its parent.
        path_arg = f"{rel}/" if rel else "."
        out = git(
            "log",
            "-1",
            "--format=%h %ad %s",
            "--date=short",
            "--",
            path_arg,
            cwd=owner if owner else None,
        ).strip()
        if not out:
            continue
        parts = out.split(" ", 2)
        sha = parts[0]
        date = parts[1] if len(parts) > 1 else ""
        subject = parts[2] if len(parts) > 2 else ""
        if owner:
            # Prefix with the submodule path so the SHA is unambiguous.
            sha = f"{owner}@{sha}"
        result[d] = (sha, date, subject)
    return result


# Bug-fix classifier: matches Conventional Commits style and free-form
# subjects containing bug/hotfix/revert.
_BUGFIX_RE = re.compile(r"(?:^|\s)(?:fix|bug|hotfix|revert)\b", re.IGNORECASE)


def _is_bugfix(subject: str) -> bool:
    return bool(_BUGFIX_RE.search(subject))


def _parent(path: str) -> str:
    return path.rsplit("/", 1)[0] if "/" in path else ""


def _is_pointer(path: str) -> bool:
    """True if the path is pointer-like: a gitlink or a *.lock file."""
    return path in gitlink_paths or path.endswith(".lock")


# Fixed constants. No CLI knobs: these are project-agnostic thresholds.
_BULK_FILES = 30  # commits touching more files are mechanical sweeps
_MIN_COMMITS = 2  # require at least 2 distinct commits per pair
_SPREAD_CAP = 5  # cap for the temporal spread term
_STRUCTURAL_BONUS = 1.25  # same-directory boost
_BUGFIX_WEIGHT = 2.0  # weight multiplier for bug-fix commits
_POINTER_BOTH = 0.5  # both sides pointer-like
_POINTER_ONE = 0.5**0.5  # one side pointer-like (~0.707)


def _scan_repo(
    repo_prefix: str,
    pair_counter: Counter,
    raw_counter: Counter,
    file_counts: Counter,
    commits_per_pair: dict,
    pair_last_evidence: dict,
) -> int:
    """
    Scan the last `history_commits` commits of one repo (root or
    submodule) and accumulate co-change counters. Paths from submodules
    are rebased onto the root path space. Evidence for submodule pairs
    is prefixed with `<submodule>@` so the origin repo is unambiguous.

    Returns the number of bulk commits skipped.
    """
    out = git(
        "log",
        f"-{history_commits}",
        "--name-only",
        "--pretty=format:__COMMIT__%H\t%s",
        cwd=repo_prefix if repo_prefix else None,
    )
    if not out:
        return 0

    skipped_bulk = 0
    current_files: list[str] = []
    current_subject = ""
    current_sha = ""
    evidence_prefix = f"{repo_prefix}@" if repo_prefix else ""

    def flush():
        nonlocal skipped_bulk
        raw_files = {f for f in current_files if f}
        if len(raw_files) < 2:
            return
        if len(raw_files) > _BULK_FILES:
            skipped_bulk += 1
            return
        # Rebase submodule paths onto the root path space and apply
        # exclusions on the rebased form.
        files = sorted(
            f"{repo_prefix}/{f}" if repo_prefix else f
            for f in raw_files
            if not is_excluded(f"{repo_prefix}/{f}" if repo_prefix else f)
        )
        if len(files) < 2:
            return
        weight = _BUGFIX_WEIGHT if _is_bugfix(current_subject) else 1.0
        for a, b in combinations(files, 2):
            pair_counter[(a, b)] += weight
            raw_counter[(a, b)] += 1
            file_counts[a] += weight
            file_counts[b] += weight
            commits_per_pair[(a, b)].add((repo_prefix, current_sha))
            if (a, b) not in pair_last_evidence:
                pair_last_evidence[(a, b)] = (
                    f"{evidence_prefix}{current_sha}",
                    current_subject,
                )

    for line in out.splitlines():
        if line.startswith("__COMMIT__"):
            flush()
            current_files = []
            header = line[len("__COMMIT__") :]
            current_sha, _, current_subject = header.partition("\t")
        elif line.strip():
            current_files.append(line.strip())
    flush()
    return skipped_bulk


def cochange_pairs() -> list[tuple[float, int, int, str, str, str]]:
    """
    Extract co-change pairs from the last `history_commits` commits of
    the root repo and of each initialized submodule, then merge them.

    Returns [(score, count, distinct_commits, file_a, file_b, evidence), ...]
    sorted by score desc, filtered by cochange_min and cochange_top.

    Score = jaccard * structural * spread * pointer
    where:
      - jaccard: weighted Jaccard similarity (bug-fix commits weight 2x)
      - structural: 1.25 if same directory, else 1.0
      - spread: min(distinct_commits, 5) / 5
      - pointer: 0.5 if both sides pointer-like, 0.707 if one side,
        else 1.0

    Pairs with fewer than 2 distinct commits are dropped entirely.
    Distinct commits are counted per (repo, sha) so that two different
    repos reusing the same short sha are not conflated.

    Evidence is the sha+subject of the most recent commit that actually
    contributed to the pair's co-change count, collected during the same
    pass as the counters (no extra git calls). For submodule pairs the
    sha is prefixed with the submodule path and '@'.

    Returns an empty list when --no-cochange is given.
    """
    if not show_history or not show_cochange:
        return []

    pair_counter: Counter = Counter()
    raw_counter: Counter = Counter()
    file_counts: Counter = Counter()
    commits_per_pair: dict[tuple[str, str], set] = defaultdict(set)
    pair_last_evidence: dict[tuple[str, str], tuple[str, str]] = {}

    total_skipped = 0
    for repo_prefix, _ in repo_prefixes:
        total_skipped += _scan_repo(
            repo_prefix,
            pair_counter,
            raw_counter,
            file_counts,
            commits_per_pair,
            pair_last_evidence,
        )

    if total_skipped:
        print(
            f"# (skipped {total_skipped} bulk commits touching > {_BULK_FILES} files)",
            file=sys.stderr,
        )

    items = []
    for (a, b), wcount in pair_counter.items():
        n_commits = len(commits_per_pair[(a, b)])
        if n_commits < _MIN_COMMITS:
            continue
        n = raw_counter[(a, b)]
        denom = file_counts[a] + file_counts[b] - wcount
        jaccard = wcount / denom if denom else 0.0
        if jaccard <= 0:
            continue
        structural = _STRUCTURAL_BONUS if _parent(a) == _parent(b) else 1.0
        spread = min(n_commits, _SPREAD_CAP) / _SPREAD_CAP
        a_ptr = _is_pointer(a)
        b_ptr = _is_pointer(b)
        if a_ptr and b_ptr:
            pointer = _POINTER_BOTH
        elif a_ptr or b_ptr:
            pointer = _POINTER_ONE
        else:
            pointer = 1.0
        score = jaccard * structural * spread * pointer
        if score < cochange_min:
            continue
        items.append((score, n, n_commits, a, b))

    items.sort(key=lambda t: (-t[0], -t[1], t[3], t[4]))
    items = items[:cochange_top]

    result = []
    for score, n, n_commits, a, b in items:
        sha, subject = pair_last_evidence.get((a, b), ("", ""))
        if sha:
            # sha may carry a "<submodule>@" prefix; shorten only the hash part
            if "@" in sha:
                prefix, _, digest = sha.partition("@")
                short = f"{prefix}@{digest[:7]}"
            else:
                short = sha[:7]
            evidence = _commit_ref(short, "", subject)
        else:
            evidence = ""
        result.append((score, n, n_commits, a, b, evidence))
    return result


def emit(
    node: dict,
    prefix: str = "",
    depth: int = 0,
    indent: int = 0,
    last_commits: dict | None = None,
    is_root: bool = False,
):
    last_commits = last_commits or {}

    if is_root:
        root_summary = ext_summary(file_entries.get("", []))
        root_note = ""
        if show_history and last_commits.get(""):
            sha, date, subject = last_commits[""]
            root_note = f"  (last: {_commit_ref(sha, date, subject)})"
        if root_summary or root_note:
            print(f"./{root_summary}{root_note}")
    for name in sorted(node):
        child = node[name]
        rel = name
        cur_depth = depth + 1
        abs_path = f"{prefix}{rel}"
        # Collapse single-child chains only while the current node has
        # no direct files. A node with direct files must keep its own
        # line so the [*.ext×n] summary is not silently dropped.
        while len(child) == 1 and not file_entries.get(abs_path):
            k = next(iter(child))
            child = child[k]
            rel += "/" + k
            cur_depth += 1
            abs_path = f"{prefix}{rel}"

        summary = ext_summary(file_entries.get(abs_path, []))
        pad = "  " * indent

        note = ""
        if show_history:
            info = last_commits.get(abs_path)
            if not info:
                owner, _ = owner_repo(abs_path)
                ancestor = abs_path
                while "/" in ancestor:
                    ancestor = ancestor.rsplit("/", 1)[0]
                    if last_commits.get(ancestor):
                        if owner_repo(ancestor)[0] == owner:
                            info = last_commits[ancestor]
                        break
            if info:
                sha, date, subject = info
                note = f"  (last: {_commit_ref(sha, date, subject)})"

        if cur_depth > depth_limit and child:
            n = len(child)
            print(f"{pad}{rel}/{summary}{note}  ... ({n} subdirs)")
            continue

        print(f"{pad}{rel}/{summary}{note}")

        if child:
            emit(
                child,
                prefix=abs_path + "/",
                depth=cur_depth,
                indent=indent + 1,
                last_commits=last_commits,
            )


# ---- Output ----
last_commits = last_commit_per_dir() if show_history else {}

if show_legend:
    legend = [
        "# source: git ls-files (tracked files only; untracked are absent)",
        "# dirs end with '/'; [*.ext×n] = direct file counts (few files named)",
        "# name (submodule) = git submodule; internals expanded recursively",
        "# a/b/ = collapsed single-child chain; ... = truncated at depth limit",
        f"# depth_limit={depth_limit}",
    ]
    if excludes:
        legend.append(f"# exclude={','.join(excludes)}")
    if show_history:
        legend.append(
            "# (last: <sha> <date> <subject>) = newest commit touching that dir;"
            " ^<sha> = same commit shown in full earlier"
        )
        if show_cochange:
            legend.append(
                f"# co-change: score >= {cochange_min:.2f} over last "
                f"{history_commits} commits per repo; "
                "jaccard × same_dir × spread × pointer (bug-fix 2x, "
                f"<{_MIN_COMMITS} commits dropped, bulk skipped)"
            )
            legend.append(
                "# evidence: commit that contributed to the pair's count"
                " (^<sha> = shown in full earlier)"
            )
    print("\n".join(legend))
    print("```")

emit(tree, last_commits=last_commits, is_root=True)

if show_history and show_cochange:
    pairs = cochange_pairs()
    if pairs:
        print()
        print(
            f"# ---- co-change coupling (score >= {cochange_min:.2f} "
            f"over last {history_commits} commits per repo) ----"
        )
        for score, n, commits, a, b, evidence in pairs:
            print(f"# {score:.2f}  ({n}x over {commits} commits)  {a}  <->  {b}")
            if evidence:
                print(f"#       evidence: {evidence}")

if show_legend:
    print("```")
