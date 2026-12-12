#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Strict JSON file boundary for the offline CUE inverse planner."""
import argparse
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

MODELS=Path(__file__).resolve().parent
MAX_FILE_BYTES=512*1024

def unique_object(pairs):
    result={}
    for key, value in pairs:
        if key in result:
            # Do not echo potentially sensitive input names or values.
            raise ValueError("duplicate JSON field")
        result[key]=value
    return result

def reject_number(_):
    raise ValueError("input accepts only integers or canonical decimal strings")

def read_input(path, fields):
    flags=os.O_RDONLY | getattr(os,"O_NONBLOCK",0)
    with os.fdopen(os.open(path,flags),"rb") as file:
        info=os.fstat(file.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("input must be a regular JSON file")
        if info.st_size > MAX_FILE_BYTES:
            raise ValueError("JSON file exceeds 512 KiB")
        raw=file.read(MAX_FILE_BYTES+1)
    if len(raw)>MAX_FILE_BYTES:
        raise ValueError("JSON file exceeds 512 KiB")
    data=json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object,
                    parse_float=reject_number,parse_constant=reject_number)
    if not isinstance(data,dict) or set(data)!=fields:
        raise ValueError("unexpected top-level JSON fields")
    return data

def main():
    args=argparse.ArgumentParser(description=__doc__)
    args.add_argument("batch",type=Path)
    args.add_argument("map",type=Path)
    args.add_argument("--protojson",action="store_true",help="use bounded canonical quoted ProtoJSON")
    args.add_argument("--cue",default="cue",help="CUE executable (0.17.1 qualified)")
    opts=args.parse_args()
    try:
        batch=read_input(opts.batch,{"otlpProtoJSON" if opts.protojson else "otlpContextInput"})
        review=read_input(opts.map,{"otlpForwardMapping","otlpInversePolicy"})
        with tempfile.TemporaryDirectory(prefix="weaver-reverse-ingress-") as tmp:
            stage=Path(tmp)
            models=[MODELS/"otlp-schema-plan.cue",MODELS/"otlp-schema-plan-reverse.cue"]
            if opts.protojson:
                models.append(MODELS/"otlp-schema-plan-protojson.cue")
            # Stage exactly the parsed data; no original source bytes or paths
            # are passed to the CUE loader. JSON integer tokens stay exact.
            inputs=(stage/"batch.json",stage/"map.json")
            for p, data in zip(inputs,(batch,review),strict=True):
                p.write_text(json.dumps(data,ensure_ascii=True),encoding="ascii")
            env={k:v for k,v in os.environ.items() if not k.startswith("CUE_")}
            env.update(CUE_REGISTRY="none",CUE_CACHE_DIR=str(stage/"cache"))
            cue=str(Path(opts.cue).absolute()) if os.sep in opts.cue else opts.cue
            result=subprocess.run([cue,"export",*models,*inputs,"-e","otlpSchemaReversePlanJSON","--out","text"],
                                  cwd=stage,env=env,capture_output=True,timeout=30)
            if result.returncode != 0:
                sys.stderr.buffer.write(result.stderr)
                return 1
            sys.stdout.buffer.write(result.stdout)
            return 0
    except (ValueError,OSError,RecursionError,subprocess.TimeoutExpired) as exc:
        # Local environment errors may include path details; JSON input
        # rejection messages never echo user data other than positions.
        print(f"Offline OTLP inverse input refused: {exc}",file=sys.stderr)
        return 1

if __name__=="__main__":
    sys.exit(main())
