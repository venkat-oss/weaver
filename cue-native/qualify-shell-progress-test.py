#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Deterministic release-cohort observer tests, without running any actual cases."""
import io
import json
from pathlib import Path
import runpy
from threading import Event, Lock

source=Path(__file__).with_name("qualify-shell-scenarios.py")
mod=runpy.run_path(str(source))
collect, write=mod["collect_scenarios"], mod["write_progress"]
paths=list(map(Path,("slow.sh","fast.sh","large-one.sh","large-two.sh")))
exclusive={p.name for p in paths[2:]}
guard=Lock()
slow_running=Event()
release_slow=Event()
active=set()
progress=[]
simulated=io.StringIO()

def fake_scenario(p):
    name=p.name
    with guard:
        if name in exclusive:
            assert not active, "exclusive case overlapped another child"
        active.add(name)
    if name=="slow.sh":
        slow_running.set()
        assert release_slow.wait(10), "case progress was blocked by input order"
    if name=="fast.sh":
        assert slow_running.wait(10)
    with guard:
        active.remove(name)
    return {"scenario":name,"status":124 if name=="large-two.sh" else 0,
            "timedOut":name=="large-two.sh","scriptSha256":"1"*64,"logSha256":"2"*64}

def on_finish(row):
    progress.append(row)
    write(simulated,row)
    assert json.loads(simulated.getvalue().splitlines()[-1])==row
    if row["scenario"]=="fast.sh":
        assert not release_slow.is_set()
        release_slow.set()

final=collect(paths,exclusive,2,fake_scenario,on_finish)
assert [p["scenario"] for p in progress]==["fast.sh","slow.sh","large-one.sh","large-two.sh"]
assert [p["scenario"] for p in final]==sorted(p.name for p in paths)
assert all(row["kind"]=="case" and row["elapsedNanoseconds"]>=0 for row in progress)
assert all(row.keys()=={"scenario","status","timedOut","scriptSha256","logSha256"} for row in final)
assert sum(row["status"]==0 for row in final)==3 and sum(row["timedOut"] for row in final)==1
assert not active
print("Observed completed cases before earlier slow cases; exclusive tests and final failure rows stayed intact.")
