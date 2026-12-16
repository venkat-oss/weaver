# SPDX-License-Identifier: Apache-2.0
"""Build an offline OCI image layout from a validated static pair archive."""

import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import tarfile
import tempfile


ROOT = "weaver-cue/"
SOURCE_FILES = {
    "libexec/weaver": 0o755, "libexec/cue": 0o755,
    "licenses/weaver.txt": 0o644, "licenses/cue.txt": 0o644, "receipt.json": 0o644,
}
BIN_DIR = "/opt/weaver/libexec"
INDEX_TYPE = "application/vnd.oci.image.index.v1+json"
MANIFEST_TYPE = "application/vnd.oci.image.manifest.v1+json"
CONFIG_TYPE = "application/vnd.oci.image.config.v1+json"
LAYER_TYPE = "application/vnd.oci.image.layer.v1.tar+gzip"


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8")


def digest(source):
    source.seek(0)
    result = "sha256:" + hashlib.file_digest(source, "sha256").hexdigest()
    source.seek(0)
    return result


def descriptor(media_type, source, size):
    return {"mediaType": media_type, "digest": digest(source), "size": size}


def tar_entry(output, name, mode, size=0, source=None):
    item = tarfile.TarInfo(name)
    item.type = tarfile.DIRTYPE if source is None else tarfile.REGTYPE
    item.mode, item.size = mode, size
    output.addfile(item, source)


def layer(source, destination, arch):
    with tarfile.open(source, "r:gz") as pair, tarfile.open(
        fileobj=destination, mode="w", format=tarfile.USTAR_FORMAT
    ) as output:
        entries = pair.getmembers()
        names = {item.name for item in entries}
        expected = {ROOT + name for name in (*SOURCE_FILES, "weaver", "libexec", "licenses")}
        if len(entries) != len(expected) or names != expected:
            raise ValueError("unexpected static pair archive layout")
        hashes = {}
        for name, mode in SOURCE_FILES.items():
            item = pair.getmember(ROOT + name)
            if not item.isfile() or item.mode != mode or not item.size:
                raise ValueError(f"invalid static pair member: {name}")
            with pair.extractfile(item) as member:
                hashes[name] = digest(member)[len("sha256:"):]
        item = pair.getmember(ROOT + "receipt.json")
        if item.size > 8192:
            raise ValueError("invalid static pair receipt size")
        with pair.extractfile(item) as receipt_file:
            receipt = json.load(receipt_file)
        if (
            receipt.get("format") != "weaver-static-linux-pair/v1"
            or receipt.get("target") != f"linux/{arch}"
            or receipt.get("weaverSha256") != hashes["libexec/weaver"]
            or receipt.get("cueSha256") != hashes["libexec/cue"]
            or receipt.get("licenseSha256") != {
                name: hashes[f"licenses/{name}.txt"] for name in ("cue", "weaver")
            }
        ):
            raise ValueError("static pair receipt does not match layer inputs")
        for directory in ("opt", "opt/weaver", "opt/weaver/libexec", "opt/weaver/licenses", "tmp"):
            tar_entry(output, directory, 0o1777 if directory == "tmp" else 0o755)
        for name, mode in SOURCE_FILES.items():
            item = pair.getmember(ROOT + name)
            with pair.extractfile(item) as member:
                tar_entry(output, "opt/weaver/" + name, mode, item.size, member)


def package(pair, output, arch):
    with tempfile.TemporaryFile(dir=output.parent) as uncompressed, tempfile.TemporaryFile(
        dir=output.parent
    ) as compressed:
        layer(pair, uncompressed, arch)
        diff_id = digest(uncompressed)
        with gzip.GzipFile(fileobj=compressed, filename="", mode="wb", mtime=0) as stream:
            while chunk := uncompressed.read(1024 * 1024):
                stream.write(chunk)
        layer_desc = descriptor(LAYER_TYPE, compressed, compressed.tell())
        platform = {"architecture": arch, "os": "linux"}
        config = encode({
            **platform,
            "config": {
                "Entrypoint": [f"{BIN_DIR}/weaver"],
                "Env": [f"PATH={BIN_DIR}", "HOME=/tmp", "CUE_REGISTRY=none"],
                "User": "65532:65532",
                "WorkingDir": "/tmp",
            },
            "rootfs": {"type": "layers", "diff_ids": [diff_id]},
        })
        config_desc = descriptor(CONFIG_TYPE, io.BytesIO(config), len(config))
        manifest = encode({
            "schemaVersion": 2, "mediaType": MANIFEST_TYPE,
            "config": config_desc, "layers": [layer_desc],
        })
        manifest_desc = descriptor(MANIFEST_TYPE, io.BytesIO(manifest), len(manifest))
        index = encode({
            "schemaVersion": 2, "mediaType": INDEX_TYPE,
            "manifests": [{**manifest_desc, "platform": platform}],
        })
        with tarfile.open(output, "x", format=tarfile.USTAR_FORMAT) as layout:
            tar_entry(layout, "blobs", 0o755)
            tar_entry(layout, "blobs/sha256", 0o755)
            for name, content in (
                ("oci-layout", b'{"imageLayoutVersion":"1.0.0"}'),
                ("index.json", index),
                ("blobs/" + config_desc["digest"].replace(":", "/"), config),
                ("blobs/" + manifest_desc["digest"].replace(":", "/"), manifest),
            ):
                tar_entry(layout, name, 0o644, len(content), io.BytesIO(content))
            tar_entry(
                layout, "blobs/" + layer_desc["digest"].replace(":", "/"),
                0o644, layer_desc["size"], compressed,
            )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--arch", choices=("amd64", "arm64"), required=True)
    args = parser.parse_args()
    package(args.pair, args.output, args.arch)
