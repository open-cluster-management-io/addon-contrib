#!/usr/bin/env python3
"""Keep the installer Deployment's rerun annotations in sync with its values.

The AddOnTemplate's `jobset-helm-values` ConfigMap holds the Helm values files
for the upstream JobSet chart (every `<name>.yaml: |` block in the template).
Managed clusters only rerun Helm when the installer Deployment's pod template
changes, so the pod template carries:

  values-checksum   sha256 of the values files as written in the template
                    (changes when someone edits them)
  values-variables  every {{variable}} the values files use, e.g.
                    "a={{a}};b={{b}}" (OCM fills these in per cluster, so the
                    annotation changes when an AddOnDeploymentConfig changes)

OCM's template rendering is plain {{variable}} substitution with no functions,
so the checksum cannot be computed at render time; this script computes it.

Usage: update-values-checksum.py [--check] [path/to/addontemplate.yaml]
  --check  exit 1 if the annotations are out of date instead of rewriting them
"""

import hashlib
import re
import sys

CHECKSUM_KEY = "jobset-addon.open-cluster-management.io/values-checksum"
VARIABLES_KEY = "jobset-addon.open-cluster-management.io/values-variables"


def values_blocks(lines):
    """Return {name: dedented content} for every `<name>.yaml: |` block scalar."""
    blocks = {}
    for i, line in enumerate(lines):
        m = re.match(r"^(\s*)([\w.-]+\.yaml):\s*\|\s*$", line)
        if not m:
            continue
        name = m.group(2)
        key_indent = len(m.group(1))
        block = []
        for body in lines[i + 1:]:
            if body.strip() == "":
                block.append("")
                continue
            indent = len(body) - len(body.lstrip(" "))
            if indent <= key_indent:
                break
            block.append(body)
        while block and block[-1] == "":
            block.pop()
        if not block:
            sys.exit(f"{name} block is empty")
        strip = min(len(b) - len(b.lstrip(" ")) for b in block if b)
        blocks[name] = "\n".join(b[strip:] for b in block) + "\n"
    if not blocks:
        sys.exit("no `<name>.yaml: |` values blocks found")
    return blocks


def set_annotation(text, key, value):
    pattern = re.compile(r"^(\s*" + re.escape(key) + r":).*$", re.MULTILINE)
    if len(pattern.findall(text)) != 1:
        sys.exit(f"expected exactly one {key} annotation")
    return pattern.sub(lambda m: f'{m.group(1)} "{value}"', text)


def main():
    args = sys.argv[1:]
    check = "--check" in args
    args = [a for a in args if a != "--check"]
    path = args[0] if args else "deploy/addontemplate.yaml"

    with open(path, encoding="utf-8") as f:
        text = f.read()

    blocks = values_blocks(text.split("\n"))
    content = "".join(f"--- {name}\n{body}" for name, body in sorted(blocks.items()))
    checksum = "sha256:" + hashlib.sha256(content.encode()).hexdigest()
    names = sorted(set(re.findall(r"\{\{(\w+)\}\}", content)))
    variables = ";".join(f"{n}={{{{{n}}}}}" for n in names)

    updated = set_annotation(text, CHECKSUM_KEY, checksum)
    updated = set_annotation(updated, VARIABLES_KEY, variables)

    if updated == text:
        print(f"{path}: rerun annotations are up to date")
        return
    if check:
        print(f"{path}: rerun annotations are out of date; run `make update`")
        sys.exit(1)
    with open(path, "w", encoding="utf-8") as f:
        f.write(updated)
    print(f"{path}: updated rerun annotations")


if __name__ == "__main__":
    main()
