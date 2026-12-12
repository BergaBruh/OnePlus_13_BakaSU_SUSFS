#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

python3 - "$repo_root" <<'PY'
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import xml.etree.ElementTree as ET
import yaml

root = Path(sys.argv[1])

# 1. Verify LF-only line endings on all scripts, tests, workflows, and actions
lf_targets = (
    list((root / ".github").rglob("*.y*ml"))
    + list((root / "scripts").glob("*.sh"))
    + list((root / "tests").glob("*.sh"))
    + list((root / "tests").glob("*.py"))
    + [root / "packaging/anykernel.sh"]
)
for path in lf_targets:
    data = path.read_bytes()
    if b"\r\n" in data:
        raise SystemExit(f"CRLF line endings found in {path.relative_to(root)}")
print("PASS: LF-only line endings")

# 2. Verify setup-build-env composite action
setup_env_path = root / ".github/actions/setup-build-env/action.yml"
if not setup_env_path.is_file():
    raise SystemExit("missing .github/actions/setup-build-env/action.yml")
setup_env_text = setup_env_path.read_text(encoding="utf-8")
yaml.safe_load(setup_env_text)
for required in (
    "Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources",
    "Dir::Etc::sourceparts=-",
    "dpkg-query -W",
    "Dpkg::Options::=--force-unsafe-io",
    "CCACHE_DEPEND=true",
    "CCACHE_LOGFILE=",
):
    if required not in setup_env_text:
        raise SystemExit(f"setup-build-env missing expected optimization: {required}")
for forbidden in ("liblz4-tool", "python3-requests"):
    if forbidden in setup_env_text:
        raise SystemExit(f"setup-build-env must not install deprecated/unused package: {forbidden}")
print("PASS: setup-build-env contract")

# 3. Verify build-kernel optimizations
build_action_path = root / ".github/actions/build-kernel/action.yml"
build_action_text = build_action_path.read_text(encoding="utf-8")
build_action = yaml.safe_load(build_action_text)
steps_by_name = {step["name"]: step for step in build_action["runs"]["steps"]}

for forbidden, reason in [
    ("storage.googleapis.com/git-repo-downloads/repo", "dead Google repo download must be removed"),
    ("Optimize Global Git for Repo Tool", "dead repo git config step must be removed"),
    ("headers_install prepare", "broken SIGPIPE header priming must be removed"),
    ('cp "${{ env.CCACHE_LOGFILE }}" "$CCACHE_DIR"', "ccache.log must not be copied into CCACHE_DIR"),
]:
    if forbidden in build_action_text:
        raise SystemExit(f"build-kernel optimization regression: {reason}")

for step_name in (
    "Restore cached ZyC Clang",
    "Prepare ZyC Clang",
    "Save cached ZyC Clang",
    "Restore LTO LD cache",
    "Save LTO LD cache",
):
    if step_name not in steps_by_name:
        raise SystemExit(f"build-kernel missing expected optimization step: {step_name}")

if steps_by_name["Sync Kernel Source"].get("with", {}).get("skip_prebuilt_clang") != "${{ env.ZYC_CLANG_READY == 'true' }}":
    raise SystemExit("Sync Kernel Source must skip prebuilt Clang when ZyC Clang is ready")
if steps_by_name["Sync Kernel Source"].get("with", {}).get("skip_rust_toolchains") != "${{ env.OP_RUST_BUILD != 'true' }}":
    raise SystemExit("Sync Kernel Source must skip Rust toolchains when OP_RUST_BUILD is false")
if steps_by_name["Restore LTO LD cache"].get("uses") != "actions/cache/restore@v4":
    raise SystemExit("Restore LTO LD cache must use actions/cache/restore@v4")
if steps_by_name["Save LTO LD cache"].get("uses") != "actions/cache/save@v4":
    raise SystemExit("Save LTO LD cache must use actions/cache/save@v4")
if steps_by_name["Upload Debug Artifacts"].get("with", {}).get("compression-level") != 3:
    raise SystemExit("Upload Debug Artifacts must use fast compression-level: 3")
if "EFFECTIVE_BUILD_TIMESTAMP=" not in steps_by_name["Save Build Metadata"]["run"]:
    raise SystemExit("Save Build Metadata must compute EFFECTIVE_BUILD_TIMESTAMP before emitting outputs")

# 3b. Behavioral test of ld-wrapper extracted from Build Kernel
build_script = steps_by_name["Build Kernel"]["run"]
ldwrap_match = re.search(
    r"cat > \"\$COMMON_KERNEL_FOLDER/ld-wrapper\" <<'LDWRAP'\n(.*?)\nLDWRAP",
    build_script,
    flags=re.DOTALL,
)
if not ldwrap_match:
    raise SystemExit("Build Kernel must generate ld-wrapper using <<'LDWRAP'")
ldwrap_source = ldwrap_match.group(1) + "\n"

if shutil.which("bash") and os.name != "nt":
    with tempfile.TemporaryDirectory(prefix="ld-wrapper-test.") as tmp:
        tmp_path = Path(tmp)
        ld_wrapper = tmp_path / "ld-wrapper"
        ld_wrapper.write_text(ldwrap_source, encoding="utf-8")
        ld_wrapper.chmod(0o755)
        fake_bin = tmp_path / "bin"
        fake_bin.mkdir()
        fake_lld = fake_bin / "ld.lld"
        args_log = tmp_path / "args.txt"
        fake_lld.write_text('#!/bin/bash\nprintf "%s\\n" "$@" > "$ARGS_LOG"\n', encoding="utf-8")
        fake_lld.chmod(0o755)
        ldcache = tmp_path / "ldcache"
        base_env = dict(
            os.environ,
            PATH=f"{fake_bin}:{os.environ['PATH']}",
            ARGS_LOG=str(args_log),
            OP_LTO="thin",
            LDCACHE_DIR=str(ldcache),
        )

        # Normal ThinLTO link must pass --thinlto-cache-dir and policy
        subprocess.run([str(ld_wrapper), "vmlinux.o", "-o", "vmlinux"], env=base_env, check=True)
        argv = args_log.read_text(encoding="utf-8").splitlines()
        assert any(a == f"--thinlto-cache-dir={ldcache}" for a in argv), f"missing thinlto cache dir: {argv}"
        assert any(a.startswith("--thinlto-cache-policy=") for a in argv), f"missing thinlto policy: {argv}"
        assert any(a.startswith("--thinlto-jobs=") for a in argv), f"missing thinlto jobs: {argv}"

        # Relocatable link (-r) must NOT pass --thinlto-cache-dir
        subprocess.run([str(ld_wrapper), "-r", "a.o", "-o", "built-in.o"], env=base_env, check=True)
        argv = args_log.read_text(encoding="utf-8").splitlines()
        assert not any(a.startswith("--thinlto-cache-dir") for a in argv), f"-r link must skip cache dir: {argv}"

        # Version probe must pass only --version
        subprocess.run([str(ld_wrapper), "--version"], env=base_env, check=True)
        argv = args_log.read_text(encoding="utf-8").splitlines()
        assert argv == ["--version"], f"--version must pass through cleanly: {argv}"

        # Non-thin LTO must NOT pass --thinlto-cache-dir
        subprocess.run([str(ld_wrapper), "vmlinux.o", "-o", "vmlinux"], env={**base_env, "OP_LTO": "none"}, check=True)
        argv = args_log.read_text(encoding="utf-8").splitlines()
        assert not any(a.startswith("--thinlto-cache-dir") for a in argv), f"non-thin must skip cache dir: {argv}"

        # Explicit caller --thinlto-cache-dir must not be duplicated
        subprocess.run([str(ld_wrapper), "--thinlto-cache-dir=/custom", "vmlinux.o"], env=base_env, check=True)
        argv = args_log.read_text(encoding="utf-8").splitlines()
        assert sum(a.startswith("--thinlto-cache-dir") for a in argv) == 1, f"duplicate cache dir: {argv}"
    print("PASS: ld-wrapper behavioral tests")
else:
    print("PASS: ld-wrapper static structure verified")

# 4. Behavioral test of kernel-source-sync local staging (repo rename) + toolchain skipping
sync_action_path = root / ".github/actions/kernel-source-sync/action.yml"
sync_action_text = sync_action_path.read_text(encoding="utf-8")
sync_action = yaml.safe_load(sync_action_text)
sync_steps = {step["name"]: step for step in sync_action["runs"]["steps"]}
sync_py = sync_steps["Download Manifest Archives"]["run"]

if "import requests" in sync_py:
    raise SystemExit("kernel-source-sync must not import unused requests module")
if "e.returncode" in sync_py.split("except Exception as e:", 1)[-1]:
    raise SystemExit("kernel-source-sync generic Exception handler must not access e.returncode")
if "Restore cached kernel-build-tools" not in sync_steps or "Save cached kernel-build-tools" not in sync_steps:
    raise SystemExit("kernel-source-sync must cache immutable kernel-build-tools")

# Execute the actual kernel-source-sync Python script completely offline against a local fixture manifest!
with tempfile.TemporaryDirectory(prefix="sync-offline-test.") as tmp:
    work = Path(tmp) / "work"
    work.mkdir()
    bt_dir = work / "kernel_platform/prebuilts/kernel-build-tools/linux-x86/bin"
    bt_dir.mkdir(parents=True)
    (bt_dir / "pahole").write_text("#!/bin/sh\n", encoding="utf-8")
    (work / "manifest.xml").write_text(
        """<?xml version="1.0" encoding="UTF-8"?>
<manifest>
  <remote fetch="https://git.codelinaro.org/clo/la" name="clo-la"/>
  <remote fetch="https://github.com/BergaBruh" name="project"/>
  <project remote="project" name="OnePlus_13_ReSukiSU_SUSFS" path="_project_overlay" revision="9ed5e78c74558f5831e3fc4ce3b07ed527975e5b">
    <copyfile src="packaging/anykernel.sh" dest="AnyKernel3/anykernel.sh"/>
  </project>
  <project remote="clo-la" name="kernel/prebuilts/build-tools" path="kernel_platform/prebuilts/kernel-build-tools" revision="434f141b6d22a773a163fa9c707b19b4d254d989"/>
  <project remote="clo-la" name="kernelplatform/prebuilts-master/clang/host/linux-x86" path="kernel_platform/prebuilts/clang/host/linux-x86" revision="b099698c583b8361ca771f3cc8d6af6f729f39b3"/>
  <project remote="clo-la" name="prebuilts/rust" path="kernel_platform/prebuilts/rust" revision="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"/>
</manifest>
""",
        encoding="utf-8",
    )
    rendered_sync_py = sync_py.replace("${{ github.repository }}", "BergaBruh/OnePlus_13_BakaSU_SUSFS")
    env = dict(
        os.environ,
        GITHUB_ACTION_PATH=str(root / ".github/actions/kernel-source-sync"),
        GITHUB_TOKEN="",
        DEBUG="true",
        SKIP_PREBUILT_CLANG="true",
        SKIP_RUST_TOOLCHAINS="true",
        CACHE_BUILD_TOOLS_HIT="true",
        CACHED_BUILD_TOOLS_PATH="kernel_platform/prebuilts/kernel-build-tools",
    )
    result = subprocess.run(
        [sys.executable, "-c", rendered_sync_py],
        cwd=work,
        env=env,
        text=True,
        capture_output=True,
    )
    if result.returncode != 0:
        raise SystemExit(f"kernel-source-sync offline test failed:\n{result.stdout}\n{result.stderr}")
    staged = work / "AnyKernel3/anykernel.sh"
    if not staged.is_file() or "AnyKernel3" not in staged.read_text(encoding="utf-8"):
        raise SystemExit("kernel-source-sync failed to stage AnyKernel3/anykernel.sh locally across repo rename")
    if "[SKIP] kernelplatform/prebuilts-master/clang/host/linux-x86" not in result.stdout:
        raise SystemExit("kernel-source-sync did not skip prebuilt clang when ZyC Clang is ready")
    if "[SKIP] prebuilts/rust" not in result.stdout:
        raise SystemExit("kernel-source-sync did not skip rust toolchain when Rust build is disabled")
    if "[CACHE] Reusing cached kernel/prebuilts/build-tools" not in result.stdout:
        raise SystemExit("kernel-source-sync did not reuse cached kernel-build-tools")
print("PASS: kernel-source-sync offline local staging and toolchain skipping")

# 5. Verify all workflows have concurrency, timeouts, and bug fixes
workflows_dir = root / ".github/workflows"
for wf_path in sorted(workflows_dir.glob("*.yml")):
    wf_text = wf_path.read_text(encoding="utf-8")
    wf = yaml.safe_load(wf_text)
    if "concurrency" not in wf:
        raise SystemExit(f"{wf_path.name} must define a concurrency block")
    for job_id, job in wf.get("jobs", {}).items():
        if "uses" in job:
            continue
        if "timeout-minutes" not in job:
            raise SystemExit(f"{wf_path.name} job '{job_id}' must set timeout-minutes")

pr_ci_text = (workflows_dir / "pr-ci.yml").read_text(encoding="utf-8")
if "tests/*-test.sh" not in pr_ci_text:
    raise SystemExit("pr-ci.yml must discover and run all tests/*-test.sh dynamically")

exp_resukisu_text = (workflows_dir / "build-op13-experimental-resukisu-susfs.yml").read_text(encoding="utf-8")
if "uses: ./.github/actions/setup-build-env" not in exp_resukisu_text:
    raise SystemExit("build-op13-experimental-resukisu-susfs.yml must install build dependencies via setup-build-env")

release_wf_text = (workflows_dir / "build-kernel-release.yml").read_text(encoding="utf-8")
for forbidden in ('KSU_REPO_OWNER="ReSukiSU"', "$KSU_TYPE", "$KSU_BRANCH", "actions/upload-artifact@v4", "actions/download-artifact@v4"):
    if forbidden in release_wf_text:
        raise SystemExit(f"build-kernel-release.yml still contains bug/deprecated token: {forbidden}")
if 'KSU_REPO_OWNER="Baka-SU"' not in release_wf_text:
    raise SystemExit("build-kernel-release.yml must resolve ReSukiSU against Baka-SU/BakaSU")

mirror_wf_text = (workflows_dir / "mirror-toolchains.yml").read_text(encoding="utf-8")
if 'os_version.startswith("COS")' not in mirror_wf_text or "has_missing" not in mirror_wf_text:
    raise SystemExit("mirror-toolchains.yml must map COS->coloros and skip already-mirrored toolchains")

cleanup_wf_text = (workflows_dir / "clean-up.yml").read_text(encoding="utf-8")
if "${${{" in cleanup_wf_text:
    raise SystemExit("clean-up.yml still contains malformed JS template interpolation")
if "deleteActionsCacheById" not in cleanup_wf_text:
    raise SystemExit("clean-up.yml must use deleteActionsCacheById for reliable parallel deletion")
if "ccache-v\\d+-(?:ReSukiSU|KSU)" not in cleanup_wf_text:
    raise SystemExit("clean-up.yml must parse ccache-v4 device keys properly")

# Verify clean-up.yml github-script JavaScript syntax via node if available
if shutil.which("node"):
    cleanup_wf = yaml.safe_load(cleanup_wf_text)
    for job_id, job in cleanup_wf.get("jobs", {}).items():
        for step in job.get("steps", []):
            if str(step.get("uses", "")).startswith("actions/github-script"):
                js = step["with"]["script"]
                # Replace GitHub Actions expressions with safe JS string/value literals for syntax check
                sanitized = re.sub(r"\$\{\{.*?\}\}", "placeholder", js)
                wrapped = f"async function __check(github, context, core) {{\n{sanitized}\n}}\n"
                with tempfile.NamedTemporaryFile("w", suffix=".mjs", delete=False, encoding="utf-8") as tmp_js:
                    tmp_js.write(wrapped)
                    tmp_js_path = tmp_js.name
                try:
                    proc = subprocess.run(["node", "--check", tmp_js_path], capture_output=True, text=True)
                    if proc.returncode != 0:
                        raise SystemExit(f"clean-up.yml JS syntax error in job '{job_id}':\n{proc.stderr}")
                finally:
                    os.unlink(tmp_js_path)
    print("PASS: clean-up.yml JavaScript syntax verified with node --check")

# 6. Verify combined launcher workflow (standard + experimental ColorOS 17)
combined_wf_path = workflows_dir / "build-op13-combined.yml"
if not combined_wf_path.is_file():
    raise SystemExit("missing .github/workflows/build-op13-combined.yml")
combined_wf_text = combined_wf_path.read_text(encoding="utf-8")
combined_wf = yaml.safe_load(combined_wf_text)
combined_on = combined_wf.get("on", combined_wf.get(True, {}))
if set(combined_on.keys()) != {"workflow_dispatch"}:
    raise SystemExit(f"build-op13-combined.yml must be workflow_dispatch-only; got {set(combined_on.keys())}")
combined_jobs = combined_wf.get("jobs", {})
for req_job in ("validate", "standard", "experimental-coloros17"):
    if req_job not in combined_jobs:
        raise SystemExit(f"build-op13-combined.yml missing job: {req_job}")
if combined_jobs["standard"].get("uses") != "./.github/workflows/build-op13-all.yml":
    raise SystemExit("combined standard job must call build-op13-all.yml")
if combined_jobs["experimental-coloros17"].get("uses") != "./.github/workflows/build-op13-experimental-coloros17.yml":
    raise SystemExit("combined experimental job must call build-op13-experimental-coloros17.yml")
if combined_jobs["experimental-coloros17"].get("permissions") != {"contents": "read"}:
    raise SystemExit("combined experimental ColorOS 17 job must remain strictly contents: read")
if "gh release" in combined_wf_text or "upload_final_zip:" in combined_wf_text:
    raise SystemExit("combined launcher must delegate builds/releases to reusable workflows only")

std_wf = yaml.safe_load((workflows_dir / "build-op13-all.yml").read_text(encoding="utf-8"))
std_on = std_wf.get("on", std_wf.get(True, {}))
std_wc = std_on.get("workflow_call", {})
std_wc_inputs = std_wc.get("inputs", {})
if std_wc_inputs.get("optimize_level", {}).get("type") != "string":
    raise SystemExit("build-op13-all.yml workflow_call optimize_level must use type: string (choice is unsupported in workflow_call)")
for req_in in ("clean_build", "publish_release", "debug"):
    if std_wc_inputs.get(req_in, {}).get("type") != "boolean":
        raise SystemExit(f"build-op13-all.yml workflow_call missing boolean input: {req_in}")

cos17_wf = yaml.safe_load((workflows_dir / "build-op13-experimental-coloros17.yml").read_text(encoding="utf-8"))
cos17_on = cos17_wf.get("on", cos17_wf.get(True, {}))
if "workflow_call" not in cos17_on:
    raise SystemExit("build-op13-experimental-coloros17.yml must expose workflow_call")
print("PASS: combined OP13 (standard + experimental ColorOS 17) launcher contract")

# 7. Verify all configs resolve to existing manifests under mirror-toolchains mapping
for cfg_path in sorted((root / "configs").rglob("*.json")):
    cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    os_ver = cfg["os_version"]
    family = f"oos{os_ver[3:]}" if os_ver.startswith("OOS") else (f"coloros{os_ver[3:]}" if os_ver.startswith("COS") else os_ver.lower())
    manifest_file = root / "manifests" / family / cfg["manifest"]
    if not manifest_file.is_file():
        raise SystemExit(f"config {cfg_path.relative_to(root)} references missing manifest {manifest_file.relative_to(root)}")
    ET.parse(manifest_file)

print("PASS: CI optimization contract suite")
PY
