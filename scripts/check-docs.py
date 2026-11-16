#!/usr/bin/env python3
"""Documentation checks (`just docs`): the docs/ bundle follows the Open
Knowledge Format v0.2 as MiSTerStation's does (its tests/okf_docs.rs is
the reference):

* every concept document (docs/*.md but index.md and log.md) starts with
  a YAML frontmatter block holding a non-empty `type`;
* docs/index.md carries only `okf_version` and lists every concept
  document; docs/log.md starts with `# Directory Update Log`;
* every relative link of docs/*.md and README.md resolves.

Standard library only. Exits 1 with one line per problem.
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DOCS = os.path.join(ROOT, "docs")
LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")


def frontmatter(text):
    if not text.startswith("---\n"):
        return None
    end = text.find("\n---\n", 3)
    return None if end < 0 else text[4:end + 1]


def links(path, text, problems):
    # code spans and fences are not links
    text = re.sub(r"```.*?```", "", text, flags=re.S)
    text = re.sub(r"`[^`]*`", "", text)
    for target in LINK.findall(text):
        if re.match(r"^[a-z][a-z0-9+.-]*:", target) or target.startswith("#"):
            continue
        rel = target.split("#", 1)[0]
        if not os.path.exists(os.path.join(os.path.dirname(path), rel)):
            problems.append(f"{os.path.relpath(path, ROOT)}: broken link {target}")


def main():
    problems = []
    names = sorted(n for n in os.listdir(DOCS) if n.endswith(".md"))
    concepts = [n for n in names if n not in ("index.md", "log.md")]
    for name in names:
        path = os.path.join(DOCS, name)
        with open(path, encoding="utf-8") as f:
            text = f.read()
        fm = frontmatter(text)
        if name == "index.md":
            keys = [l.split(":", 1)[0] for l in (fm or "").splitlines() if l and not l.startswith(" ")]
            if keys != ["okf_version"]:
                problems.append(f"docs/index.md: the frontmatter holds only okf_version (found {keys})")
            for c in concepts:
                if f"]({c})" not in text:
                    problems.append(f"docs/index.md: {c} is not listed")
        elif name == "log.md":
            if fm is not None or not text.startswith("# Directory Update Log\n"):
                problems.append("docs/log.md: no frontmatter, starts with '# Directory Update Log'")
        else:
            if fm is None:
                problems.append(f"docs/{name}: no frontmatter")
            elif not re.search(r"^type:[ \t]*\S", fm, flags=re.M):
                problems.append(f"docs/{name}: no `type` in the frontmatter")
        links(path, text, problems)
    readme = os.path.join(ROOT, "README.md")
    with open(readme, encoding="utf-8") as f:
        links(readme, f.read(), problems)
    for p in problems:
        print(p)
    print(f"docs: {len(names)} documents, {len(problems)} problems")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
