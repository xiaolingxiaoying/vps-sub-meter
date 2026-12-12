import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import time
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent


def to_bash_path(path: Path) -> str:
    raw = str(path.resolve())
    if len(raw) >= 2 and raw[1] == ":":
        drive = raw[0].lower()
        rest = raw[2:].replace("\\", "/")
        return f"/mnt/{drive}{rest}"
    return raw.replace("\\", "/")


def run_bash(script: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    prefix = ""
    if env:
        exports = " ".join(f'{k}="{v}"' for k, v in env.items())
        prefix = f"export {exports}\n"
    proc = subprocess.run(
        ["bash", "-euo", "pipefail", "-c", prefix + script],
        capture_output=True,
    )
    return subprocess.CompletedProcess(
        proc.args,
        proc.returncode,
        proc.stdout.decode("utf-8", errors="replace"),
        proc.stderr.decode("utf-8", errors="replace"),
    )


def ensure_test_jq(fake_bin: Path) -> None:
    """Provide a minimal python3-backed jq shim in PATH only when WSL lacks jq."""
    probe = run_bash("command -v jq >/dev/null 2>&1")
    if probe.returncode == 0:
        return
    jq_shim = fake_bin / "jq"
    jq_shim.write_text(
        """#!/usr/bin/env python3
import json
import sys

args = sys.argv[1:]
raw = False
exit_status = False
str_vars = {}
json_vars = {}
pos = []
i = 0
while i < len(args):
    a = args[i]
    if a in ("-r", "-c", "-S"):
        if a == "-r":
            raw = True
        i += 1
    elif a == "-e":
        exit_status = True
        i += 1
    elif a == "--arg":
        str_vars[args[i + 1]] = args[i + 2]
        i += 3
    elif a == "--argjson":
        json_vars[args[i + 1]] = json.loads(args[i + 2])
        i += 3
    else:
        pos.append(a)
        i += 1

expr = pos[0]
data = json.loads(open(pos[1], encoding="utf-8").read()) if len(pos) > 1 else None

if expr == '.sysctl.managed_file = $mf | .sysctl.keys[$k] = {original: $orig, applied: $app}':
    data.setdefault("sysctl", {"managed_file": None, "keys": {}})
    data["sysctl"]["managed_file"] = str_vars["mf"]
    data["sysctl"].setdefault("keys", {})[str_vars["k"]] = {
        "original": str_vars["orig"],
        "applied": str_vars["app"],
    }
    print(json.dumps(data))
elif expr == 'del(.sysctl.keys[$k])':
    data.get("sysctl", {}).get("keys", {}).pop(str_vars["k"], None)
    print(json.dumps(data))
elif expr == '.sysctl.managed_file = null':
    data.setdefault("sysctl", {})["managed_file"] = None
    print(json.dumps(data))
elif expr == '.sysctl.keys[$k].applied // empty':
    v = data.get("sysctl", {}).get("keys", {}).get(str_vars["k"], {}).get("applied")
    if v:
        print(v)
elif expr == '.sysctl.keys[$k].original // empty':
    v = data.get("sysctl", {}).get("keys", {}).get(str_vars["k"], {}).get("original")
    if v:
        print(v)
elif expr == '.sysctl.keys // {} | keys[]':
    for k in data.get("sysctl", {}).get("keys", {}).keys():
        print(k)
elif expr == '.sysctl.keys | length > 0':
    ok = len(data.get("sysctl", {}).get("keys", {})) > 0
    print("true" if ok else "false")
    if exit_status and not ok:
        sys.exit(1)
elif expr == '.ufw_rules[]? // empty':
    for r in data.get("ufw_rules", []):
        print(r)
elif expr == '.accounts_created[]? // empty':
    for r in data.get("accounts_created", []):
        print(r)
elif expr == '.groups_created[]? // empty':
    for r in data.get("groups_created", []):
        print(r)
elif expr == '.cores[$k].ownership // empty':
    v = (data.get("cores", {}).get(str_vars["k"]) or {}).get("ownership")
    if v:
        print(v)
elif expr == '.cores[$k].bin // empty':
    v = (data.get("cores", {}).get(str_vars["k"]) or {}).get("bin")
    if v:
        print(v)
elif expr == '.cores[$k].asset_dir // empty':
    v = (data.get("cores", {}).get(str_vars["k"]) or {}).get("asset_dir")
    if v:
        print(v)
elif expr.startswith('.cores[$k] = ('):
    data.setdefault("cores", {})
    rec = {"ownership": str_vars["own"], "bin": str_vars["bin"]}
    if str_vars.get("asset"):
        rec["asset_dir"] = str_vars["asset"]
    data["cores"][str_vars["k"]] = rec
    print(json.dumps(data))
else:
    raise SystemExit(f"Unsupported test jq expr: {expr}")
""",
        encoding="utf-8",
        newline="\n",
    )


class HostSafetyTests(unittest.TestCase):
    def test_failed_acme_issue_only_removes_its_temporary_ufw_rule(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            helpers = root / "helpers"
            helpers.mkdir()
            shutil.copyfile(REPO_ROOT / "scripts/net.sh", helpers / "net.sh")
            (helpers / "cert.sh").write_text("exit 41\n", encoding="utf-8", newline="\n")
            ufw = helpers / "ufw"
            ufw.write_text(textwrap.dedent('''\
                #!/bin/sh
                case "$1" in
                  status) echo 'Status: active' ;;
                  show) echo "ufw allow 25443/tcp comment 'vps-sub-meter'" ;;
                  *) printf '%s\\n' "$*" >>"$VSM_TEST_UFW_LOG" ;;
                esac
            '''), encoding="utf-8", newline="\n")
            ufw.chmod(0o755)
            log = root / "ufw.log"
            result = run_bash(
                f"PATH='{to_bash_path(helpers)}':$PATH VSM_ROOT='{to_bash_path(root)}' "
                f"VSM_TEST_UFW_LOG='{to_bash_path(log)}' "
                f"bash '{to_bash_path(helpers / 'net.sh')}' acme-issue 80 fixture.example"
            )
            self.assertEqual(result.returncode, 41, result.stdout + result.stderr)
            self.assertEqual(log.read_text().splitlines(), [
                "allow 80/tcp comment vps-sub-meter-acme",
                "delete allow 80/tcp",
            ])

    def test_argo_prepare_rejects_unverified_cloudflared_before_installing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            stubs = {
                "dpkg": "echo amd64",
                "curl": 'while [ "$1" != -o ]; do shift; done\nprintf %s fixture > "$2"',
            }
            for name, body in stubs.items():
                stub = fake_bin / name
                stub.write_text("#!/bin/sh\n" + body + "\n", encoding="utf-8", newline="\n")
                stub.chmod(0o755)

            result = run_bash(
                f"PATH='{to_bash_path(fake_bin)}':$PATH VSM_ROOT='{to_bash_path(root)}' "
                f"bash '{to_bash_path(REPO_ROOT / 'scripts/argo.sh')}' prepare-connector /dev/null"
            )
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("SHA-256 校验失败", result.stderr)
            managed_dir = root / "usr/local/lib/vps-sub-meter/bin"
            self.assertEqual(list(managed_dir.glob("cloudflared*")), [])

    def test_argo_subscription_probe_passes_private_urls_on_stdin(self):
        if run_bash("command -v jq >/dev/null").returncode != 0:
            self.skipTest("jq is required for the Argo check")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            vsm = root / "usr/local/bin/vps-sub-meter"
            vsm.parent.mkdir(parents=True)
            stubs = {
                vsm: """case "$3" in
  config) printf '%s\\n' '{"argo":{"loopback_sub_port":18081,"ws_inbounds":[]}}' ;;
  sub) printf '%s\\n' '{"argo":{"shadowrocket":"https://argo.example.com/sub/fixture-key/shadowrocket.txt"}}' ;;
  *) exit 1 ;;
esac""",
                fake_bin / "systemctl": "echo active",
                fake_bin / "curl": """case "$*" in
  */ready*) echo '{"readyConnections":1}' ;;
  *fixture-key*) exit 1 ;;
  *'--config -'*)
    IFS= read -r config
    case "$config" in
      'url = "http://127.0.0.1:18081/sub/fixture-key/shadowrocket.txt"'|\
      'url = "https://argo.example.com/sub/fixture-key/shadowrocket.txt"') printf 200 ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac""",
            }
            for stub, body in stubs.items():
                stub.write_text("#!/bin/bash\n" + body + "\n", encoding="utf-8", newline="\n")
                stub.chmod(0o755)

            result = run_bash(
                f"PATH='{to_bash_path(fake_bin)}':$PATH VSM_ROOT='{to_bash_path(root)}' "
                f"bash '{to_bash_path(REPO_ROOT / 'scripts/argo.sh')}' check"
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("本机订阅回源：HTTP 200", result.stdout)
            self.assertIn("公网 Argo 订阅：HTTP 200", result.stdout)
            self.assertNotIn("fixture-key", result.stdout + result.stderr)

    def test_install_from_local_dir_can_replace_an_existing_binary(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            root = work / "root"
            bundle = work / "bundle"
            scripts = bundle / "scripts"
            scripts.mkdir(parents=True)
            (scripts / "ly.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
            binary = bundle / "vps-sub-meter"
            installed = root / "usr/local/bin/vps-sub-meter"
            host_state = root / "var/lib/vps-sub-meter/host-state.json"
            install = (
                f"bash '{to_bash_path(REPO_ROOT / 'scripts/install.sh')}' "
                f"--root '{to_bash_path(root)}' --local-dir '{to_bash_path(bundle)}'"
            )

            binary.write_bytes(b"initial binary")
            rejected = run_bash(install)
            self.assertEqual(rejected.returncode, 2, rejected.stderr)
            self.assertFalse(root.exists())
            shutil.copytree(REPO_ROOT / "scripts", scripts, dirs_exist_ok=True)
            shutil.copytree(REPO_ROOT / "templates", bundle / "templates")
            first = run_bash(install)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertEqual(installed.read_bytes(), b"initial binary")
            recorded = host_state.read_bytes()

            legacy_ledger = host_state.parent / "traffic-state.json"
            runtime_ledger = host_state.parent / "runtime" / legacy_ledger.name
            ledger = b'{"accumulated_rx": 123}'
            legacy_ledger.write_bytes(ledger)
            overrides = root / "etc/vps-sub-meter/templates"
            (overrides / "mihomo.yaml").write_text("custom: true\n", encoding="utf-8")
            bundled = bundle / "templates/sing-box.json"
            shutil.copyfile(bundled, overrides / "sing-box.json")
            bundled.write_text('{"new-default": true}\n', encoding="utf-8")

            binary.write_bytes(b"replacement binary")
            second = run_bash(install)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(installed.read_bytes(), b"replacement binary")
            self.assertEqual(host_state.read_bytes(), recorded)
            self.assertFalse(legacy_ledger.exists())
            self.assertEqual(runtime_ledger.read_bytes(), ledger)
            self.assertEqual((overrides / "mihomo.yaml").read_text(encoding="utf-8"), "custom: true\n")
            self.assertFalse((overrides / "sing-box.json").exists())

    def test_release_workflow_injects_public_key_before_bundling(self):
        yml = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        prep_idx = yml.index("prepare-installer.py --template scripts/upgrade.sh")
        tar_idx = yml.index("tar -czf dist/vps-sub-meter-bundle.tar.gz")
        manifest_idx = yml.index("bash scripts/generate-manifest.sh")
        self.assertLess(prep_idx, tar_idx)
        self.assertLess(tar_idx, manifest_idx)

    def test_release_workflow_requires_the_tag_to_match_the_build_commit(self):
        workflow = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        script = workflow.split("      - id: release\n", 1)[1].split("        run: |\n", 1)[1]
        script = textwrap.dedent(script.split("\n  ci:", 1)[0])
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            validate = work / "validate.sh"
            validate.write_text(script, encoding="utf-8", newline="\n")
            result = run_bash(
                f"""
                cd '{to_bash_path(work)}'
                git init --quiet
                printf '%s\\n' '[package]' 'version = "1.0.0"' > Cargo.toml
                git add Cargo.toml
                git -c user.name=Fixture -c user.email=fixture@example.com commit --quiet -m first
                git -c user.name=Fixture -c user.email=fixture@example.com tag -a v1.0.0 -m release
                export INPUT_TAG=v1.0.0 PUBLIC_KEY_HEX=fixture DEV_PUBLIC_KEY_HEX=dev
                export GITHUB_OUTPUT="$PWD/outputs"
                bash validate.sh
                grep -Fx 'tag=v1.0.0' "$GITHUB_OUTPUT"
                grep -Fx "commit=$(git rev-parse HEAD)" "$GITHUB_OUTPUT"
                git -c user.name=Fixture -c user.email=fixture@example.com commit --quiet --allow-empty -m second
                if bash validate.sh; then exit 1; fi
                test "$(wc -l <"$GITHUB_OUTPUT")" -eq 2
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("release tag must point to the workflow commit", result.stderr)

    def test_online_release_rejects_versions_below_the_installed_version(self):
        with tempfile.TemporaryDirectory() as tmp:
            installed = Path(tmp) / "vps-sub-meter"
            installed.write_text(
                '#!/bin/sh\nprintf "%s\\n" "vps-sub-meter 2.3.2"\n', encoding="utf-8", newline="\n"
            )
            installed.chmod(0o755)
            version_check = to_bash_path(REPO_ROOT / "scripts/release-checks.sh")
            installed_b = to_bash_path(installed)
            result = run_bash(
                f"""
                source '{version_check}'
                check_release_version 2.3.2 '{installed_b}'
                check_release_version 2.4.0-rc.1 '{installed_b}'
                if check_release_version 2.3.1 '{installed_b}'; then exit 1; fi
                if check_release_version 2.3.2-rc.1 '{installed_b}'; then exit 1; fi
                release_version_at_least 2.3.2-rc.10 2.3.2-rc.2
                if release_version_at_least 2.3.2-alpha10 2.3.2-alpha2; then exit 1; fi
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(result.stderr.count("拒绝在线降级"), 2)

    def test_release_binary_must_match_the_host_architecture(self):
        release_checks = to_bash_path(REPO_ROOT / "scripts/release-checks.sh")
        result = run_bash(
            f"""
            source '{release_checks}'
            native=$(dpkg --print-architecture)
            case "$native" in
              amd64) other=arm64 ;;
              arm64) other=amd64 ;;
              *) exit 77 ;;
            esac
            check_release_binary_arch /bin/sh "$native"
            if check_release_binary_arch /bin/sh "$other"; then exit 1; fi
            if check_release_binary_arch /dev/null "$native"; then exit 1; fi
            """,
        )
        if result.returncode == 77:
            self.skipTest("release artifacts are only available for amd64 and arm64")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stderr.count("不匹配"), 2)

    def test_signed_older_installer_manifest_is_rejected_before_payload_download(self):
        if run_bash("command -v jq >/dev/null").returncode != 0:
            self.skipTest("jq is required for the signed installer test")
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            installed = work / "root/usr/local/bin/vps-sub-meter"
            installed.parent.mkdir(parents=True)
            installed.write_text(
                '#!/bin/sh\nprintf "%s\\n" "vps-sub-meter 2.3.2"\n', encoding="utf-8", newline="\n"
            )
            installed.chmod(0o755)
            stubs = work / "bin"
            stubs.mkdir()
            curl = stubs / "curl"
            curl.write_text(
                '#!/bin/bash\ncase "${@: -1}" in\n'
                '  https://fixture.example/manifest.json) cat manifest.json ;;\n'
                '  *) touch payload-requested; exit 1 ;;\nesac\n', encoding="utf-8", newline="\n"
            )
            curl.chmod(0o755)
            pack = to_bash_path(REPO_ROOT / "scripts/prepare-installer.py")
            result = run_bash(
                f"""
                cd '{to_bash_path(work)}'
                openssl genpkey -algorithm ED25519 -out fixture.pem
                public_key=$(openssl pkey -in fixture.pem -pubout -outform DER | tail -c 32 | od -An -v -tx1 | tr -d ' \\n')
                VSM_RELEASE_PUBLIC_KEY_HEX="$public_key" python3 '{pack}' install.sh
                printf '%s' '{{"schema":1,"vps_sub_meter":{{"url":"https://fixture.example/payload","version":"2.3.1"}}}}' > canonical.json
                openssl pkeyutl -sign -inkey fixture.pem -rawin -in canonical.json -out fixture.sig
                jq --arg sig "$(base64 -w0 fixture.sig)" '. + {{signature:$sig}}' canonical.json > manifest.json
                PATH="$PWD/bin:$PATH" VSM_MANIFEST_URL=https://fixture.example/manifest.json bash install.sh --root "$PWD/root"
                """,
            )
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("拒绝在线降级", result.stderr)
            self.assertFalse((work / "payload-requested").exists())

    def test_release_upgrade_without_key_stops_before_download_or_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir(parents=True)
            marker = root / "unexpected-command-ran"
            for executable in ("curl", "cargo", "apt-get"):
                stub = fake_bin / executable
                stub.write_text(
                    f"#!/usr/bin/env bash\ntouch '{to_bash_path(marker)}'\nexit 99\n",
                    encoding="utf-8",
                    newline="\n",
                )
                stub.chmod(0o755)
            upgrade_sh = to_bash_path(REPO_ROOT / "scripts/upgrade.sh")
            res = run_bash(
                f"PATH='{to_bash_path(fake_bin)}':$PATH bash '{upgrade_sh}' --release-only",
            )
            self.assertEqual(res.returncode, 2, res.stderr)
            self.assertIn("未嵌入发布公钥", res.stderr)
            self.assertFalse(marker.exists())

    def test_net_sh_selective_sysctl_tune_and_safe_restore(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            sysctl_dir = root / "fake_sysctl"
            fake_bin.mkdir(parents=True)
            sysctl_dir.mkdir(parents=True)
            ensure_test_jq(fake_bin)

            (sysctl_dir / "net.core.default_qdisc").write_text("pfifo_fast\n", encoding="utf-8", newline="\n")
            (sysctl_dir / "net.ipv4.tcp_congestion_control").write_text("cubic\n", encoding="utf-8", newline="\n")
            (sysctl_dir / "net.core.rmem_max").write_text("212992\n", encoding="utf-8", newline="\n")

            sysctl_dir_b = to_bash_path(sysctl_dir)
            (fake_bin / "sysctl").write_text(
                f"""#!/usr/bin/env bash
set -euo pipefail
dir="{sysctl_dir_b}"
if [[ "${{1:-}}" == "-n" ]]; then
  cat "${{dir}}/$2" 2>/dev/null || echo ""
elif [[ "${{1:-}}" == "-w" ]]; then
  kv="$2"
  k="${{kv%%=*}}"
  v="${{kv#*=}}"
  printf '%s\\n' "$v" > "${{dir}}/$k"
fi
""",
                encoding="utf-8",
                newline="\n",
            )

            net_sh = to_bash_path(REPO_ROOT / "scripts/net.sh")
            root_b = to_bash_path(root)
            res = run_bash(
                f"""
                chmod +x '{to_bash_path(fake_bin)}'/*
                export PATH='{to_bash_path(fake_bin)}':"$PATH"
                export VSM_ROOT='{root_b}'
                bash '{net_sh}' tune-sysctl --keys net.core.default_qdisc,net.ipv4.tcp_congestion_control
                """,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((sysctl_dir / "net.core.default_qdisc").read_text().strip(), "fq")
            self.assertEqual((sysctl_dir / "net.ipv4.tcp_congestion_control").read_text().strip(), "bbr")
            self.assertEqual((sysctl_dir / "net.core.rmem_max").read_text().strip(), "212992")

            (sysctl_dir / "net.ipv4.tcp_congestion_control").write_text("reno\n", encoding="utf-8", newline="\n")
            res2 = run_bash(
                f"""
                export PATH='{to_bash_path(fake_bin)}':"$PATH"
                export VSM_ROOT='{root_b}'
                bash '{net_sh}' restore-sysctl
                """,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr)
            self.assertEqual((sysctl_dir / "net.core.default_qdisc").read_text().strip(), "pfifo_fast")
            self.assertEqual((sysctl_dir / "net.ipv4.tcp_congestion_control").read_text().strip(), "reno")

    def test_uninstall_preserves_untracked_or_external_cores_and_removes_managed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir(parents=True)
            ensure_test_jq(fake_bin)
            (root / "usr/local/bin").mkdir(parents=True)
            (root / "etc/vps-sub-meter").mkdir(parents=True)
            (root / "var/lib/vps-sub-meter").mkdir(parents=True)
            (root / "etc/sysctl.d").mkdir(parents=True)
            ext_xray = root / "usr/local/bin/xray"
            ext_sb = root / "usr/local/bin/sing-box"
            legacy_sysctl = root / "etc/sysctl.d/99-vps-sub-meter.conf"
            ext_xray.write_text("external-xray", encoding="utf-8")
            ext_sb.write_text("external-sb", encoding="utf-8")
            legacy_sysctl.write_text("net.ipv4.tcp_congestion_control = bbr\n", encoding="utf-8")

            uninstall_sh = to_bash_path(REPO_ROOT / "scripts/uninstall.sh")
            root_b = to_bash_path(root)
            res = run_bash(
                f"""
                chmod +x '{to_bash_path(fake_bin)}'/* 2>/dev/null || true
                export PATH='{to_bash_path(fake_bin)}':"$PATH"
                bash '{uninstall_sh}' --root '{root_b}' --yes --no-backup
                """
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertTrue(ext_xray.exists())
            self.assertTrue(ext_sb.exists())
            self.assertTrue(legacy_sysctl.exists())

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir(parents=True)
            ensure_test_jq(fake_bin)
            managed_xray = root / "usr/local/lib/vps-sub-meter/bin/xray"
            external_sb = root / "usr/local/bin/sing-box"
            managed_xray.parent.mkdir(parents=True)
            external_sb.parent.mkdir(parents=True)
            managed_xray.write_text("managed-xray", encoding="utf-8")
            external_sb.write_text("external-sb", encoding="utf-8")
            (root / "var/lib/vps-sub-meter").mkdir(parents=True)
            (root / "var/lib/vps-sub-meter/host-state.json").write_text(
                """{
  "schema": 1,
  "accounts_created": [],
  "groups_created": [],
  "dirs_created": [],
  "units_managed": [],
  "cores": {
    "xray": {"ownership": "managed", "bin": "/usr/local/lib/vps-sub-meter/bin/xray"},
    "sing_box": {"ownership": "external", "bin": "/usr/local/bin/sing-box"}
  },
  "ufw_rules": [],
  "sysctl": {"managed_file": null, "keys": {}}
}
""",
                encoding="utf-8",
            )
            root_b = to_bash_path(root)
            res = run_bash(
                f"""
                chmod +x '{to_bash_path(fake_bin)}'/* 2>/dev/null || true
                export PATH='{to_bash_path(fake_bin)}':"$PATH"
                bash '{uninstall_sh}' --root '{root_b}' --yes --no-backup
                """
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertFalse(managed_xray.exists())
            self.assertTrue(external_sb.exists())

    def test_cores_sh_selective_ensure_external_reuse_and_managed_migration(self):
        cores_sh = to_bash_path(REPO_ROOT / "scripts/cores.sh")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir(parents=True)
            ensure_test_jq(fake_bin)
            # Fail loudly if curl is ever invoked for an unselected core!
            (fake_bin / "curl").write_text("#!/usr/bin/env bash\nexit 88\n", encoding="utf-8", newline="\n")

            # Seed legacy global xray & sing-box binaries reporting sufficient versions
            global_bin = root / "usr/local/bin"
            global_bin.mkdir(parents=True)
            (global_bin / "xray").write_text(
                "#!/usr/bin/env bash\necho 'Xray 26.11.9 (custom)'\n",
                encoding="utf-8",
                newline="\n",
            )
            (global_bin / "sing-box").write_text(
                "#!/usr/bin/env bash\necho 'sing-box version 1.14.8'\n",
                encoding="utf-8",
                newline="\n",
            )
            (root / "usr/local/share/xray").mkdir(parents=True)
            (root / "usr/local/share/xray/geoip.dat").write_bytes(b"geoip fixture")
            extra_assets = root / "usr/local/share/xray/custom"
            extra_assets.mkdir()
            (extra_assets / "rules.dat").write_bytes(b"custom rules")

            root_b = to_bash_path(root)
            fake_b = to_bash_path(fake_bin)
            # 1) Register external xray and run ensure --cores xray (sing-box untouched, curl never called)
            res1 = run_bash(
                f"""
                chmod +x '{fake_b}'/* '{root_b}/usr/local/bin/xray' '{root_b}/usr/local/bin/sing-box'
                export PATH='{fake_b}':"$PATH"
                bash '{cores_sh}' ensure --root '{root_b}' --cores xray --use-existing xray=/usr/local/bin/xray
                """,
            )
            self.assertEqual(res1.returncode, 0, res1.stderr)
            state1 = (root / "var/lib/vps-sub-meter/host-state.json").read_text(encoding="utf-8")
            self.assertIn('"external"', state1)
            self.assertFalse((root / "usr/local/lib/vps-sub-meter/bin/sing-box").exists())

            # 2) Migrate legacy globals into project-managed directory
            res2 = run_bash(
                f"""
                export PATH='{fake_b}':"$PATH"
                umask 077
                bash '{cores_sh}' ensure --root '{root_b}' --cores xray,sing-box --migrate-managed
                lib='{root_b}/usr/local/lib/vps-sub-meter'
                [[ $(stat -c %a "$lib" "$lib/bin" "$lib/share" "$lib/share/xray" '{root_b}/usr/local/share/xray' |
                  sort -u) == 755 ]]
                [[ $(stat -c %a "$lib/share/xray/geoip.dat") == 644 ]]
                """,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr)
            self.assertTrue((root / "usr/local/lib/vps-sub-meter/bin/xray").is_file())
            self.assertTrue((root / "usr/local/lib/vps-sub-meter/bin/sing-box").is_file())
            self.assertEqual(
                (root / "usr/local/lib/vps-sub-meter/share/xray/custom/rules.dat").read_bytes(),
                b"custom rules",
            )
            state2 = (root / "var/lib/vps-sub-meter/host-state.json").read_text(encoding="utf-8")
            self.assertIn('"managed"', state2)

            downgrade = run_bash(
                f"PATH='{fake_b}':$PATH SING_BOX_VERSION=1.14.4 "
                f"bash '{cores_sh}' update --root '{root_b}' --cores sing-box"
            )
            self.assertEqual(downgrade.returncode, 2, downgrade.stdout + downgrade.stderr)
            self.assertIn("--allow-downgrade", downgrade.stderr)

    def test_core_update_restores_manifest_binary_and_missing_file_after_apply_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = to_bash_path(Path(tmp))
            helpers = to_bash_path(REPO_ROOT / "scripts/core-paths.sh")
            result = run_bash(
                f"""
                state='{root}/var/lib/vps-sub-meter'
                bin='{root}/usr/local/bin'
                mkdir -p "$state" "$bin"
                printf 'old manifest' >"$state/host-state.json"
                printf 'old binary' >"$bin/xray"
                chmod 0755 "$bin/xray"
                printf '#!/bin/bash\\n[[ $3 == recover ]] || exit 7\\n' >"$bin/vps-sub-meter"
                chmod 0755 "$bin/vps-sub-meter"
                set +e
                (
                  set -e
                  source '{helpers}'
                  component_units=()
                  vsm_snapshot_components '{root}' "$state/host-state.json" "$bin/xray" \
                    "$bin/sing-box" "$state/new-assets/rules.dat" "$state/new-assets"
                  printf 'new manifest' >"$state/host-state.json"
                  printf 'new binary' >"$bin/xray"
                  chmod 0600 "$bin/xray"
                  touch "$bin/sing-box"
                  mkdir "$state/new-assets"
                  touch "$state/new-assets/rules.dat"
                  vsm_apply_component_update
                )
                rc=$?
                set -e
                [[ $rc == 7 ]]
                [[ $(cat "$state/host-state.json") == 'old manifest' ]]
                [[ $(cat "$bin/xray") == 'old binary' && $(stat -c %a "$bin/xray") == 755 ]]
                [[ ! -e $bin/sing-box && ! -e $state/new-assets ]]
                ! compgen -G "$state/.component-update.*"
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_singbox_template_follows_core_and_preserves_client_pin_and_overrides(self):
        cores_sh = to_bash_path(REPO_ROOT / "scripts/cores.sh")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            root_b = to_bash_path(root)
            bin_dir = root / "usr/local/bin"
            bin_dir.mkdir(parents=True)
            core = bin_dir / "sing-box"
            core.write_text(
                '#!/usr/bin/env bash\nif [[ $1 == version ]]; then echo "sing-box version $CORE_VERSION"; fi\n',
                encoding="utf-8",
                newline="\n",
            )
            source = root / "release-templates"
            source.mkdir()
            for name in ("sing-box.json", "sing-box-1.15.jq"):
                shutil.copyfile(REPO_ROOT / "templates" / name, source / name)
            defaults = root / "usr/local/lib/vps-sub-meter/defaults"
            shutil.copytree(source, defaults)
            templates = root / "etc/vps-sub-meter/templates"
            active = templates / "sing-box.json"
            pin = templates / "sing-box-client-version"

            ensure = f"bash '{cores_sh}' ensure --root '{root_b}' --cores sing-box"
            init = run_bash(f"chmod +x '{to_bash_path(core)}'\nCORE_VERSION=1.14.8 {ensure}")
            self.assertEqual(init.returncode, 0, init.stderr)
            self.assertEqual(json.loads(active.read_text(encoding="utf-8"))["inbounds"][0]["stack"], "mixed")

            switch = run_bash(f"CORE_VERSION=1.15.0-alpha.17 {ensure}")
            self.assertEqual(switch.returncode, 0, switch.stderr)
            self.assertNotIn("stack", json.loads(active.read_text(encoding="utf-8"))["inbounds"][0])

            (templates.parent / "config.toml").touch()
            vsm = bin_dir / "vps-sub-meter"
            vsm.write_text("#!/usr/bin/env bash\nexit 7\n", encoding="utf-8", newline="\n")
            pin.write_bytes(b"1.14\r\n")
            refresh = f"CORE_VERSION=1.15.0-alpha.17 bash '{cores_sh}' template --root '{root_b}'"
            failed = run_bash(f"chmod +x '{to_bash_path(vsm)}'\n{refresh}")
            self.assertEqual(failed.returncode, 7, failed.stderr)
            self.assertNotIn("stack", json.loads(active.read_text(encoding="utf-8"))["inbounds"][0])

            vsm.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8", newline="\n")
            newer = json.loads((source / "sing-box.json").read_text(encoding="utf-8"))
            newer["log"]["level"] = "warn"
            (source / "sing-box.json").write_text(json.dumps(newer), encoding="utf-8")
            refreshed = run_bash(f"{refresh} --templates-dir '{to_bash_path(source)}'")
            self.assertEqual(refreshed.returncode, 0, refreshed.stderr)
            self.assertEqual(json.loads(active.read_text(encoding="utf-8")), newer)
            self.assertEqual(json.loads((defaults / "sing-box.json").read_text(encoding="utf-8")), newer)

            custom = b'{"custom":true}\n'
            active.write_bytes(custom)
            pin.unlink()
            preserved = run_bash(f"CORE_VERSION=1.15.0-alpha.17 {ensure}")
            self.assertEqual(preserved.returncode, 0, preserved.stderr)
            self.assertEqual(active.read_bytes(), custom)

    def test_ly_sh_cloudflared_version_cache_and_main_menu_update_notice(self):
        ly_lines = (REPO_ROOT / "scripts/ly.sh").read_text(encoding="utf-8").splitlines()
        self.assertEqual(ly_lines[-1], "main")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ly_lib = root / "ly_lib.sh"
            ly_lib.write_text("\n".join(ly_lines[:-1]) + "\n", encoding="utf-8", newline="\n")
            shutil.copyfile(REPO_ROOT / "scripts/core-paths.sh", root / "core-paths.sh")
            fake_bin = root / "bin"
            cache_dir = root / "cache"
            fake_bin.mkdir(parents=True)
            cache_dir.mkdir(parents=True)
            ensure_test_jq(fake_bin)

            cf_release = root / "cf-release"
            cf_dev = root / "cf-dev"
            cf_release.write_text(
                "#!/usr/bin/env bash\necho 'cloudflared version 2026.11.2 (built 2026-11-18-1748 UTC)'\n",
                encoding="utf-8",
                newline="\n",
            )
            cf_dev.write_text(
                "#!/usr/bin/env bash\necho 'cloudflared version DEV (built 2026-11-18)'\n",
                encoding="utf-8",
                newline="\n",
            )

            opt_cf = root / "opt/cf/cloudflared"
            managed_cf = root / "usr/local/lib/vps-sub-meter/bin/cloudflared"
            global_cf = root / "usr/local/bin/cloudflared"
            for p in (opt_cf, managed_cf, global_cf):
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8", newline="\n")

            host_state = root / "var/lib/vps-sub-meter/host-state.json"
            host_state.parent.mkdir(parents=True, exist_ok=True)
            host_state.write_text(
                '{"cores":{"cloudflared":{"ownership":"external","bin":"/opt/cf/cloudflared"}}}\n',
                encoding="utf-8",
                newline="\n",
            )

            root_b = to_bash_path(root)
            ly_lib_b = to_bash_path(ly_lib)
            fake_b = to_bash_path(fake_bin)
            cache_b = to_bash_path(cache_dir)
            cf_release_b = to_bash_path(cf_release)
            cf_dev_b = to_bash_path(cf_dev)

            res = run_bash(
                f"""
                chmod +x '{cf_release_b}' '{cf_dev_b}' '{to_bash_path(opt_cf)}' '{to_bash_path(managed_cf)}' '{to_bash_path(global_cf)}'
                export PATH='{fake_b}':"$PATH"
                export XDG_CACHE_HOME='{cache_b}'
                set --
                set +e
                source '{ly_lib_b}'

                # 1. Read stable versions and show a staged binary beside the running one.
                v_rel=$(vsm_core_version cloudflared '{cf_release_b}')
                [[ $v_rel == '2026.11.2' ]] || {{ echo "unexpected release ver: $v_rel" >&2; exit 11; }}
                v_dev=$(vsm_core_version cloudflared '{cf_dev_b}' || true)
                [[ -z $v_dev ]] || {{ echo "unexpected dev ver: $v_dev" >&2; exit 12; }}
                label=$(
                  vsm_running_bin() {{ printf '%s' '{cf_release_b}'; }}
                  vsm_version_label cloudflared vps-sub-meter-argo.service '{cf_dev_b}'
                )
                [[ $label == '2026.11.2 → 待切换 未知' ]] || exit 12

                # 2. A legacy cache still provides versions it recorded.
                now=$(date +%s)
                printf 'ts=%s\\nvsm=2.3.3\\nxray=26.11.9\\nsingbox=1.14.2\\nipv4=1.2.3.4\\n' "$now" >'{cache_b}/.vsm-ly-version-cache'
                read_version_cache || exit 13
                [[ $LATEST_VSM_VER == '2.3.3' && -z $LATEST_CF_VER ]] || exit 13
                printf 'ts=%s\\nvsm=2.3.3\\nxray=26.11.9\\nsingbox=1.14.2\\ncloudflared=2026.12.0\\nipv4=1.2.3.4\\n' "$now" >'{cache_b}/.vsm-ly-version-cache'
                read_version_cache || {{ echo "fresh cache with cloudflared key should succeed" >&2; exit 14; }}
                [[ $LATEST_CF_VER == '2026.12.0' ]] || {{ echo "unexpected LATEST_CF_VER: $LATEST_CF_VER" >&2; exit 15; }}

                # 3. evaluate_update_flags
                CUR_VSM_VER='2.3.3'
                CUR_XRAY_VER='26.11.9'
                CUR_SB_VER='1.14.2'
                LATEST_VSM_VER='2.3.3'
                LATEST_XRAY_VER='26.11.9'
                LATEST_SB_VER='1.14.2'

                CUR_CF_VER='2026.11.2'
                LATEST_CF_VER='2026.12.0'
                evaluate_update_flags
                ((HAS_CF_UPDATE == 1)) || {{ echo "expected HAS_CF_UPDATE=1" >&2; exit 16; }}

                LATEST_CF_VER='2026.11.2'
                evaluate_update_flags
                ((HAS_CF_UPDATE == 0)) || {{ echo "expected HAS_CF_UPDATE=0 when equal" >&2; exit 17; }}

                LATEST_CF_VER='2026.12.0'
                for skip_ver in '未安装' '未知'; do
                  CUR_CF_VER=$skip_ver
                  evaluate_update_flags
                  ((HAS_CF_UPDATE == 0)) || {{ echo "expected HAS_CF_UPDATE=0 for $skip_ver" >&2; exit 18; }}
                done

                # 4. render_main_menu_body
                interactive=true
                color=false
                TERM_COLS=120
                TERM_LINES=40
                DASH_INITIALIZED=0
                VPS_INFO_LOADED=1

                CUR_CF_VER='2026.11.2'
                CF_VERSION_LABEL=$CUR_CF_VER
                LATEST_CF_VER='2026.12.0'
                SVC_ARGO_STATE='运行中'
                evaluate_update_flags
                out_upd=$(render_main_menu_body 0)
                grep -Fq 'cloudflared: [运行中] v2026.11.2 → 新版 v2026.12.0' <<<"$out_upd" || {{ echo "missing update notice in:\n$out_upd" >&2; exit 19; }}

                LATEST_CF_VER='2026.11.2'
                evaluate_update_flags
                out_cur=$(render_main_menu_body 0)
                grep -Fq 'cloudflared: [运行中] v2026.11.2 (最新)' <<<"$out_cur" || {{ echo "missing latest badge in:\n$out_cur" >&2; exit 20; }}

                CUR_CF_VER='未安装'
                CF_VERSION_LABEL=$CUR_CF_VER
                SVC_ARGO_STATE='未运行'
                LATEST_CF_VER='2026.12.0'
                evaluate_update_flags
                out_none=$(render_main_menu_body 0)
                grep -Fq 'cloudflared: [未运行] 未安装' <<<"$out_none" || {{ echo "missing uninstalled badge in:\n$out_none" >&2; exit 21; }}

                # 5. resolve_cf_bin
                root='{root_b}'
                prefix='{root_b}'
                p1=$(resolve_cf_bin)
                [[ $p1 == '{root_b}/opt/cf/cloudflared' ]] || {{ echo "unexpected host-state bin: $p1" >&2; exit 22; }}

                rm -f '{to_bash_path(opt_cf)}'
                p2=$(resolve_cf_bin)
                [[ $p2 == '{root_b}/usr/local/lib/vps-sub-meter/bin/cloudflared' ]] || {{ echo "unexpected managed bin: $p2" >&2; exit 23; }}

                rm -f '{to_bash_path(managed_cf)}'
                p3=$(resolve_cf_bin)
                [[ $p3 == '{root_b}/usr/local/bin/cloudflared' ]] || {{ echo "unexpected global bin: $p3" >&2; exit 24; }}

                rm -f '{to_bash_path(global_cf)}'
                if resolve_cf_bin >/dev/null; then
                  echo "expected resolve_cf_bin to fail when absent" >&2
                  exit 25
                fi
                """,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)


    def test_ly_checks_for_updates_on_each_open_even_with_a_fresh_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ly_lib = root / "ly_lib.sh"
            ly = (REPO_ROOT / "scripts/ly.sh").read_text(encoding="utf-8")
            ly_lib.write_text(ly.removesuffix("\nmain\n"), encoding="utf-8", newline="\n")
            shutil.copyfile(REPO_ROOT / "scripts/core-paths.sh", root / "core-paths.sh")
            fake_bin = root / "bin"
            fake_bin.mkdir()
            ensure_test_jq(fake_bin)
            root_b = to_bash_path(root)
            cache = root / "version-cache"
            cache.write_text(
                f"ts={int(time.time())}\nvsm=2.6.1\nxray=26.11.9\nsingbox=1.14.8\n"
                "cloudflared=2026.11.2\nipv4=192.0.2.1\n",
                encoding="utf-8",
                newline="\n",
            )

            result = run_bash(
                f"""
                export PATH='{to_bash_path(fake_bin)}':"$PATH"
                set +e
                source '{to_bash_path(ly_lib)}'
                version_cache_path() {{ printf '%s' '{to_bash_path(cache)}'; }}
                enter_alt_screen() {{ :; }}
                query_raw_term_size() {{ return 1; }}
                collect_dashboard_data() {{ read_version_cache; evaluate_update_flags; }}

                check_open() (
                  interactive=true
                  local expected=$1 fail_cf=$2 gate='{root_b}/drawn-'"$1"
                  fetch_github_latest_tag() {{
                    printf '%s\n' "$1" >>'{root_b}/requests'
                    until [[ -e $gate ]]; do sleep 0.02; done
                    case $1 in
                      */vps-sub-meter) printf '%s' "$expected" ;;
                      */Xray-core) printf '26.11.9' ;;
                      */sing-box) printf '1.14.8' ;;
                      */cloudflared) ((fail_cf == 0)) && printf '2026.12.0' ;;
                    esac
                  }}
                  render_main_menu() {{
                    printf '%s %s %s\n' "$LATEST_VSM_VER" "$LATEST_CF_VER" "$version_check_incomplete"
                    touch "$gate"
                    if [[ $LATEST_VSM_VER == "$expected" ]]; then exit 0; fi
                  }}
                  main < <(sleep 2; printf '0\n')
                )

                check_open 2.6.2 0 >'{root_b}/first'
                check_open 2.6.3 1 >'{root_b}/second'
                grep -Fx '2.6.1 2026.11.2 0' '{root_b}/first' &&
                grep -Fx '2.6.2 2026.12.0 0' '{root_b}/first' &&
                grep -Fx '2.6.2 2026.12.0 0' '{root_b}/second' &&
                grep -Fx '2.6.3 2026.12.0 1' '{root_b}/second' &&
                [[ $(wc -l <'{root_b}/requests') == 8 ]]
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_prepared_revocable_cores_script_has_valid_syntax_and_rejects_bad_signature(self):
        if run_bash("command -v jq >/dev/null").returncode != 0:
            self.skipTest("jq is required for revocable-cores test")
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            pack = to_bash_path(REPO_ROOT / "scripts/prepare-installer.py")
            tmpl = to_bash_path(REPO_ROOT / "scripts/revocable-cores.sh")
            result = run_bash(
                f"""
                cd '{to_bash_path(work)}'
                openssl genpkey -algorithm ED25519 -out fixture.pem
                public_key=$(openssl pkey -in fixture.pem -pubout -outform DER | tail -c 32 | od -An -v -tx1 | tr -d ' \\n')
                VSM_RELEASE_PUBLIC_KEY_HEX="$public_key" python3 '{pack}' --template '{tmpl}' revocable-cores.sh
                bash -n revocable-cores.sh
                ! grep -q '@VSM_RELEASE_' revocable-cores.sh
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_ly_pick_token_name_marks_pending_without_labeling_as_default(self):
        if run_bash("command -v jq >/dev/null").returncode != 0:
            self.skipTest("jq is required for menu token test")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ly_lib = root / "ly_lib.sh"
            ly = (REPO_ROOT / "scripts/ly.sh").read_text(encoding="utf-8")
            ly_lib.write_text(ly.removesuffix("\nmain\n"), encoding="utf-8", newline="\n")
            shutil.copyfile(REPO_ROOT / "scripts/core-paths.sh", root / "core-paths.sh")
            result = run_bash(
                f"""
                set +e
                source '{to_bash_path(ly_lib)}'
                color=true
                vsm() {{
                  if [[ $1 == token && $2 == list ]]; then
                    printf '%s\n' '[{{"name":"sub-pending","masked":"tok***111","default":false,"status":"pending"}},{{"name":"sub-default","masked":"tok***222","default":true,"status":"active"}}]'
                  fi
                }}
                choose() {{ answer=1; return 0; }}
                menu_item() {{ printf 'ITEM:%s:%s\n' "$1" "$2"; }}
                pick_token_name '选择要吊销的凭据' 1 revoke
                printf 'PICKED=%s\n' "$picked_token_name"
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(result.stderr, "")
            self.assertIn("ITEM:1:sub-pending  tok***111  (\033[33m待断连\033[0m)", result.stdout)
            self.assertIn("ITEM:2:sub-default  tok***222  (\033[32m默认\033[0m)", result.stdout)
            self.assertIn("PICKED=sub-pending", result.stdout)

    def test_ly_menu_tokens_disable_isolation_guards_pending_and_calls_off(self):
        if run_bash("command -v jq >/dev/null").returncode != 0:
            self.skipTest("jq is required for menu_tokens test")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ly_lib = root / "ly_lib.sh"
            ly = (REPO_ROOT / "scripts/ly.sh").read_text(encoding="utf-8")
            ly_lib.write_text(ly.removesuffix("\nmain\n"), encoding="utf-8", newline="\n")
            shutil.copyfile(REPO_ROOT / "scripts/core-paths.sh", root / "core-paths.sh")
            result = run_bash(
                f"""
                set +e
                source '{to_bash_path(ly_lib)}'
                root='{to_bash_path(root)}'
                prefix='{to_bash_path(root)}'
                interactive=false
                color=false
                require_initialized() {{ return 0; }}
                pause_if_interactive() {{ return 0; }}
                collect_core_and_versions() {{ printf 'COLLECTED\n'; }}
                menu_heading() {{ :; }}
                menu_item() {{ printf 'ITEM:%s:%s\n' "$1" "$2"; }}
                confirm() {{ return 0; }}

                log_file='{to_bash_path(root / "vsm.log")}'
                run_case() {{
                  pending_flag=$1
                  : >"$log_file"
                  step=0
                  choose() {{
                    step=$((step + 1))
                    if ((step == 1)); then answer=4; return 0; fi
                    return 1
                  }}
                  vsm() {{
                    printf '%s\n' "$*" >>"$log_file"
                    if [[ $1 == token && $2 == list ]]; then
                      printf '%s\n' '[{{"name":"default","masked":"tok***111","default":true,"status":"active"}}]'
                    elif [[ $1 == token && $2 == status ]]; then
                      printf '{{"isolated":true,"supported":true,"cores_installed":true,"official_cores_installed":true,"pending_revocations":%s}}\n' "$pending_flag"
                    fi
                  }}
                  menu_tokens
                }}

                out_pending=$(run_case true)
                grep -Fq 'ITEM:4:关闭独立节点凭据并切回官方内核' <<<"$out_pending" || exit 11
                grep -Fq '存在待完成断连的订阅' <<<"$out_pending" || exit 12
                if grep -Fq 'token isolate --off --yes' "$log_file"; then exit 13; fi

                out_ok=$(run_case false)
                grep -Fq 'ITEM:4:关闭独立节点凭据并切回官方内核' <<<"$out_ok" || exit 21
                grep -Fq 'token isolate --off --yes' "$log_file" || exit 22
                grep -Fq 'COLLECTED' <<<"$out_ok" || exit 23
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_ly_menu_tokens_shared_revoke_submenu_flows(self):
        if run_bash("command -v jq >/dev/null").returncode != 0:
            self.skipTest("jq is required for menu_tokens test")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ly_lib = root / "ly_lib.sh"
            ly = (REPO_ROOT / "scripts/ly.sh").read_text(encoding="utf-8")
            ly_lib.write_text(ly.removesuffix("\nmain\n"), encoding="utf-8", newline="\n")
            shutil.copyfile(REPO_ROOT / "scripts/core-paths.sh", root / "core-paths.sh")
            result = run_bash(
                f"""
                set +e
                source '{to_bash_path(ly_lib)}'
                root='{to_bash_path(root)}'
                prefix='{to_bash_path(root)}'
                interactive=false
                color=false
                require_initialized() {{ return 0; }}
                pause_if_interactive() {{ return 0; }}
                menu_heading() {{ :; }}
                menu_item() {{ printf 'ITEM:%s:%s\\n' "$1" "$2"; }}
                confirm() {{ printf 'CONFIRM:%s\\n' "$*"; return 0; }}

                log_file='{to_bash_path(root / "vsm.log")}'
                run_case() {{
                  local isolated_flag=$1
                  shift
                  local -a answers=("$@")
                  local step=0
                  : >"$log_file"
                  choose() {{
                    step=$((step + 1))
                    [[ $step -le ${{#answers[@]}} ]] || return 1
                    answer=${{answers[$((step - 1))]}}
                    [[ $answer != 0 ]] || return 1
                  }}
                  vsm() {{
                    printf '%s\\n' "$*" >>"$log_file"
                    if [[ $1 == token && $2 == list ]]; then
                      printf '%s\\n' '[{{"name":"phone","masked":"tok***111","default":true,"status":"active"}},{{"name":"laptop","masked":"tok***222","default":false,"status":"active"}},{{"name":"tablet","masked":"tok***333","default":false,"status":"active"}}]'
                    elif [[ $1 == token && $2 == status ]]; then
                      printf '{{"isolated":%s,"supported":true,"cores_installed":true,"official_cores_installed":true,"pending_revocations":false}}\\n' "$isolated_flag"
                    fi
                  }}
                  menu_tokens
                }}

                out_all=$(run_case false 3 1 1 2>&1)
                grep -Fq 'CONFIRM:确认吊销「phone」并断开全部共享连接？其他有效订阅 2 个。' <<<"$out_all" || exit 11
                grep -Fq '所有共享用户会掉线' <<<"$out_all" || exit 12
                grep -Fq '其他用户须刷新原订阅' <<<"$out_all" || exit 13
                grep -Fq '已手动导入的节点须重新导入' <<<"$out_all" || exit 14
                grep -Fq 'ITEM:1:吊销并断开全部共享连接' <<<"$out_all" || exit 15
                grep -Fq 'ITEM:2:仅停用下载链接' <<<"$out_all" || exit 16
                grep -Fxq 'token revoke --disconnect-all -- phone' "$log_file" || exit 17
                if grep -Fxq 'token revoke -- phone' "$log_file"; then exit 18; fi

                out_legacy=$(run_case false 3 1 2 2>&1)
                grep -Fq '已导入的旧节点仍可继续使用' <<<"$out_legacy" || exit 21
                grep -Fxq 'token revoke -- phone' "$log_file" || exit 22
                if grep -Fq 'disconnect-all' "$log_file"; then exit 23; fi

                out_cancel=$(run_case false 3 1 0 2>&1)
                if grep -Fq 'token revoke' "$log_file"; then exit 31; fi
                if grep -Fq 'CONFIRM:' <<<"$out_cancel"; then exit 32; fi

                out_iso=$(run_case true 3 1 2>&1)
                grep -Fq 'CONFIRM:确认吊销「phone」，停止下载并断开该订阅的节点连接' <<<"$out_iso" || exit 11
                if grep -Fq '选择吊销方式' <<<"$out_iso"; then exit 12; fi
                if grep -Fq '吊销并断开全部共享连接' <<<"$out_iso"; then exit 13; fi
                if grep -Fq '仅停用下载链接' <<<"$out_iso"; then exit 14; fi
                grep -Fxq 'token revoke -- phone' "$log_file" || exit 15
                if grep -Fq 'disconnect-all' "$log_file"; then exit 16; fi
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_revocable_cores_accepts_prerelease_version_and_rejects_invalid(self):
        if run_bash("command -v jq >/dev/null").returncode != 0:
            self.skipTest("jq is required for revocable-cores test")
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            pack = to_bash_path(REPO_ROOT / "scripts/prepare-installer.py")
            tmpl = to_bash_path(REPO_ROOT / "scripts/revocable-cores.sh")
            result = run_bash(
                f"""
                set +e
                cd '{to_bash_path(work)}'
                openssl genpkey -algorithm ED25519 -out fixture.pem
                public_key=$(openssl pkey -in fixture.pem -pubout -outform DER | tail -c 32 | od -An -v -tx1 | tr -d ' \\n')
                VSM_RELEASE_PUBLIC_KEY_HEX="$public_key" python3 '{pack}' --template '{tmpl}' revocable-cores.sh

                sed 's/(( EUID != 0 ))/false/' revocable-cores.sh > revocable-test.sh
                check_ver() {{
                  local ver=$1 mock_bin='{to_bash_path(work / "bin")}'
                  mkdir -p "$mock_bin"
                  cat >"$mock_bin/dpkg" <<'SH'
#!/usr/bin/env bash
printf 'amd64\n'
SH
                  cat >"$mock_bin/vsm" <<SH
#!/usr/bin/env bash
printf 'vps-sub-meter %s\n' '$ver'
SH
                  cat >"$mock_bin/curl" <<'SH'
#!/usr/bin/env bash
printf 'URL:%s\n' "${{@: -1}}" >&2
exit 42
SH
                  chmod +x "$mock_bin/dpkg" "$mock_bin/vsm" "$mock_bin/curl"
                  PATH="$mock_bin:$PATH" bash ./revocable-test.sh 2>&1
                  return "${{PIPESTATUS[0]}}"
                }}

                out_pre=$(check_ver '2.7.1-rc.1')
                rc_pre=$?
                [[ $rc_pre -eq 42 ]] || {{ echo "pre exit=$rc_pre out=$out_pre" >&2; exit 21; }}
                grep -Fq 'releases/download/v2.7.1-rc.1/manifest-amd64.json' <<<"$out_pre" || exit 22

                out_bad=$(check_ver '2.7')
                rc_bad=$?
                [[ $rc_bad -eq 2 ]] || exit 23
                grep -Fq '无法确认已安装版本' <<<"$out_bad" || exit 24

                out_plus=$(check_ver '2.7.1+bad')
                rc_plus=$?
                [[ $rc_plus -eq 2 ]] || exit 25
                grep -Fq '无法确认已安装版本' <<<"$out_plus" || exit 26
                """,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
