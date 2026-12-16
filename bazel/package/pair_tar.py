# SPDX-License-Identifier: Apache-2.0
"""Build a deterministic archive using the existing offline installer."""
import argparse
from contextlib import redirect_stdout
import gzip
import io
from pathlib import Path
import runpy
import shutil
import tarfile
from tempfile import TemporaryDirectory


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("installer", "weaver", "cue-archive", "weaver-license", "output", "checksum"):
        parser.add_argument(f"--{flag}", type=Path, required=True)
    parser.add_argument("--profile", required=True)
    parser.add_argument("--target", choices=("amd64", "arm64"), default="amd64")
    parser.add_argument("--stage-static-musl", action="store_true")
    args = parser.parse_args()
    installer = runpy.run_path(str(args.installer))
    digest = installer["digest"]
    with TemporaryDirectory(prefix=".weaver-package-", dir=args.output.parent) as temp:
        stage = Path(temp) / "weaver-cue"
        cue_input = Path(temp) / "cue-publisher.tar.gz"
        shutil.copyfile(args.cue_archive, cue_input)
        args.cue_archive, args.destination = cue_input, stage
        args.weaver_sha256 = digest(args.weaver)
        with redirect_stdout(io.StringIO()):
            installer["install"](args)
        if not args.stage_static_musl:
            licenses = stage / "licenses"
            licenses.mkdir()
            shutil.copyfile(args.weaver_license, licenses / "weaver.txt")
            with tarfile.open(args.cue_archive, "r:gz") as published:
                installer["copy_regular_member"](published, "LICENSE", licenses / "cue.txt")
        with args.output.open("xb") as output, gzip.GzipFile(
            filename="", mode="wb", fileobj=output, mtime=0
        ) as compressed, tarfile.open(
            fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT
        ) as archive:
            for path in sorted(stage.rglob("*")):
                name = path.relative_to(stage.parent).as_posix()
                info = archive.gettarinfo(str(path), name)
                info.uid = info.gid = info.mtime = 0
                info.uname = info.gname = ""
                if info.isdir():
                    info.mode = 0o755
                    archive.addfile(info)
                elif info.isfile():
                    info.mode = 0o755 if info.mode & 0o111 else 0o644
                    with path.open("rb") as source:
                        archive.addfile(info, source)
                else:
                    raise ValueError(f"unexpected staged entry: {name}")
    args.checksum.write_text(f"{digest(args.output)}  {args.output.name}\n", encoding="ascii")


if __name__ == "__main__":
    main()
