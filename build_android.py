#!/usr/bin/env python3
"""FreePPS Android (aarch64) 构建脚本。

- 自动定位 NDK（ANDROID_NDK_HOME/ANDROID_NDK_ROOT，其次 $FREEPPS_TOOLCHAIN/android-ndk-r27d、~/android-ndk）
- 为 cargo/cc 注入 aarch64 clang/ar 与 16 KiB page-size linker 参数
- cargo fmt 只做 --check，不再自动改写源码
- cargo build 使用 --locked，NDK 缺失或工具链不完整时直接失败
"""

import argparse
import os
import platform
import shutil
import subprocess
import sys
from pathlib import Path

TARGET = "aarch64-linux-android"
API_LEVEL = 21
MAX_PAGE_SIZE_FLAG = "-C link-arg=-Wl,-z,max-page-size=16384"
PROJECT_ROOT = Path(__file__).resolve().parent
def default_toolchain_root() -> Path:
    """从 FREEPPS_TOOLCHAIN 或当前 cargo 路径推导工具链根目录。"""
    configured = os.environ.get("FREEPPS_TOOLCHAIN")
    if configured:
        return Path(configured)
    cargo = shutil.which("cargo")
    if cargo:
        resolved = Path(cargo).resolve()
        # <toolchain>/cargo/bin/cargo[.exe] -> <toolchain>
        if resolved.parent.name.lower() == "bin" and resolved.parent.parent.name.lower() == "cargo":
            return resolved.parents[2]
    return Path.home() / "freepps-toolchain"


TOOLCHAIN_ROOT = default_toolchain_root()
NDK_CANDIDATES = (
    TOOLCHAIN_ROOT / "android-ndk-r27d",
    Path.home() / "android-ndk",
)


def find_ndk() -> Path:
    candidates = []
    for env_name in ("ANDROID_NDK_HOME", "ANDROID_NDK_ROOT"):
        value = os.environ.get(env_name)
        if value:
            candidates.append(Path(value))
    candidates.extend(NDK_CANDIDATES)

    for candidate in candidates:
        if (candidate / "source.properties").is_file():
            return candidate.resolve()

    checked = "\n  ".join(str(path) for path in candidates)
    raise SystemExit(
        "未找到 Android NDK（需要含 source.properties 的 NDK 根目录）。\n"
        f"已检查:\n  {checked}\n"
        "请设置 ANDROID_NDK_HOME 指向 NDK 根目录（本项目使用 NDK r27d）。"
    )


def host_tag() -> str:
    system = platform.system()
    if system == "Windows":
        return "windows-x86_64"
    if system == "Darwin":
        return "darwin-x86_64"
    if system == "Linux":
        return "linux-x86_64"
    raise SystemExit(f"不支持的构建平台: {system}")


def find_tool(name: str):
    found = shutil.which(name)
    if found:
        return found
    suffix = ".exe" if os.name == "nt" else ""
    candidates = (
        TOOLCHAIN_ROOT / "cargo" / "bin" / f"{name}{suffix}",
        Path.home() / ".cargo" / "bin" / f"{name}{suffix}",
    )
    for candidate in candidates:
        if candidate.is_file():
            return str(candidate)
    return None


def build_env(ndk: Path):
    bin_dir = ndk / "toolchains" / "llvm" / "prebuilt" / host_tag() / "bin"
    exe = ".cmd" if os.name == "nt" else ""
    clang = bin_dir / f"aarch64-linux-android{API_LEVEL}-clang{exe}"
    clangxx = bin_dir / f"aarch64-linux-android{API_LEVEL}-clang++{exe}"
    ar = bin_dir / ("llvm-ar.exe" if os.name == "nt" else "llvm-ar")

    missing = [str(path) for path in (clang, clangxx, ar) if not path.is_file()]
    if missing:
        raise SystemExit("NDK 工具链不完整，缺少:\n  " + "\n  ".join(missing))

    env = os.environ.copy()
    env["ANDROID_NDK_HOME"] = str(ndk)
    # cc-rs 同时识别带连字符与下划线的 target 环境变量，两种都设置。
    env["CC_aarch64-linux-android"] = str(clang)
    env["CC_aarch64_linux_android"] = str(clang)
    env["CXX_aarch64-linux-android"] = str(clangxx)
    env["CXX_aarch64_linux_android"] = str(clangxx)
    env["AR_aarch64-linux-android"] = str(ar)
    env["AR_aarch64_linux_android"] = str(ar)
    env["CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER"] = str(clang)
    env["CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS"] = MAX_PAGE_SIZE_FLAG

    cargo = find_tool("cargo")
    if cargo is None:
        raise SystemExit(
            "找不到 cargo。请 source $FREEPPS_TOOLCHAIN/env.sh，或把 cargo 加入 PATH。"
        )
    env["PATH"] = str(Path(cargo).parent) + os.pathsep + env.get("PATH", "")

    # 使用 FREEPPS_TOOLCHAIN 下的 cargo 时，补齐其 rustup/cargo 环境与 target 目录。
    cargo_under_toolchain = str(Path(cargo)).lower().startswith(str(TOOLCHAIN_ROOT).lower())
    if cargo_under_toolchain:
        if (TOOLCHAIN_ROOT / "rustup").is_dir():
            env.setdefault("RUSTUP_HOME", str(TOOLCHAIN_ROOT / "rustup"))
        if (TOOLCHAIN_ROOT / "cargo").is_dir():
            env.setdefault("CARGO_HOME", str(TOOLCHAIN_ROOT / "cargo"))
        if "CARGO_TARGET_DIR" not in env and (TOOLCHAIN_ROOT / "target").is_dir():
            env["CARGO_TARGET_DIR"] = str(TOOLCHAIN_ROOT / "target")

    return env


def run_command(command, env, capture=False):
    print("$ " + " ".join(str(part) for part in command))
    return subprocess.run(
        command,
        cwd=PROJECT_ROOT,
        env=env,
        capture_output=capture,
        encoding="utf-8",
        errors="replace",
    )


def add_android_target(env) -> None:
    print("添加 Android 64 位目标...")
    rustup = find_tool("rustup")
    if rustup is None:
        print("警告：未找到 rustup，跳过 target 添加；若构建提示 target 缺失，请手动执行 rustup target add")
        return
    result = run_command([rustup, "target", "add", TARGET], env)
    if result.returncode != 0:
        raise SystemExit(f"添加 Android 目标失败（exit {result.returncode}）")


def run_fmt_and_clippy(env, cargo: str, skip_clippy: bool = False) -> None:
    print("检查代码格式（cargo fmt -- --check，不会改写源码）...")
    result = run_command([cargo, "fmt", "--", "--check"], env, capture=True)
    if result.returncode != 0:
        if result.stdout:
            print(result.stdout.rstrip())
        if result.stderr:
            print(result.stderr.rstrip())
        raise SystemExit("代码格式不符合 rustfmt；请手动运行 cargo fmt 后重新构建")
    print("代码格式检查通过")

    if skip_clippy:
        print("已跳过 clippy 检查")
        return

    print("运行 clippy 检查...")
    result = run_command(
        [cargo, "clippy", "--target", TARGET, "--locked", "--", "-D", "warnings"], env
    )
    if result.returncode != 0:
        raise SystemExit("clippy 检查失败，请修复警告后重新构建")
    print("clippy 检查通过")


def build_android(env, cargo: str) -> None:
    print("构建 Android 64 位版本（--locked）...")
    result = run_command([cargo, "build", "--target", TARGET, "--release", "--locked"], env)
    if result.returncode != 0:
        raise SystemExit(f"构建 Android 版本失败（exit {result.returncode}）")


def read_binary_name() -> str:
    cargo_toml_path = PROJECT_ROOT / "Cargo.toml"
    in_package = False
    with cargo_toml_path.open("r", encoding="utf-8") as handle:
        for raw_line in handle:
            line = raw_line.strip()
            if line.startswith("[") and line.endswith("]"):
                in_package = line == "[package]"
                continue
            if in_package and line.startswith("name"):
                key, _, value = line.partition("=")
                if key.strip() == "name":
                    return value.strip().strip("\"'")
    raise SystemExit("无法从 Cargo.toml 的 [package] 段读取项目名称")


def copy_binary_to_output(env, binary_name: str) -> None:
    print("将构建的二进制文件复制到 output 文件夹...")
    target_dir = Path(env.get("CARGO_TARGET_DIR") or (PROJECT_ROOT / "target"))
    source_path = target_dir / TARGET / "release" / binary_name
    if not source_path.is_file():
        print(f"错误：找不到构建的二进制文件: {source_path}")
        release_dir = source_path.parent
        if release_dir.is_dir():
            print(f"在 {release_dir} 中找到的文件：")
            for item in sorted(release_dir.iterdir()):
                if item.is_file() and not item.name.endswith(".d"):
                    print(f"  - {item.name}")
        raise SystemExit(1)

    output_dir = PROJECT_ROOT / "output"
    output_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source_path, output_dir / binary_name)
    print(f"二进制文件 '{binary_name}' 已成功复制到 output 文件夹！")


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description="FreePPS Android aarch64 构建脚本")
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="只检查 NDK 环境并打印将执行的命令，不实际构建",
    )
    parser.add_argument(
        "--skip-clippy",
        action="store_true",
        help="跳过 clippy 检查（仅本地调试用）",
    )
    return parser.parse_args(argv)


def main(argv=None) -> int:
    args = parse_args(argv)
    print("FreePPS Android 构建脚本 (aarch64)")

    ndk = find_ndk()
    print(f"NDK: {ndk}")
    env = build_env(ndk)
    cargo = find_tool("cargo")
    binary_name = read_binary_name()
    print(f"target: {TARGET} (API {API_LEVEL}, max-page-size=16384)")
    print(f"linker: {env['CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER']}")
    print(f"CC: {env['CC_aarch64_linux_android']}")
    print(f"AR: {env['AR_aarch64_linux_android']}")
    print(f"CARGO_TARGET_DIR: {env.get('CARGO_TARGET_DIR') or (PROJECT_ROOT / 'target')}")

    if args.dry_run:
        print("dry-run：以下命令未执行")
        print(f"  {cargo} fmt -- --check")
        print(f"  {cargo} clippy --target {TARGET} --locked -- -D warnings")
        print(f"  {cargo} build --target {TARGET} --release --locked")
        print(f"  copy {TARGET}/release/{binary_name} -> output/{binary_name}")
        return 0

    add_android_target(env)
    run_fmt_and_clippy(env, cargo, skip_clippy=args.skip_clippy)
    build_android(env, cargo)
    copy_binary_to_output(env, binary_name)
    print("构建完成！")
    return 0


if __name__ == "__main__":
    sys.exit(main())
