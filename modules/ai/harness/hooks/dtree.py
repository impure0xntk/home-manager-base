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
     they are meaningful boundaries.

  2. Last-commit annotation per directory
     Answers "is this area hot right now?" without reading any file.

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

  4. Evidence annotation
     For each reported pair, the subject of the most recent commit that
     *contributed to the pair's co-change count* is attached as a
     one-line hint. This is distinct from "the most recent commit that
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
    --history-commits N Commits scanned for co-change (default: 200)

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
    help="number of commits scanned for co-change (default: 200)",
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


def is_excluded(path: str) -> bool:
    """Return True if any path component matches an exclude pattern."""
    for p in path.split("/"):
        for pat in excludes:
            if fnmatch(p, pat):
                return True
    return False


# ---- Build tree from git ls-files -s ----
ls_out = subprocess.run(
    ["git", "ls-files", "-s"], capture_output=True, text=True, check=True
).stdout.splitlines()

tree: dict = {}
file_entries: dict[str, list] = defaultdict(list)
gitlink_paths: set[str] = set()

for line in ls_out:
    meta, _, p = line.partition("\t")
    mode = meta.split()[0] if meta else ""
    is_gitlink = mode == "160000"

    if is_excluded(p):
        continue
    if is_gitlink:
        gitlink_paths.add(p)
    parts = p.split("/")
    node = tree
    for d in parts[:-1]:
        node = node.setdefault(d, {})
    parent = "/".join(parts[:-1])
    fname = parts[-1]
    ext = fname.rsplit(".", 1)[-1] if "." in fname and not is_gitlink else ""
    file_entries[parent].append((fname, ext, is_gitlink))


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
def git(*cmd: str) -> str:
    """Run a git command, return stdout. Empty string on failure."""
    try:
        return subprocess.run(
            ["git", *cmd], capture_output=True, text=True, check=True
        ).stdout
    except subprocess.CalledProcessError:
        return ""


def last_commit_per_dir() -> dict[str, str]:
    """Map directory path -> short one-line summary of most recent commit."""
    if not show_history:
        return {}
    dirs: list[str] = []

    def walk(node: dict, prefix: str, depth: int):
        for name in sorted(node):
            abs_path = f"{prefix}{name}"
            d = depth + 1
            if d <= history_depth:
                dirs.append(abs_path)
            walk(node[name], abs_path + "/", d)

    walk(tree, "", 0)

    result: dict[str, str] = {}
    for d in dirs:
        out = git(
            "log",
            "-1",
            "--format=%h %ad %s",
            "--date=short",
            "--",
            f"{d}/",
        ).strip()
        if out:
            result[d] = out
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


def cochange_pairs() -> list[tuple[float, int, int, str, str, str]]:
    """
    Extract co-change pairs from the last `history_commits` commits.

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

    Evidence is the sha+subject of the most recent commit that actually
    contributed to the pair's co-change count, collected during the same
    pass as the counters (no extra git calls).

    Returns an empty list when --no-cochange is given, so callers do not
    need to check the flag themselves.
    """
    if not show_history or not show_cochange:
        return []

    out = git(
        "log",
        f"-{history_commits}",
        "--name-only",
        "--pretty=format:__COMMIT__%H\t%s",
    )
    if not out:
        return []

    pair_counter: Counter = Counter()  # weighted count
    raw_counter: Counter = Counter()  # unweighted count
    file_counts: Counter = Counter()  # weighted marginal
    commits_per_pair: dict[tuple[str, str], set] = defaultdict(set)
    pair_last_evidence: dict[tuple[str, str], tuple[str, str]] = {}
    current_files: list[str] = []
    current_subject = ""
    current_sha = ""
    skipped_bulk = 0

    def flush():
        nonlocal skipped_bulk
        files = sorted({f for f in current_files if f and not is_excluded(f)})
        if len(files) < 2:
            return
        if len(files) > _BULK_FILES:
            skipped_bulk += 1
            return
        weight = _BUGFIX_WEIGHT if _is_bugfix(current_subject) else 1.0
        for a, b in combinations(files, 2):
            pair_counter[(a, b)] += weight
            raw_counter[(a, b)] += 1
            file_counts[a] += weight
            file_counts[b] += weight
            commits_per_pair[(a, b)].add(current_sha)
            if (a, b) not in pair_last_evidence:
                pair_last_evidence[(a, b)] = (current_sha, current_subject)

    for line in out.splitlines():
        if line.startswith("__COMMIT__"):
            flush()
            current_files = []
            header = line[len("__COMMIT__") :]
            current_sha, _, current_subject = header.partition("\t")
        elif line.strip():
            current_files.append(line.strip())
    flush()

    if skipped_bulk:
        print(
            f"# (skipped {skipped_bulk} bulk commits touching > {_BULK_FILES} files)",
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
        evidence = f"{sha[:7]} {subject}" if sha else ""
        result.append((score, n, n_commits, a, b, evidence))
    return result


def emit(
    node: dict,
    prefix: str = "",
    depth: int = 0,
    indent: int = 0,
    last_commits: dict | None = None,
):
    last_commits = last_commits or {}
    for name in sorted(node):
        child = node[name]
        rel = name
        cur_depth = depth + 1
        while len(child) == 1:
            k = next(iter(child))
            child = child[k]
            rel += "/" + k
            cur_depth += 1

        abs_path = f"{prefix}{rel}"
        summary = ext_summary(file_entries.get(abs_path, []))
        pad = "  " * indent

        note = ""
        if show_history:
            first = abs_path.split("/")[0]
            info = last_commits.get(abs_path) or last_commits.get(first)
            if info:
                note = f"  (last: {info})"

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
        "# dirs end with '/'",
        "# [*.ext×n] = direct file counts; few files are named",
        "# name (submodule) = git submodule",
        "# a/b/ = collapsed single-child chain (may span depth limit)",
        "# ... = truncated at depth limit",
        f"# depth_limit={depth_limit}",
    ]
    if excludes:
        legend.append(f"# exclude={','.join(excludes)}")
    if show_history:
        legend.append(
            "# (last: <sha> <date> <subject>) = most recent commit touching that dir"
        )
        if show_cochange:
            legend.append(
                f"# co-change score >= {cochange_min:.2f} over last "
                f"{history_commits} commits"
            )
            legend.append(
                "# score = jaccard * same_dir_bonus * spread * pointer; "
                "bug-fix commits weighted 2x; "
                f"pairs with < {_MIN_COMMITS} commits dropped; "
                "pointer pairs attenuated (both=0.5, one=~0.71); "
                "bulk commits skipped"
            )
            legend.append(
                "# evidence = most recent commit that contributed to the pair's count"
            )
    print("\n".join(legend))
    print("```")

emit(tree, last_commits=last_commits)

if show_history and show_cochange:
    pairs = cochange_pairs()
    if pairs:
        print()
        print(
            f"# ---- co-change coupling (score >= {cochange_min:.2f} "
            f"over last {history_commits} commits) ----"
        )
        for score, n, commits, a, b, evidence in pairs:
            print(f"# {score:.2f}  ({n}x over {commits} commits)  {a}  <->  {b}")
            if evidence:
                print(f"#       evidence: {evidence}")

if show_legend:
    print("```")
