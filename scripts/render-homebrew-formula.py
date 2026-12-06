#!/usr/bin/env python3
"""Render Homebrew Formula/zpi.rb from release archive SHA-256 checksums."""
import argparse
from pathlib import Path


TEMPLATE = '''class Zpi < Formula
  desc "Native Zig terminal coding agent"
  homepage "https://zpi.yuchu.me"
  version "{version}"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/syuchua/zpi/releases/download/v{version}/zpi-{version}-macos-arm64.tar.gz"
      sha256 "{macos_arm64}"
    end
    on_intel do
      url "https://github.com/syuchua/zpi/releases/download/v{version}/zpi-{version}-macos-x64.tar.gz"
      sha256 "{macos_x64}"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/syuchua/zpi/releases/download/v{version}/zpi-{version}-linux-arm64-gnu.tar.gz"
      sha256 "{linux_arm64}"
    end
    on_intel do
      url "https://github.com/syuchua/zpi/releases/download/v{version}/zpi-{version}-linux-x64-gnu.tar.gz"
      sha256 "{linux_x64}"
    end
  end

  def install
    bin.install "bin/zpi"
    include.install Dir["include/*"] if Dir.exist?("include")
    pkgshare.install Dir["share/zpi/*"] if Dir.exist?("share/zpi")
    generate_completions_from_executable(bin/"zpi", "completion")
  end

  test do
    assert_match "zpi #{{version}}", shell_output("#{{bin}}/zpi --version")
  end
end
'''


def validate_sha(value: str, label: str) -> str:
    v = value.strip().lower()
    if len(v) != 64 or any(c not in '0123456789abcdef' for c in v):
        raise SystemExit(f'Invalid SHA-256 for {label}: {value!r}')
    return v


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version', required=True, help='Release version (e.g. 0.3.5 or v0.3.5)')
    parser.add_argument('--macos-arm64', required=True)
    parser.add_argument('--macos-x64', required=True)
    parser.add_argument('--linux-arm64', required=True)
    parser.add_argument('--linux-x64', required=True)
    parser.add_argument('--output', type=Path, help='Output file path (prints to stdout if omitted)')
    args = parser.parse_args()

    version = args.version.lstrip('v').strip()
    rendered = TEMPLATE.format(
        version=version,
        macos_arm64=validate_sha(args.macos_arm64, 'macos-arm64'),
        macos_x64=validate_sha(args.macos_x64, 'macos-x64'),
        linux_arm64=validate_sha(args.linux_arm64, 'linux-arm64'),
        linux_x64=validate_sha(args.linux_x64, 'linux-x64'),
    )
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(rendered)
    else:
        print(rendered, end='')


if __name__ == '__main__':
    main()
