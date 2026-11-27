#!/usr/bin/env python3
"""Fetches the tree-sitter grammars lnxbenchd colors code with (D-008).

Each grammar is downloaded as a tarball of one pinned commit (no history),
checked against its SHA-256, and only what the build needs is kept, under
Sources/Grammars/<name>/ (not in git): the parser and scanner sources with
their headers, the licence, and a header declaring the language function.

    scripts/grammars.py            fetch what's missing (make grammars)
    scripts/grammars.py --queries  also write Sources/BenchSyntax/Queries.swift
                                   and Licenses/grammars/ from the tarballs,
                                   after changing a pin (commit those)

The pins are the commits upstream Workbench's CodeEditLanguages 0.1.21 was
built from, so the parsers match the Mac's. The highlight queries are each
grammar's own (MIT), not CodeEditLanguages' (no licence).
"""
import hashlib
import io
import os
import sys
import tarfile
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CACHE = os.path.join(ROOT, ".build", "grammar-tarballs")
OUT = os.path.join(ROOT, "Sources", "Grammars")

# name, GitHub repo, commit, tarball SHA-256,
# [(language function, its src folder in the repo)], extra files kept
# (included by a scanner, not compiled), [(query name, path in the repo)].
GRAMMARS = [
    ("bash", "tree-sitter/tree-sitter-bash", "49c31006d8307dcb12bc5770f35b6d5b9e2be68e",
     "330364d1376a32a71464574e3598a6db251935b95c699485f51835f8b442a1f3",
     [("tree_sitter_bash", "src")], [], [("bash", "queries/highlights.scm")]),
    ("c", "tree-sitter/tree-sitter-c", "212a80f86452bb1316324fa0db730cf52f29e05a",
     "b01f1f35fbac8c2f724e5ae2cdbda6b9f0f340fbc16a34c90be7b017d6b006a0",
     [("tree_sitter_c", "src")], [], [("c", "queries/highlights.scm")]),
    ("css", "tree-sitter/tree-sitter-css", "98c7b3dceb24f1ee17f1322f3947e55638251c37",
     "bc19b7cf6c769b8a433d6ccb21ece482a68a3c6c93c78cd06a026f0d4ea355b6",
     [("tree_sitter_css", "src")], [], [("css", "queries/highlights.scm")]),
    ("dockerfile", "camdencheek/tree-sitter-dockerfile", "33e22c33bcdbfc33d42806ee84cfd0b1248cc392",
     "ac5ada9d2ece1b3674c51130b783875e42b1505c63d2155186c047783edcafaa",
     [("tree_sitter_dockerfile", "src")], [], [("dockerfile", "queries/highlights.scm")]),
    ("go", "tree-sitter/tree-sitter-go", "ff86c7f1734873c8c4874ca4dd95603695686d7a",
     "f20c1fa2e0c393e87a23ba3bc13c502f7915cbe74f125b3a0e0616549d2a2432",
     [("tree_sitter_go", "src")], [], [("go", "queries/highlights.scm")]),
    ("gomod", "camdencheek/tree-sitter-go-mod", "bbe2fe3be4b87e06a613e685250f473d2267f430",
     "e13012d9ef9463992eeebf440306e10c60e60c9d657524a54cf07308e7786f3b",
     [("tree_sitter_gomod", "src")], [], [("gomod", "queries/highlights.scm")]),
    ("html", "tree-sitter/tree-sitter-html", "d742025fa2d8e6100f134a6ea990443aa1f074b3",
     "e413710a8532fe7267a28378f638bcbc901188ccae856f074192e87f7fb35aae",
     [("tree_sitter_html", "src")], [], [("html", "queries/highlights.scm")]),
    ("javascript", "tree-sitter/tree-sitter-javascript", "f1e5a09b8d02f8209a68249c93f0ad647b228e6e",
     "990407b12470c90b9704bb4f063da483076d7652bca85b44708a86ff6a20898d",
     [("tree_sitter_javascript", "src")], [],
     [("javascript", "queries/highlights.scm"), ("jsx", "queries/highlights-jsx.scm")]),
    ("json", "tree-sitter/tree-sitter-json", "3fef30de8aee74600f25ec2e319b62a1a870d51e",
     "6b6c5f421a1518f6c51044666eb793a7540a206992cbe1a45f2d5fe9ecf31334",
     [("tree_sitter_json", "src")], [], [("json", "queries/highlights.scm")]),
    ("markdown", "tree-sitter-grammars/tree-sitter-markdown", "5cdc549ab8f461aff876c5be9741027189299cec",
     "365fb89d2911ac68d929bed30fe27f31f7738588dae6dda9c6b10800d5842932",
     [("tree_sitter_markdown", "tree-sitter-markdown/src")], [],
     [("markdown", "tree-sitter-markdown/queries/highlights.scm")]),
    ("python", "tree-sitter/tree-sitter-python", "4bfdd9033a2225cc95032ce77066b7aeca9e2efc",
     "d815b5ecbe3a098ac62127922d617c46ba400347a711d26396fba58e728380b6",
     [("tree_sitter_python", "src")], [], [("python", "queries/highlights.scm")]),
    ("rust", "tree-sitter/tree-sitter-rust", "79456e6080f50fc1ca7c21845794308fa5d35a51",
     "af065b09ae5ff7a062a9859d6e21c14679445344c1272c9c0a8aeed21c71bbe5",
     [("tree_sitter_rust", "src")], [], [("rust", "queries/highlights.scm")]),
    ("sql", "DerekStride/tree-sitter-sql", "fd70fb358d164cd93fbe2674a9cca276dc5203f7",
     "e4061270f466b33a99015185da3fd783bfd0acc06b21d0da907ce5929e375fdd",
     [("tree_sitter_sql", "src")], [], [("sql", "queries/highlights.scm")]),
    ("swift", "alex-pinkus/tree-sitter-swift", "eda05af7ac41adb4eb19c346883c0fa32fe3bdd8",
     "9843b13e9ae1fe45895dc9a85982b86cc569cf1ea17e0238526a1c1d81f57932",
     [("tree_sitter_swift", "src")], [], [("swift", "queries/highlights.scm")]),
    ("toml", "cengelbart39/tree-sitter-toml", "28db724e8e30920638b46d408c0fbac007ac6a62",
     "21364faa750f17fd934316929bb3c48db434e78541a635d69a02306fbabd68eb",
     [("tree_sitter_toml", "src")], [], [("toml", "queries/highlights.scm")]),
    ("typescript", "tree-sitter/tree-sitter-typescript", "d847898fec3fe596798c9fda55cb8c05a799001a",
     "c695dd926a1d7cb1258eba85fdf66dfdae8b15d7debe2f85cf3339ae2c5f0751",
     [("tree_sitter_typescript", "typescript/src"), ("tree_sitter_tsx", "tsx/src")], ["common/scanner.h"],
     [("typescript", "queries/highlights.scm")]),
    ("yaml", "tree-sitter-grammars/tree-sitter-yaml", "7b03feefd36b5f155465ca736c6304aca983b267",
     "2dc24eb8fde0827d808a8b196e4c4e1450125df46bb37cadc2b817dff21d36b3",
     [("tree_sitter_yaml", "src")], ["src/schema.core.c"], [("yaml", "queries/highlights.scm")]),
]


def tarball(name, repo, commit, sha256):
    os.makedirs(CACHE, exist_ok=True)
    path = os.path.join(CACHE, f"{name}-{commit[:12]}.tar.gz")
    if not os.path.exists(path):
        url = f"https://codeload.github.com/{repo}/tar.gz/{commit}"
        with urllib.request.urlopen(url, timeout=120) as response:
            data = response.read()
        with open(path + ".part", "wb") as f:
            f.write(data)
        os.replace(path + ".part", path)
    with open(path, "rb") as f:
        data = f.read()
    digest = hashlib.sha256(data).hexdigest()
    if digest != sha256:
        os.remove(path)
        sys.exit(f"{name}: tarball SHA-256 is {digest}, expected {sha256}")
    return tarfile.open(fileobj=io.BytesIO(data), mode="r:gz")


def members(archive):
    """The archive's regular files, by path without the top folder."""
    found = {}
    for member in archive.getmembers():
        parts = member.name.split("/", 1)
        if member.isfile() and len(parts) == 2:
            found[parts[1]] = member
    return found


def safe_join(base, relative):
    target = os.path.normpath(os.path.join(base, relative))
    if not target.startswith(base + os.sep):
        sys.exit(f"refusing path outside {base}: {relative}")
    return target


def extract(name, archive, files, languages, extras):
    folder = os.path.join(OUT, name)
    wanted = []
    for _, src in languages:
        for path in files:
            inside = path[len(src) + 1:] if path.startswith(src + "/") else None
            if inside is None:
                continue
            if inside in ("parser.c", "scanner.c") or (inside.endswith(".h") and "/" not in inside.replace("tree_sitter/", "")):
                wanted.append(path)
    wanted += extras
    licence = next((p for p in ("LICENSE", "LICENSE.md", "LICENSE.txt") if p in files), None)
    if not licence:
        sys.exit(f"{name}: no licence file")
    wanted.append(licence)
    staging = folder + ".part"
    if os.path.exists(staging):
        for dirpath, dirnames, filenames in os.walk(staging, topdown=False):
            for f in filenames:
                os.remove(os.path.join(dirpath, f))
            for d in dirnames:
                os.rmdir(os.path.join(dirpath, d))
        os.rmdir(staging)
    for path in wanted:
        if path not in files:
            sys.exit(f"{name}: {path} isn't in the tarball")
        target = safe_join(staging, "LICENSE" if path == licence else path)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with archive.extractfile(files[path]) as source, open(target, "wb") as out:
            out.write(source.read())
    os.makedirs(os.path.join(staging, "include"), exist_ok=True)
    with open(os.path.join(staging, "include", f"grammar_{name}.h"), "w") as f:
        f.write("// Written by scripts/grammars.py.\n#pragma once\ntypedef struct TSLanguage TSLanguage;\n")
        for function, _ in languages:
            f.write(f"const TSLanguage *{function}(void);\n")
    if os.path.exists(folder):
        for dirpath, dirnames, filenames in os.walk(folder, topdown=False):
            for f in filenames:
                os.remove(os.path.join(dirpath, f))
            for d in dirnames:
                os.rmdir(os.path.join(dirpath, d))
        os.rmdir(folder)
    os.replace(staging, folder)


def swift_string(text):
    hashes = "#"
    while f'"{hashes}' in text or f'{hashes}"' in text:
        hashes += "#"
    return f'{hashes}"""\n{text}\n"""{hashes}'


def main():
    write_queries = "--queries" in sys.argv
    queries = {}
    licences = {}
    for name, repo, commit, sha256, languages, extras, query_paths in GRAMMARS:
        stamp = os.path.join(OUT, name, ".commit")
        if not write_queries and os.path.exists(stamp) and open(stamp).read().strip() == commit:
            continue
        archive = tarball(name, repo, commit, sha256)
        files = members(archive)
        extract(name, archive, files, languages, extras)
        with open(stamp, "w") as f:
            f.write(commit + "\n")
        for query, path in query_paths:
            queries[query] = archive.extractfile(files[path]).read().decode("utf-8")
        with open(os.path.join(OUT, name, "LICENSE"), encoding="utf-8") as f:
            licences[name] = (repo, commit, f.read())
        print(f"grammar {name}: {repo} @ {commit[:12]}")
    if not write_queries:
        return
    swift = os.path.join(ROOT, "Sources", "BenchSyntax", "Queries.swift")
    with open(swift, "w", encoding="utf-8") as f:
        f.write("// Written by scripts/grammars.py --queries; don't edit by hand.\n")
        f.write("// Each grammar's own queries/highlights*.scm at its pinned commit (MIT;\n")
        f.write("// licences in Licenses/grammars/).\n\n")
        f.write("enum Queries {\n    static let highlights: [String: String] = [\n")
        for query in sorted(queries):
            f.write(f'        "{query}": {swift_string(queries[query])},\n')
        f.write("    ]\n}\n")
    folder = os.path.join(ROOT, "Licenses", "grammars")
    os.makedirs(folder, exist_ok=True)
    for name, (repo, commit, text) in sorted(licences.items()):
        with open(os.path.join(folder, f"tree-sitter-{name}.txt"), "w", encoding="utf-8") as f:
            f.write(f"https://github.com/{repo} @ {commit}\n\n{text}")
    print(f"wrote {swift} and {folder}")


if __name__ == "__main__":
    main()
