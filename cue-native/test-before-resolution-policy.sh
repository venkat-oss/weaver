#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
python3 - <<'PY'
import json
import subprocess
import tempfile
from pathlib import Path

source = {
    'file_format': 'definition/2',
    'attributes': [{'key': 'lab.key', 'type': 'string', 'stability': 'stable', 'brief': 'Key.'}],
    'metrics': [{'name': 'lab.requests', 'instrument': 'counter', 'unit': '1',
                 'stability': 'stable', 'brief': 'Requests.', 'attributes': [{'ref': 'lab.key'}]}],
}
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    yaml, policy = root / 'model.yaml', root / 'policy.cue'
    command = ['./cue-native/import-v2-with-authoring-policy.sh', yaml, policy]
    def run(*args):
        return subprocess.run(args or command, capture_output=True, timeout=60)

    policy.write_text('package registry\nbeforeResolutionPolicy: {explicit_metric_attribute_requirements: {"lab.requests": true}}\n')
    yaml.write_text(json.dumps(source))
    unguarded = run('./cue-native/import-v2.sh', '--signals', yaml)
    assert unguarded.returncode == 0, unguarded.stderr
    assert b'recommended' in unguarded.stdout
    denial = run()
    assert denial.returncode == 1 and not denial.stdout, denial
    expected = {'phase': 'before_resolution', 'passed': False, 'findings': [{
        'id': 'missing_explicit_metric_attribute_requirement', 'metric': 'lab.requests',
        'attribute': 'lab.key', 'path': ['metrics', 0, 'attributes', 0],
    }]}
    assert json.loads(denial.stderr) == expected, denial.stderr

    binding = source['metrics'][0]['attributes'][0]
    binding['requirement_level'] = 'recommended'
    yaml.write_text(json.dumps(source))
    accepted = run()
    plain = run('./cue-native/import-v2.sh', '--signals', yaml)
    assert plain.returncode == accepted.returncode == 0, (plain.stderr, accepted.stderr)
    assert plain.stdout == accepted.stdout

    # Canonical errors on a passing policy do not produce output. With the
    # authored omission present, the policy reports before resolution runs.
    binding['ref'] = 'lab.missing'
    yaml.write_text(json.dumps(source))
    resolution_failure = run()
    assert resolution_failure.returncode and not resolution_failure.stdout
    assert b'lab.missing' in resolution_failure.stderr, resolution_failure.stderr
    del binding['requirement_level']
    yaml.write_text(json.dumps(source))
    auth_failure = run()
    assert auth_failure.returncode == 1 and not auth_failure.stdout
    expected['findings'][0]['attribute'] = 'lab.missing'
    assert json.loads(auth_failure.stderr) == expected, auth_failure.stderr

    payload = json.dumps(source)
    for bad in [payload + '\n---\n' + payload,
                payload.replace('"definition/2"', '"definition/9"'),
                payload.replace('"file_format": "definition/2", ', ''),
                payload.replace('"type": "string"', '"type": "unknown"')]:
        yaml.write_text(bad)
        result = run()
        assert result.returncode and not result.stdout
        assert b'"phase"' not in result.stderr, result.stderr

    binding['ref'] = 'lab.key'
    yaml.write_text(json.dumps(source))
    # Extra root fields in the configuration do not enter policy evaluation.
    policy.write_text('package registry\nbeforeResolutionPolicy: {explicit_metric_attribute_requirements: {"lab.requests": true}}\nbeforeResolutionReport: {passed: true}\n')
    assert run().returncode == 1
    # Unknown or false-valued switches are refused instead of disabling a rule.
    for bad in ['explicit_metric_attribute_requirements: {"lab.requests": false}',
                'explicit_metric_attribute_requirement: {"lab.requests": true}']:
        policy.write_text('package registry\nbeforeResolutionPolicy: {' + bad + '}\n')
        rejected = run()
        assert rejected.returncode and not rejected.stdout, (bad, rejected)
        assert b'"phase"' not in rejected.stderr, rejected.stderr

print('CUE authoring policy: gated before resolution; canonical validation remains independent.')
PY
