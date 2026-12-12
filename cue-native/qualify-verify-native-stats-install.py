#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Qualify the read-only, independently pinned preflight of an installed native stats pair."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

INSTALLER = Path(__file__).resolve().with_name("install-linux-runtime.py")
CUE = "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"

def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--candidate",type=Path,required=True)
    p.add_argument("--candidate-sha256",required=True)
    p.add_argument("--cue-archive",type=Path,required=True)
    a=p.parse_args()
    assert sha(a.candidate)==a.candidate_sha256
    with tempfile.TemporaryDirectory(prefix="weaver-native-preflight-") as temporary:
        t=Path(temporary)
        root=t/"install"; pair=t/"moved pair"; marker=t/"ran"
        shadow=t/"bin"; shadow.mkdir()
        trap=("#!/bin/sh\nprintf ran > '"+str(marker)+"'\nexit 97\n").encode()
        (shadow/"cue").write_bytes(trap); (shadow/"cue").chmod(0o755)
        env={"PATH":str(shadow)+":/usr/bin:/bin","WEAVER_CUE":str(shadow/"cue"),"HOME":str(t)}
        def run(*args):
            return subprocess.run([sys.executable,INSTALLER,*args],cwd=t,env=env,
                                  capture_output=True,timeout=20)
        install=run("--target","amd64","--weaver",a.candidate,"--weaver-sha256",a.candidate_sha256,
                    "--cue-archive",a.cue_archive,"--profile","native-local-v2-stats",root)
        assert install.returncode==0 and not install.stderr,install.stderr
        root.rename(pair)
        def verify(path=pair,pin=a.candidate_sha256):
            return run("--verify-native-stats","--weaver-sha256",pin,path)
        def snapshot(paths):
            return {str(path):(path.lstat().st_ino,path.lstat().st_size,path.lstat().st_mtime_ns,
                               stat.S_IMODE(path.lstat().st_mode),sha(path)) for path in paths}
        files=[pair/"weaver",pair/"receipt.json",pair/"libexec/cue",pair/"libexec/weaver-native-local-v2-stats"]
        before=snapshot(files)
        clean=verify()
        assert clean.returncode==0 and not clean.stderr and snapshot(files)==before,clean.stderr
        expected={"installationProfile":"native-local-v2-stats/v1","target":"linux/amd64",
                  "weaverSha256":a.candidate_sha256,"cueSha256":CUE,
                  "checked":"installed bytes only; neither executable was launched"}
        assert json.loads(clean.stdout)==expected
        denied=[]
        def refuse(label,output,want):
            assert output.returncode==1 and not output.stdout and want in output.stderr and not marker.exists(), (label,output)
            denied.append(label)
        refuse("wrong-external-pin",verify(pin="0"*64),b"independently pinned role")
        receipt=pair/"receipt.json"
        orig=receipt.read_bytes()
        wrong=json.loads(orig)
        wrong["installationProfile"]="paired-local-v2-stats/v1"
        receipt.write_text(json.dumps(wrong))
        refuse("legacy-receipt",verify(),b"independently pinned role")
        receipt.write_bytes(b'{"format":"one","format":"two"}')
        refuse("duplicate-receipt",verify(),b"duplicate installed receipt")
        receipt.write_bytes(b" "*16385)
        refuse("oversized-receipt",verify(),b"size limit")
        receipt.write_bytes(orig)
        alias=t/"alias"; alias.symlink_to(pair,target_is_directory=True)
        refuse("symlinked-root",verify(alias),b"preflight failed")
        actual=pair/"libexec/cue"; hidden=actual.with_name("cue-kept")
        actual.rename(hidden)
        try:
            refuse("missing-sidecar",verify(),b"cue")
            actual.symlink_to(shadow/"cue")
            refuse("symlinked-sidecar",verify(),b"cue")
            actual.unlink()
            os.mkfifo(actual)
            refuse("fifo-sidecar",verify(),b"regular executable")
            actual.unlink()
            actual.write_bytes(trap); actual.chmod(0o755)
            forged=json.loads(orig); forged["cueSha256"]=sha(actual)
            receipt.write_text(json.dumps(forged))
            refuse("forged-cue-pin",verify(),b"independently pinned role")
            receipt.write_bytes(orig)
            refuse("substituted-sidecar",verify(),b"cue digest mismatch")
        finally:
            actual.unlink(missing_ok=True); hidden.rename(actual)
        launcher=pair/"weaver"
        launcher.chmod(0o644)
        refuse("nonexecutable-launcher",verify(),b"regular executable")
        launcher.chmod(0o755)
        actual_weaver=pair/"libexec/weaver-native-local-v2-stats"
        saved=actual_weaver.with_suffix(".known")
        actual_weaver.rename(saved)
        try:
            actual_weaver.write_bytes(trap);actual_weaver.chmod(0o755)
            forged=json.loads(orig);forged["weaverSha256"]=sha(actual_weaver)
            receipt.write_text(json.dumps(forged))
            refuse("forged-weaver-pin",verify(),b"independently pinned role")
            receipt.write_bytes(orig)
            refuse("substituted-weaver",verify(),b"weaver-native-local-v2-stats digest mismatch")
        finally:
            actual_weaver.unlink(missing_ok=True);saved.rename(actual_weaver)
        assert verify().returncode==0 and not marker.exists()
        print(json.dumps({"checked":expected,"relocationVerified":True,"preEffectRefusals":denied},
                         sort_keys=True,indent=2))

if __name__=="__main__":
    main()
