#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Adversarial qualification of the test-only fresh role binder."""
import copy
import hashlib
import json
import pathlib
import runpy
import shutil
import subprocess
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
M = runpy.run_path(str(HERE / "qualify-fixed-metric-naming-profile.py"))
SOURCE = "7fd66a3c6a32c906ca4c6facb5d2e6507de76b31"
FORMAT = M["RECEIPT_FORMAT"]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def main():
    with tempfile.TemporaryDirectory(prefix="weaver-receipt-negative-") as tmp:
        top = pathlib.Path(tmp)
        roles = top / "evidence"
        roles.mkdir()
        receipt = top / "receipt.json"
        true = pathlib.Path("/usr/bin/true").read_bytes()
        false = pathlib.Path("/usr/bin/false").read_bytes()
        ready = dict(format=FORMAT, source=SOURCE, roles={
            "default": {"path": "default", "sha256": digest(true)},
            "alloff": {"path": "alloff", "sha256": digest(false)},
        })
        tests = {}

        def reset():
            for p in roles.iterdir():
                p.unlink()
            (roles/"source.txt").write_text(SOURCE+"\n")
            for name,data in (("default",true),("alloff",false)):
                f=roles/name
                f.write_bytes(data)
                f.chmod(0o555)
            if receipt.exists() or receipt.is_symlink():
                receipt.unlink()
            receipt.write_text(json.dumps(ready))

        def reject(case, change=None, *, mutate=None, source=SOURCE, sha_pin=None, alias=None):
            reset()
            if mutate:
                mutate()
            if change:
                meta=copy.deepcopy(ready)
                change(meta)
                receipt.write_text(json.dumps(meta))
            try:
                with M["bind_fresh_roles"](alias or roles, receipt, sha_pin or digest(receipt.read_bytes()), source):
                    raise AssertionError(f"unexpected admission: {case}")
            except (OSError, ValueError, TypeError) as exc:
                tests[case]=str(exc)

        def swap_default_to_symlink():
            (roles/"default").unlink()
            (roles/"default").symlink_to("/usr/bin/true")

        def duplicate():
            receipt.write_text(receipt.read_text().replace('"roles":', '"source": "ignored", "roles":', 1))

        def link_roles():
            (roles/"alloff").unlink()
            (roles/"alloff").hardlink_to(roles/"default")

        reject("wrong-receipt-pin",sha_pin="0"*64)
        reject("wrong-source",source="1"*40)
        reject("format",lambda m:m.update(format="future"))
        reject("extra-key",lambda m:m.update(opaque=True))
        reject("duplicate-key",mutate=duplicate)
        reject("missing-role",lambda m:m["roles"].pop("alloff"))
        reject("role-swap",lambda m:m["roles"].update(
            default={"path":"alloff","sha256":digest(false)}))
        reject("absolute-file",lambda m:m["roles"]["default"].update(path="/usr/bin/true"))
        reject("wrong-digest",lambda m:m["roles"]["default"].update(sha256="0"*64))
        reject("file-is-writable",mutate=lambda:(roles/"default").chmod(0o755))
        reject("binary-link",mutate=swap_default_to_symlink)
        reject("shared-inode",lambda m:m["roles"]["alloff"].update(sha256=digest(true)),mutate=link_roles)
        reject("wrong-marker",mutate=lambda:(roles/"source.txt").write_text(SOURCE+"\nextra"))
        outside=top/"alias"
        outside.symlink_to(roles,target_is_directory=True)
        reject("directory-alias",alias=outside)
        # Verify descriptors survive a pathname exchange without running the
        # replacement. These two tiny system ELFs are only binder controls.
        reset()
        with M["bind_fresh_roles"](roles,receipt,digest(receipt.read_bytes()),SOURCE) as opened:
            path,fd=opened["default"]
            (roles/"default").unlink()
            shutil.copy2("/usr/bin/false",roles/"default")
            rc=subprocess.run([path],pass_fds=(fd,),capture_output=True,timeout=5).returncode
            assert rc==0
        reset()
        try:
            with M["bind_fresh_roles"](roles,receipt,digest(receipt.read_bytes()),SOURCE):
                file=roles/"default"
                file.chmod(0o755)
                file.write_bytes(false)
                file.chmod(0o555)
            raise AssertionError("in-place mutation unexpectedly accepted")
        except ValueError as exc:
            assert "changed while qualification" in str(exc)
            tests["during-qualification-mutation"]=str(exc)
        print(json.dumps({"refused":tests,"boundFileSurvivesNameReplacement":True},sort_keys=True))


if __name__ == "__main__":
    main()
