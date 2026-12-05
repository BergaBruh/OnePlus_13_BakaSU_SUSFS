#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
from pathlib import Path
import json
import re
import subprocess
import tempfile
import os
import textwrap

for path in Path('.github/workflows').glob('*.yml'):
    text = path.read_text()
    assert 'liblz4-tool' not in text, f'{path}: use the lz4 package'
    for line in text.splitlines():
        if 'apt-get' in line and 'update -qq' in line:
            assert 'Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources' in line
            assert 'Dir::Etc::sourceparts=-' in line

for path in Path('configs').rglob('*.json'):
    config = json.loads(path.read_text())
    for feature in ('hmbird', 'bbg', 'bbr', 'bbr3', 'ttl', 'ip_set', 'unicode', 'ntsync'):
        assert config.get(feature) is True, f'{path}: {feature} must be enabled'

expected_state_pins = {
    '.github/update-state/op13-upstreams.json': (
        'd8d96fca0586e852d7f14a1a8b808d03201b136c',
        'f98f08223bbf469cc0a1542166383d253557fc32',
    ),
    '.github/update-state/op13-experimental-resukisu-susfs.json': (
        'd8d96fca0586e852d7f14a1a8b808d03201b136c',
        'f98f08223bbf469cc0a1542166383d253557fc32',
    ),
    '.github/update-state/op13-experimental-coloros17-source-fallback.json': (
        '1609be89028019b5a6b41b1c0ca5d282380ee131',
        '58c8f2585cb6c7d790d254cb72cf939c23ef978e',
    ),
}
for state_path, (expected_resukisu_sha, expected_susfs_sha) in expected_state_pins.items():
    sources = json.loads(Path(state_path).read_text())['sources']
    assert sources['resukisu']['ref'] == 'dev'
    assert sources['resukisu']['sha'] == expected_resukisu_sha
    assert sources['susfs']['sha'] == expected_susfs_sha
    assert sources['susfs']['version'] == 'v2.4.0'

for path in ('.github/workflows/build-op13-all.yml', '.github/workflows/build-op13-experimental-resukisu-susfs.yml', '.github/workflows/build-op13-experimental-coloros17.yml'):
    text = Path(path).read_text()
    assert "experimental_susfs_240: 'true'" in text
    assert text.index('Verify SUSFS 2.4 and BakaSU driver UAPI') < text.index('uses: actions/upload-artifact@v7')
    assert 'KERNEL_SU_UAPI_VERSION' in text
    assert '$KSU_FOLDER/uapi/supercall.h' in text
    assert '$GITHUB_WORKSPACE/OP13/kernel_platform/KernelSU/uapi/supercall.h' not in text
aggregate = Path('.github/workflows/build-op13-all.yml').read_text()
assert "if: ${{ github.event_name == 'workflow_dispatch' && inputs.publish_release }}" in aggregate

workflow = Path('.github/workflows/build-op13-experimental-susfs240-dev.yml').read_text()
for required in (
    'workflow_dispatch:', 'refs/heads/dev', 'ksu_branch_or_hash: ${{ steps.pins.outputs.dev_sha }}',
    'susfs_commit_hash_or_branch: f98f08223bbf469cc0a1542166383d253557fc32',
    "experimental_susfs_240: 'true'", 'upload_final_zip: false',
    'ACTUAL_DEV', 'ACTUAL_SUSFS', 'ACTUAL_VERSION', 'KERNEL_SU_UAPI_VERSION',
    'ColorOS 17 uses OxygenOS source fallback; do not flash or publish',
):
    assert required in workflow, required
action = Path('.github/actions/build-kernel/action.yml').read_text()
assert '[ "$OP_OS_VERSION" = COS17 ] && [ "$OP_MANIFEST" = oneplus_13_global_cos17_source_fallback_6.6.118.xml ]' in action
assert 'HMBIRD_OS=A16' in action
assert '$KSU_FOLDER/uapi/supercall.h' in workflow
assert '$GITHUB_WORKSPACE/OP13/kernel_platform/KernelSU/uapi/supercall.h' not in workflow
with tempfile.TemporaryDirectory() as tmp:
    for model in ('OP13', 'OP13-6.6.30', 'OP13-CPH', 'OP13-PJZ'):
        root = Path(tmp) / model / 'kernel_platform/KernelSU'
        (root / 'uapi').mkdir(parents=True)
        header = root / 'uapi/supercall.h'
        header.write_text('KERNEL_SU_UAPI_VERSION = 6;\n')
        command = "grep -Eq 'KERNEL_SU_UAPI_VERSION[[:space:]]*=[[:space:]]*6[[:space:]]*;' \"$KSU_FOLDER/uapi/supercall.h\""
        shell_root = subprocess.check_output(['cygpath', '-u', str(root)], text=True).strip() if os.name == 'nt' else str(root)
        subprocess.run(['bash', '-c', command], env={**os.environ, 'KSU_FOLDER': shell_root}, check=True)
        header.write_text('KERNEL_SU_UAPI_VERSION = 5;\n')
        assert subprocess.run(['bash', '-c', command], env={**os.environ, 'KSU_FOLDER': shell_root}).returncode != 0
assert 'gh release' not in workflow
assert '\n  push:' not in workflow
for script in re.findall(r'(?ms)^        run: \|\n(.*?)(?=^      - name:|\Z)', workflow):
    subprocess.run(['bash', '-n'], input=textwrap.dedent(script), text=True, check=True)
print('PASS: SUSFS 2.4 / BakaSU dev diagnostic contract')
PY
