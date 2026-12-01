#!/usr/bin/env python3
"""Verify the pinned public Mermaid archive's embedded dependency inventory.

Reads local archives only; does not install packages or execute their contents.
The parser chunks are from a monorepo build. Their mismatch with the separately
published parser archive is recorded explicitly, rather than treated as a match.
"""
import base64
import hashlib
import json
from pathlib import Path
import re
import sys
import tarfile

ROOT = Path(__file__).resolve().parent.parent
LOCK = ROOT / "scripts/mermaid-vendor-lock.json"
LOCK_SHA256 = "5fa7e379f7815abd3ff8c93238f2c08974c6b57c99e5c3577188fa580a260b29"


def read_entry(archive, name, maximum):
    member = archive.getmember(name)
    if not member.isfile() or member.size > maximum:
        raise ValueError(f"Invalid archive entry: {name}")
    stream = archive.extractfile(member)
    if stream is None:
        raise ValueError(f"Missing archive entry: {name}")
    return stream.read()


def verified_archive(path, integrity):
    if path.is_symlink() or not path.is_file():
        raise ValueError("Archive must be a regular file")
    digest = base64.b64encode(hashlib.sha512(path.read_bytes()).digest()).decode()
    if "sha512-" + digest != integrity:
        raise ValueError("Archive integrity mismatch")
    return tarfile.open(path, "r:gz")


def main():
    if len(sys.argv) != 3:
        raise ValueError("usage: audit-mermaid-source-map.py MERMAID_ARCHIVE PARSER_ARCHIVE")
    if LOCK.is_symlink() or not LOCK.is_file():
        raise ValueError("Vendor lock must be a regular file")
    lock_bytes = LOCK.read_bytes()
    if hashlib.sha256(lock_bytes).hexdigest() != LOCK_SHA256:
        raise ValueError("Vendor lock integrity mismatch")
    lock = json.loads(lock_bytes)
    parser = next(c for c in lock["components"] if c["name"] == "@mermaid-js/parser")
    with verified_archive(Path(sys.argv[1]), lock["integrity"]) as mermaid, \
         verified_archive(Path(sys.argv[2]), parser["integrity"]) as parser_archive:
        raw = read_entry(mermaid, "package/dist/mermaid.min.js.map", 100_000_000)
        if hashlib.sha256(raw).hexdigest() != lock["sourceMapSHA256"]:
            raise ValueError("Source map integrity mismatch")
        source_map = json.loads(raw)
        sources, contents = source_map["sources"], source_map["sourcesContent"]
        if len(sources) != len(contents):
            raise ValueError("Source map entries and contents do not match")
        package = json.loads(read_entry(mermaid, "package/package.json", 1_000_000))
        parser_package = json.loads(read_entry(parser_archive, "package/package.json", 1_000_000))
        if package["version"] != lock["version"] or parser_package["version"] != parser["version"]:
            raise ValueError("Package version mismatch")
        if package["dependencies"].get("@mermaid-js/parser") != "^" + parser["version"]:
            raise ValueError("Mermaid parser dependency does not match the pinned inventory")
        identities, chunks, matches = set(), 0, 0
        nested = re.compile(r"node_modules/\.pnpm/([^/\s]+)/node_modules/")
        for source, content in zip(sources, contents):
            if "/.pnpm/" in source:
                identities.add(source.split("/.pnpm/", 1)[1].split("/", 1)[0])
            if source.startswith("../../parser/dist/"):
                chunks += 1
                identities.update(nested.findall(content or ""))
                name = "package/" + source.removeprefix("../../parser/")
                try:
                    actual = read_entry(parser_archive, name, 10_000_000)
                    matches += actual == (content or "").encode()
                except KeyError:
                    pass
        expected = {c["sourceIdentity"] for c in lock["components"] if c["name"] != "@mermaid-js/parser"}
        if identities != expected:
            raise ValueError(f"Dependency inventory mismatch: missing={sorted(identities - expected)} extra={sorted(expected - identities)}")
        if chunks != lock["embeddedParserChunks"] or matches != lock["embeddedParserArchiveMatches"]:
            raise ValueError("Embedded parser provenance changed")
        print(f"Verified {len(identities)} embedded package identities and {chunks} parser chunks; "
              f"{matches} chunks match the separately published parser archive.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, tarfile.TarError) as error:
        print(f"Mermaid source-map audit failed: {error}", file=sys.stderr)
        sys.exit(1)
