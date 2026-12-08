#!/usr/bin/env python3
"""FreePPS 模块打包。

约束（对应审查报告 L1/L3）：
- 显式白名单：只打包模块必需文件，出现未知文件立即失败并列出
- module.prop 必填字段、id、version、versionCode 校验
- module.prop、META-INF 与所有 .sh 强制 LF；仅对明确的文本文件归一化
- 打包前对模块内 .sh 执行 sh -n，安装器脚本固定 0755
- 先写临时 ZIP，自检通过后原子替换；失败不破坏旧产物
- 外层 .sha256 固定 LF（P0-08），并在写入后断言不含 CR
- 输出 SHA-256
"""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

# 明确的文本文件清单：只有这些文件会做 CR→LF 归一化。
TEXT_FILES = {
    "FORMAT.md",
    "META-INF/com/google/android/update-binary",
    "META-INF/com/google/android/updater-script",
    "action.sh",
    "control.sh",
    "customize.sh",
    "free",
    "module.prop",
    "service.sh",
    "store.sh",
    "uninstall.sh",
    "wifi_events.sh",
}
# 二进制/资源文件保持原样。
BINARY_FILES = {"bin/FreePPS"}
# 模块内容白名单：只有这些文件会被打包。bin/FreePPS.sha256 由脚本生成。
MODULE_FILES = TEXT_FILES | BINARY_FILES
GENERATED_FILES = {"bin/FreePPS.sha256"}

EXECUTABLE_FILES = {
    "action.sh",
    "bin/FreePPS",
    "control.sh",
    "customize.sh",
    "service.sh",
    "store.sh",
    "uninstall.sh",
    "wifi_events.sh",
    "META-INF/com/google/android/update-binary",
}

# 安装器必需脚本：必须存在且以 0755 打包（store.sh 为 sourced-only，也保留执行位）。
INSTALLER_SCRIPTS = (
    "customize.sh",
    "service.sh",
    "control.sh",
    "wifi_events.sh",
    "action.sh",
    "uninstall.sh",
    "store.sh",
)

REQUIRED_PROPS = ("id", "name", "version", "versionCode", "author", "description")
EXPECTED_ID = "FreePPS"
EXPECTED_VERSION_CODE = "20261208"


def get_version(cargo_toml_path: Path) -> str:
    content = cargo_toml_path.read_text(encoding="utf-8")
    match = re.search(r'^version\s*=\s*"([^"]+)"', content, re.MULTILINE)
    if not match:
        raise SystemExit("无法从 Cargo.toml 读取版本号")
    return match.group(1)


def resolve_binary(project_root: Path) -> Path:
    """优先使用本次构建产物，其次回退到 output/FreePPS。"""
    candidates = []
    cargo_target = os.environ.get("CARGO_TARGET_DIR")
    if cargo_target:
        candidates.append(Path(cargo_target) / "aarch64-linux-android" / "release" / "FreePPS")
    candidates.append(project_root / "target" / "aarch64-linux-android" / "release" / "FreePPS")
    candidates.append(project_root / "output" / "FreePPS")
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise SystemExit(
        "找不到 aarch64 的 FreePPS 产物。请先运行 $FREEPPS_TOOLCHAIN/build-freepps.sh，"
        "或把产物放到 output/FreePPS。"
    )


def check_elf_aarch64(path: Path) -> None:
    head = path.read_bytes()[:20]
    if len(head) < 20 or head[:4] != b"\x7fELF":
        raise SystemExit(f"{path} 不是 ELF 文件")
    machine = int.from_bytes(head[18:20], "little")
    if machine != 0xB7:
        raise SystemExit(f"{path} 不是 AArch64（e_machine=0x{machine:X}）")


def normalize_text(data: bytes) -> bytes:
    return data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")


def parse_module_prop(text: str, expected_version: str) -> dict[str, str]:
    """解析并校验 module.prop；注释（# 开头）与空行忽略。"""
    props: dict[str, str] = {}
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            raise SystemExit(f"module.prop 第 {lineno} 行不是 key=value: {raw!r}")
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if not key:
            raise SystemExit(f"module.prop 第 {lineno} 行缺少字段名")
        if key in props:
            raise SystemExit(f"module.prop 重复字段: {key}")
        props[key] = value

    missing = [key for key in REQUIRED_PROPS if not props.get(key)]
    if missing:
        raise SystemExit("module.prop 缺少必填字段: " + ", ".join(missing))
    if props["id"] != EXPECTED_ID:
        raise SystemExit(f"module.prop id 必须是 {EXPECTED_ID}，当前为 {props['id']!r}")
    actual_version = props["version"].lstrip("vV")
    if actual_version != expected_version:
        raise SystemExit(
            f"module.prop version 与 Cargo.toml 不一致: "
            f"{props['version']!r} vs {expected_version!r}"
        )
    if props["versionCode"] != EXPECTED_VERSION_CODE:
        raise SystemExit(
            f"module.prop versionCode 必须是 {EXPECTED_VERSION_CODE}，"
            f"当前为 {props['versionCode']!r}"
        )
    if "updateJson" in props:
        raise SystemExit("module.prop 仍包含 updateJson（当前渠道为手动 Release，无自动更新）")
    return props


def collect_files(module_dir: Path) -> list[str]:
    """收集模块目录文件；白名单之外的文件直接失败并列出。"""
    found: list[str] = []
    unknown: list[str] = []
    for path in sorted(module_dir.rglob("*")):
        if path.is_dir():
            continue
        rel = path.relative_to(module_dir).as_posix()
        if rel in GENERATED_FILES:
            raise SystemExit(f"{rel} 由打包脚本生成，请勿放在 module/ 目录")
        if rel not in MODULE_FILES:
            unknown.append(rel)
        found.append(rel)

    if unknown:
        raise SystemExit(
            "模块目录包含白名单之外的文件，拒绝打包"
            "（如确需打包请更新 MODULE_FILES）:\n  " + "\n  ".join(unknown)
        )
    missing = sorted(MODULE_FILES - set(found))
    if missing:
        raise SystemExit("缺少必需文件: " + ", ".join(missing))
    return sorted(found)


def mode_for(rel: str) -> int:
    return 0o755 if rel in EXECUTABLE_FILES else 0o644


def find_shell() -> str:
    for name in ("sh", "bash"):
        path = shutil.which(name)
        if path:
            return path
    raise SystemExit(
        "找不到 sh/bash，无法执行模块脚本语法检查；请在 Git Bash/WSL 中运行打包"
    )


def check_shell_syntax(stage_dir: Path, files: list[str]) -> None:
    shell = find_shell()
    scripts = [rel for rel in files if rel.endswith(".sh")]
    for rel in scripts:
        result = subprocess.run(
            [shell, "-n", str(stage_dir / rel)],
            capture_output=True,
            encoding="utf-8",
            errors="replace",
        )
        if result.returncode != 0:
            detail = (result.stderr or result.stdout).strip()
            raise SystemExit(f"shell 语法检查失败: {rel}\n{detail}")
    print(f"  shell 语法检查通过: {', '.join(scripts)}")


def stage_module(module_dir: Path, binary: Path, stage_dir: Path, version: str) -> list[str]:
    files = collect_files(module_dir)
    prop_text = (module_dir / "module.prop").read_text(encoding="utf-8")
    parse_module_prop(prop_text, version)

    for script in INSTALLER_SCRIPTS:
        if script not in files:
            raise SystemExit(f"缺少安装器脚本: {script}")
        if mode_for(script) != 0o755:
            raise SystemExit(f"安装器脚本权限配置错误（应为 0755）: {script}")

    for rel in sorted(MODULE_FILES):
        src = module_dir / rel
        dst = stage_dir / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if rel in BINARY_FILES:
            shutil.copy2(binary, dst)
            check_elf_aarch64(dst)
        elif rel in TEXT_FILES:
            dst.write_bytes(normalize_text(src.read_bytes()))
        else:
            shutil.copy2(src, dst)

    # 校验和文件由打包过程生成，避免手工维护导致与二进制失配。
    # 文件名使用 bin/FreePPS，保证在模块根目录执行 sha256sum -c 可校验。
    digest = hashlib.sha256((stage_dir / "bin/FreePPS").read_bytes()).hexdigest()
    (stage_dir / "bin/FreePPS.sha256").write_text(
        f"{digest}  bin/FreePPS\n", encoding="utf-8", newline="\n"
    )

    check_shell_syntax(stage_dir, files)
    return sorted(files + sorted(GENERATED_FILES))


def write_zip(stage_dir: Path, files: list[str], zip_path: Path) -> None:
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
        for rel in files:
            info = zipfile.ZipInfo(rel, date_time=(2026, 1, 1, 0, 0, 0))
            info.create_system = 3  # Unix，保证解包时保留权限
            info.external_attr = (0o100000 | mode_for(rel)) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            zf.writestr(info, (stage_dir / rel).read_bytes())


def verify_zip(zip_path: Path, version: str) -> None:
    expected = MODULE_FILES | GENERATED_FILES
    with zipfile.ZipFile(zip_path) as zf:
        names = [info.filename for info in zf.infolist()]
        if len(names) != len(set(names)):
            raise SystemExit("ZIP 自检失败，包含重复条目")

        extra = sorted(set(names) - expected)
        if extra:
            raise SystemExit("ZIP 包含白名单之外的文件: " + ", ".join(extra))
        missing = sorted(expected - set(names))
        if missing:
            raise SystemExit("ZIP 自检失败，缺少: " + ", ".join(missing))

        for info in zf.infolist():
            rel = info.filename
            actual_mode = (info.external_attr >> 16) & 0o777
            expected_mode = mode_for(rel)
            if actual_mode != expected_mode:
                raise SystemExit(
                    f"ZIP 权限错误: {rel} 是 {actual_mode:o}，应为 {expected_mode:o}"
                )
            data = zf.read(info)
            if rel in TEXT_FILES or rel in GENERATED_FILES:
                if b"\r" in data:
                    raise SystemExit(f"ZIP 内文本文件仍有 CR: {rel}")

        free_value = zf.read("free").decode("utf-8", errors="replace").strip()
        if free_value != "0":
            raise SystemExit(f"初装默认状态必须是 free=0，当前为 {free_value!r}")

        binary_digest = hashlib.sha256(zf.read("bin/FreePPS")).hexdigest()
        sha_data = zf.read("bin/FreePPS.sha256")
        if b"\r" in sha_data:
            raise SystemExit("bin/FreePPS.sha256 含 CR，无法在 Android 上校验")
        try:
            sha_text = sha_data.decode("ascii")
        except UnicodeDecodeError:
            raise SystemExit("bin/FreePPS.sha256 不是 ASCII 文本")
        match = re.fullmatch(r"([0-9a-f]{64})  bin/FreePPS\n", sha_text)
        if not match:
            raise SystemExit("bin/FreePPS.sha256 格式错误，应为 '<sha256>  bin/FreePPS\\n'")
        if match.group(1) != binary_digest:
            raise SystemExit("bin/FreePPS.sha256 与二进制不一致")

        prop_text = zf.read("module.prop").decode("utf-8", errors="replace")
        parse_module_prop(prop_text, version)

        updater_script = zf.read("META-INF/com/google/android/updater-script")
        if updater_script.strip() != b"#MAGISK":
            raise SystemExit("updater-script 内容必须是 #MAGISK")

        update_binary = zf.read("META-INF/com/google/android/update-binary")
        if not update_binary.startswith(b"#!/sbin/sh"):
            raise SystemExit("update-binary 缺少 #!/sbin/sh")
        if b"OUTFD" not in update_binary:
            raise SystemExit("update-binary 未兼容 Magisk 的 $OUTFD 输出")


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def package(module_dir: Path, binary: Path, output_dir: Path, version: str) -> tuple[Path, Path]:
    """打包到 output_dir；先写临时文件，自检通过后原子替换。"""
    output_dir.mkdir(parents=True, exist_ok=True)
    zip_path = output_dir / f"FreePPS_v{version}.zip"
    checksum_path = output_dir / f"FreePPS_v{version}.zip.sha256"
    tmp_zip = output_dir / f".{zip_path.name}.tmp-{os.getpid()}"
    tmp_sha = output_dir / f".{checksum_path.name}.tmp-{os.getpid()}"
    stage_dir = Path(tempfile.mkdtemp(prefix="freepps-package-", dir=output_dir))
    try:
        files = stage_module(module_dir, binary, stage_dir, version)
        write_zip(stage_dir, files, tmp_zip)
        verify_zip(tmp_zip, version)

        digest = sha256_of(tmp_zip)
        checksum = f"{digest}  {zip_path.name}\n"
        tmp_sha.write_text(checksum, encoding="utf-8", newline="\n")
        raw = tmp_sha.read_bytes()
        if b"\r" in raw:
            raise SystemExit("生成的 .sha256 含 CR，拒绝发布（P0-08）")
        if raw != checksum.encode("utf-8"):
            raise SystemExit("生成的 .sha256 字节与预期不一致")

        os.replace(tmp_zip, zip_path)
        try:
            os.replace(tmp_sha, checksum_path)
        except OSError:
            # 新 ZIP 已生效但校验文件未替换时，删除旧校验文件避免误导。
            try:
                checksum_path.unlink()
            except FileNotFoundError:
                pass
            raise
        final_raw = checksum_path.read_bytes()
        if b"\r" in final_raw:
            raise SystemExit(f".sha256 仍含 CR（P0-08）: {checksum_path}")
        return zip_path, checksum_path
    finally:
        shutil.rmtree(stage_dir, ignore_errors=True)
        for tmp in (tmp_zip, tmp_sha):
            try:
                tmp.unlink()
            except FileNotFoundError:
                pass


def main(argv: list[str] | None = None) -> int:
    # Windows 默认 GBK 控制台下避免 ✓ 等字符导致 UnicodeEncodeError
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

    project_root = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description="FreePPS 模块打包（白名单 + 自检）")
    parser.add_argument(
        "--module-dir",
        type=Path,
        default=project_root / "module",
        help="模块源目录（默认: <repo>/module）",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=project_root / "output",
        help="输出目录（默认: <repo>/output）",
    )
    parser.add_argument(
        "--binary",
        type=Path,
        default=None,
        help="指定 aarch64 native 产物（默认自动查找构建产物）",
    )
    args = parser.parse_args(argv)

    version = get_version(project_root / "Cargo.toml")
    if args.binary is not None:
        binary = args.binary.resolve()
        if not binary.is_file():
            raise SystemExit(f"指定的 native 产物不存在: {binary}")
    else:
        binary = resolve_binary(project_root)
    print(f"版本: {version}")
    print(f"native: {binary}")

    zip_path, checksum_path = package(
        args.module_dir.resolve(), binary, args.output_dir.resolve(), version
    )
    digest = sha256_of(zip_path)

    print(f"✓ 打包完成: {zip_path}")
    print(f"  文件数: {len(MODULE_FILES) + len(GENERATED_FILES)}")
    print(f"  大小: {zip_path.stat().st_size / 1024 / 1024:.2f} MB")
    print(f"  SHA-256: {digest}")
    print(f"  校验文件: {checksum_path}（LF）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
