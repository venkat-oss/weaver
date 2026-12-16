# SPDX-License-Identifier: Apache-2.0
"""Verify the OCI layout descriptor chain and member identity."""
import gzip
import hashlib
import json
from pathlib import Path
import sys
import tarfile
from tempfile import TemporaryFile


def verify(path, arch="amd64"):
    with tarfile.open(path, "r:") as layout:
        entries = layout.getmembers()
        assert len(entries) == 7 and all(m.uid == m.gid == m.mtime == 0 for m in entries)
        assert {m.name for m in entries if m.isdir()} == {"blobs", "blobs/sha256"}

        def json_entry(name):
            with layout.extractfile(name) as stream:
                return json.load(stream)

        def checked(desc):
            algo, key = desc["digest"].split(":")
            assert algo == "sha256"
            entry = layout.getmember(f"blobs/sha256/{key}")
            assert entry.isfile() and entry.size == desc["size"]
            with layout.extractfile(entry) as stream:
                assert hashlib.file_digest(stream, "sha256").hexdigest() == key
            return layout.extractfile(entry)

        assert json_entry("oci-layout") == {"imageLayoutVersion": "1.0.0"}
        index = json_entry("index.json")
        assert index["schemaVersion"] == 2 and index["mediaType"] == "application/vnd.oci.image.index.v1+json"
        manifest, = index["manifests"]
        assert manifest["platform"] == {"os": "linux", "architecture": arch}
        assert manifest["mediaType"] == "application/vnd.oci.image.manifest.v1+json"
        with checked(manifest) as stream:
            manifest = json.load(stream)
        assert manifest["schemaVersion"] == 2
        assert manifest["config"]["mediaType"] == "application/vnd.oci.image.config.v1+json"
        with checked(manifest["config"]) as stream:
            config = json.load(stream)
        assert config["architecture"] == arch and config["os"] == "linux"
        assert config["config"] == {
            "Entrypoint": ["/opt/weaver/libexec/weaver"],
            "Env": ["PATH=/opt/weaver/libexec", "HOME=/tmp", "CUE_REGISTRY=none"],
            "User": "65532:65532", "WorkingDir": "/tmp",
        }
        layer, = manifest["layers"]
        assert layer["mediaType"] == "application/vnd.oci.image.layer.v1.tar+gzip"
        with checked(layer) as compressed, gzip.GzipFile(fileobj=compressed) as stream, TemporaryFile() as raw:
            while chunk := stream.read(1024 * 1024):
                raw.write(chunk)
            raw.seek(0)
            diff_id = "sha256:" + hashlib.file_digest(raw, "sha256").hexdigest()
            assert config["rootfs"] == {"type": "layers", "diff_ids": [diff_id]}
            raw.seek(0)
            with tarfile.open(fileobj=raw, mode="r:") as archive:
                names = archive.getnames()
                assert len(names) == len(set(names)) == 10
                assert archive.getmember("tmp").isdir() and archive.getmember("tmp").mode == 0o1777
                with archive.extractfile("opt/weaver/receipt.json") as receipt_file:
                    receipt = json.load(receipt_file)
                assert receipt["target"] == f"linux/{arch}"

                def member_sha(name, mode):
                    member = archive.getmember("opt/weaver/" + name)
                    assert member.isfile() and member.mode == mode
                    with archive.extractfile(member) as data:
                        return hashlib.file_digest(data, "sha256").hexdigest()

                assert member_sha("libexec/weaver", 0o755) == receipt["weaverSha256"]
                assert member_sha("libexec/cue", 0o755) == receipt["cueSha256"]
                for name in ("weaver", "cue"):
                    assert member_sha(f"licenses/{name}.txt", 0o644) == receipt["licenseSha256"][name]


if __name__ == "__main__":
    from python.runfiles import runfiles

    verify(Path(runfiles.Create().Rlocation(sys.argv[1])))
