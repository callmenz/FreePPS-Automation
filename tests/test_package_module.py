#!/usr/bin/env python3
"""FreePPS 打包回归测试（仅 Python 标准库 + sh，无网络依赖）。

运行：
    python tests/test_package_module.py
或：
    python -m unittest discover -s tests -p "test_*.py"
"""

import importlib.util
import shutil
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "freepps_package_module", ROOT / "package_module.py"
)
package_module = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(package_module)

VERSION = "1.7.1"
# ELF64 头 + e_machine=0xB7(AArch64)，足够通过 check_elf_aarch64。
FAKE_ELF = b"\x7fELF\x02\x01\x01\x00" + b"\x00" * 10 + b"\xb7\x00"
PROP = (
    "id=FreePPS\n"
    "name=FreePPS\n"
    f"version=v{VERSION}\n"
    f"versionCode={package_module.EXPECTED_VERSION_CODE}\n"
    "author=test\n"
    "description=test\n"
    "# 更新渠道：手动 Release\n"
)
SCRIPT = "#!/sbin/sh\ntrue\n"
HAS_SHELL = bool(shutil.which("sh") or shutil.which("bash"))


def write_module(root: Path) -> None:
    files = {
        "module.prop": PROP,
        "customize.sh": SCRIPT,
        "service.sh": SCRIPT,
        "action.sh": SCRIPT,
        "control.sh": SCRIPT,
        "store.sh": SCRIPT,
        "wifi_events.sh": SCRIPT,
        "uninstall.sh": SCRIPT,
        "free": "0\n",
        "FORMAT.md": "# test\n",
        "META-INF/com/google/android/update-binary": "#!/sbin/sh\nOUTFD=$2\n",
        "META-INF/com/google/android/updater-script": "#MAGISK\n",
        "bin/FreePPS": FAKE_ELF,
    }
    for rel, content in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, bytes):
            path.write_bytes(content)
        else:
            path.write_text(content, encoding="utf-8", newline="\n")


class PackageModuleTests(unittest.TestCase):
    def test_normalize_text(self):
        self.assertEqual(
            package_module.normalize_text(b"a\r\nb\rc\n"), b"a\nb\nc\n"
        )

    def test_parse_module_prop(self):
        props = package_module.parse_module_prop(PROP, VERSION)
        self.assertEqual(props["id"], "FreePPS")
        self.assertEqual(props["version"], f"v{VERSION}")

    def test_parse_module_prop_rejects_version_mismatch(self):
        bad = PROP.replace(f"version=v{VERSION}", "version=v9.9.9")
        with self.assertRaises(SystemExit) as ctx:
            package_module.parse_module_prop(bad, VERSION)
        self.assertIn("version", str(ctx.exception))

    def test_parse_module_prop_rejects_version_code_mismatch(self):
        bad = PROP.replace(
            f"versionCode={package_module.EXPECTED_VERSION_CODE}", "versionCode=1"
        )
        with self.assertRaises(SystemExit) as ctx:
            package_module.parse_module_prop(bad, VERSION)
        self.assertIn("versionCode", str(ctx.exception))

    def test_parse_module_prop_rejects_update_json(self):
        bad = PROP + "updateJson=https://example.invalid/update.json\n"
        with self.assertRaises(SystemExit) as ctx:
            package_module.parse_module_prop(bad, VERSION)
        self.assertIn("updateJson", str(ctx.exception))

    def test_store_sh_is_executable(self):
        self.assertEqual(package_module.mode_for("store.sh"), 0o755)
        self.assertEqual(package_module.mode_for("module.prop"), 0o644)

    def test_collect_files_rejects_unknown(self):
        with tempfile.TemporaryDirectory() as temp:
            module_dir = Path(temp)
            write_module(module_dir)
            (module_dir / "debug.log").write_text("x\n", encoding="utf-8")
            with self.assertRaises(SystemExit) as ctx:
                package_module.collect_files(module_dir)
            self.assertIn("debug.log", str(ctx.exception))

    @unittest.skipUnless(HAS_SHELL, "需要 sh/bash 执行语法检查")
    def test_package_outputs_lf_checksum_and_modes(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            module_dir = root / "module"
            output_dir = root / "output"
            binary = root / "FreePPS"
            write_module(module_dir)
            binary.write_bytes(FAKE_ELF)
            # 输入带 CRLF，确认打包后文本归一化为 LF。
            (module_dir / "module.prop").write_bytes(PROP.replace("\n", "\r\n").encode())

            zip_path, checksum_path = package_module.package(
                module_dir, binary, output_dir, VERSION
            )

            checksum_bytes = checksum_path.read_bytes()
            self.assertNotIn(b"\r", checksum_bytes)
            self.assertEqual(
                checksum_bytes,
                f"{package_module.sha256_of(zip_path)}  FreePPS_v{VERSION}.zip\n".encode(),
            )

            with zipfile.ZipFile(zip_path) as zf:
                names = set(zf.namelist())
                self.assertEqual(
                    names, package_module.MODULE_FILES | package_module.GENERATED_FILES
                )
                self.assertNotIn(b"\r", zf.read("module.prop"))
                store_mode = (zf.getinfo("store.sh").external_attr >> 16) & 0o777
                prop_mode = (zf.getinfo("module.prop").external_attr >> 16) & 0o777
                self.assertEqual(store_mode, 0o755)
                self.assertEqual(prop_mode, 0o644)
                sha_text = zf.read("bin/FreePPS.sha256").decode("ascii")
                digest = package_module.hashlib.sha256(zf.read("bin/FreePPS")).hexdigest()
                self.assertEqual(sha_text, f"{digest}  bin/FreePPS\n")

    @unittest.skipUnless(HAS_SHELL, "需要 sh/bash 执行语法检查")
    def test_failure_keeps_old_artifacts(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            module_dir = root / "module"
            output_dir = root / "output"
            binary = root / "FreePPS"
            write_module(module_dir)
            binary.write_bytes(FAKE_ELF)
            (module_dir / "free").write_text("1\n", encoding="utf-8")
            output_dir.mkdir()
            old_zip = output_dir / f"FreePPS_v{VERSION}.zip"
            old_sha = output_dir / f"FreePPS_v{VERSION}.zip.sha256"
            old_zip.write_bytes(b"old-zip")
            old_sha.write_bytes(b"old-sha\n")

            with self.assertRaises(SystemExit):
                package_module.package(module_dir, binary, output_dir, VERSION)

            self.assertEqual(old_zip.read_bytes(), b"old-zip")
            self.assertEqual(old_sha.read_bytes(), b"old-sha\n")
            self.assertEqual(
                sorted(path.name for path in output_dir.iterdir()),
                sorted([old_zip.name, old_sha.name]),
            )


if __name__ == "__main__":
    unittest.main()
