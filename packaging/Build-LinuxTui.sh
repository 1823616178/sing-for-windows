#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

if [ -x "${HOME}/.cargo/bin/cargo" ]; then
  export PATH="${HOME}/.cargo/bin:${PATH}"
fi

ARCH=""
RUST_TARGET=""
OUTPUT_DIR="${ROOT_DIR}/dist"
BUNDLE_CORE=1
SKIP_TESTS=0
CARGO_TARGET_OVERRIDE=""

usage() {
  cat <<'EOF'
Usage: packaging/Build-LinuxTui.sh [options]

Options:
  --arch <amd64|arm64>         Target Linux architecture (default: host arch)
  --target <rust-triple>       Optional Cargo target triple (e.g. x86_64-unknown-linux-musl)
  --output-dir <dir>           Output directory for tarball and SHA256SUMS-linux.txt (default: dist)
  --bundle-core                Bundle verified official sing-box .tar.gz alongside chengliu-tui (default)
  --no-bundle-core             Skip bundling official sing-box archive
  --skip-tests                 Skip clippy and cargo test before release build
  --cargo-target-dir <dir>     Override CARGO_TARGET_DIR (auto-uses /tmp on WSL /mnt/*)
  -h, --help                   Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --arch)
      ARCH="${2:?missing value for --arch}"
      shift 2
      ;;
    --target)
      RUST_TARGET="${2:?missing value for --target}"
      shift 2
      ;;
    --output-dir)
      OUTPUT_DIR="${2:?missing value for --output-dir}"
      shift 2
      ;;
    --bundle-core)
      BUNDLE_CORE=1
      shift
      ;;
    --no-bundle-core)
      BUNDLE_CORE=0
      shift
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    --cargo-target-dir)
      CARGO_TARGET_OVERRIDE="${2:?missing value for --cargo-target-dir}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "Run Chengliu release in GitHub Actions to build Linux packages." >&2
  exit 1
fi

if [ -z "${ARCH}" ]; then
  case "$(uname -m)" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *)
      echo "Unsupported host architecture: $(uname -m). Pass --arch amd64|arm64." >&2
      exit 1
      ;;
  esac
fi

if [ "${ARCH}" != "amd64" ] && [ "${ARCH}" != "arm64" ]; then
  echo "Invalid --arch '${ARCH}'. Expected amd64 or arm64." >&2
  exit 2
fi

if [ -n "${CARGO_TARGET_OVERRIDE}" ]; then
  export CARGO_TARGET_DIR="${CARGO_TARGET_OVERRIDE}"
elif [[ "${ROOT_DIR}" == /mnt/* ]]; then
  export CARGO_TARGET_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/chengliu-linux-target"
else
  export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-${ROOT_DIR}/target}"
fi

VERSION="$(awk '
  /^\[workspace\.package\]/ { in_pkg = 1; next }
  /^\[/ { in_pkg = 0 }
  in_pkg && /^version[[:space:]]*=/ {
    gsub(/.*=[[:space:]]*"/, "")
    gsub(/".*/, "")
    print
    exit
  }
' "${ROOT_DIR}/Cargo.toml")"

if [[ ! "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Unable to parse workspace version from Cargo.toml (got '${VERSION}')." >&2
  exit 1
fi

echo "==> Packaging Chengliu Linux TUI v${VERSION} (linux/${ARCH})"
echo "    CARGO_TARGET_DIR=${CARGO_TARGET_DIR}"

LINUX_PKGS=(
  -p chengliu-contract
  -p chengliu-domain
  -p chengliu-clash-api
  -p chengliu-storage
  -p chengliu-core-dist
  -p chengliu-app
  -p chengliu-linux-runtime
  -p chengliu-tui
)

cd "${ROOT_DIR}"

if [ "${SKIP_TESTS}" -eq 0 ]; then
  echo "==> Running clippy across Linux workspace crates..."
  cargo clippy --locked "${LINUX_PKGS[@]}" --all-targets -- -D warnings

  echo "==> Running unit tests across Linux workspace crates..."
  cargo test --locked "${LINUX_PKGS[@]}" --lib
  cargo test --locked -p chengliu-tui --bin chengliu-tui
fi

echo "==> Building release binary (chengliu-tui)..."
BUILD_ARGS=(build --release --locked -p chengliu-tui)
if [ -n "${RUST_TARGET}" ]; then
  BUILD_ARGS+=(--target "${RUST_TARGET}")
  BIN_PATH="${CARGO_TARGET_DIR}/${RUST_TARGET}/release/chengliu-tui"
else
  BIN_PATH="${CARGO_TARGET_DIR}/release/chengliu-tui"
fi
cargo "${BUILD_ARGS[@]}"

if [ ! -f "${BIN_PATH}" ]; then
  echo "Missing built binary: ${BIN_PATH}" >&2
  exit 1
fi

STAGE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/chengliu-tui-stage.XXXXXX")"
trap 'rm -rf "${STAGE_ROOT}"' EXIT

BUNDLE_NAME="Chengliu-TUI-${VERSION}-linux-${ARCH}"
STAGE_DIR="${STAGE_ROOT}/${BUNDLE_NAME}"
mkdir -p "${STAGE_DIR}"
install -m 0755 "${BIN_PATH}" "${STAGE_DIR}/chengliu-tui"

if [ "${BUNDLE_CORE}" -eq 1 ]; then
  MANIFEST_JSON="${ROOT_DIR}/crates/core_dist/core-manifest.json"
  CORE_KEY="linux_${ARCH}"
  read -r CORE_VER CORE_LICENSE CORE_REPO CORE_ARCHIVE CORE_URL CORE_SIZE CORE_SHA < <(
    python3 - "${MANIFEST_JSON}" "${CORE_KEY}" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    m = json.load(f)
e = m[sys.argv[2]]
print(m["version"], m["license"], m["source_repo"], e["zip_name"], e["download_url"], e["zip_size_bytes"], e["zip_sha256"])
PY
  )

  CACHE_DIR="${CARGO_TARGET_DIR}/core-cache"
  mkdir -p "${CACHE_DIR}"
  CACHED_ARCHIVE="${CACHE_DIR}/${CORE_ARCHIVE}"

  need_download=1
  if [ -f "${CACHED_ARCHIVE}" ]; then
    actual_sha="$(sha256sum "${CACHED_ARCHIVE}" | awk '{print $1}')"
    if [ "${actual_sha}" = "${CORE_SHA}" ]; then
      need_download=0
    else
      rm -f "${CACHED_ARCHIVE}"
    fi
  fi

  if [ "${need_download}" -eq 1 ]; then
    echo "==> Downloading official sing-box v${CORE_VER} (${CORE_ARCHIVE})..."
    tmp_part="${CACHED_ARCHIVE}.part"
    rm -f "${tmp_part}"
    curl --proto '=https' --tlsv1.2 -fsSL -o "${tmp_part}" "${CORE_URL}"
    actual_sha="$(sha256sum "${tmp_part}" | awk '{print $1}')"
    if [ "${actual_sha}" != "${CORE_SHA}" ]; then
      rm -f "${tmp_part}"
      echo "Downloaded ${CORE_ARCHIVE} SHA-256 mismatch: expected ${CORE_SHA}, got ${actual_sha}" >&2
      exit 1
    fi
    mv -f "${tmp_part}" "${CACHED_ARCHIVE}"
  fi

  mkdir -p "${STAGE_DIR}/bundled"
  install -m 0644 "${CACHED_ARCHIVE}" "${STAGE_DIR}/bundled/${CORE_ARCHIVE}"

  cat > "${STAGE_DIR}/bundled/THIRD_PARTY_SING_BOX_LICENSE.txt" <<EOF
Third-Party Notice: sing-box

This distribution bundles the unmodified official release archive of sing-box:
- Project: SagerNet/sing-box
- Version: v${CORE_VER} (linux/${ARCH})
- Archive: ${CORE_ARCHIVE}
- Archive SHA-256: ${CORE_SHA}
- License: ${CORE_LICENSE}
- Corresponding Source Code: ${CORE_REPO}/tree/v${CORE_VER}
- Official Release Page: ${CORE_REPO}/releases/tag/v${CORE_VER}

Chengliu invokes sing-box as an independent child process and is not affiliated
with or endorsed by the sing-box authors.
EOF
fi

if [ -f "${SCRIPT_DIR}/chengliu-tui.service" ]; then
  install -m 0644 "${SCRIPT_DIR}/chengliu-tui.service" "${STAGE_DIR}/chengliu-tui.service"
fi

cat > "${STAGE_DIR}/README.txt" <<EOF
澄流 (Chengliu) Linux / WSL2 终端客户端 v${VERSION} (${ARCH})
==========================================================

1. 环境自检（可免 root 执行）：
   ./chengliu-tui doctor

2. 进入全屏交互式 TUI（自动拉起/接入后台守护服务，首次运行默认 TUN 模式，需 root）：
   sudo ./chengliu-tui
   - 按 q / Ctrl+C 仅退出界面，连接继续在后台运行
   - 按 Q（Shift+Q）断开连接并停止后台守护服务

3. 后台连接管理命令：
   sudo ./chengliu-tui connect         # 通过后台服务启动连接
   sudo ./chengliu-tui status          # 查看实时状态（支持 --json）
   sudo ./chengliu-tui disconnect      # 断开连接（保留后台服务）
   sudo ./chengliu-tui stop            # 断开连接并停止后台服务
   sudo ./chengliu-tui core inspect    # 检查内核状态
   sudo ./chengliu-tui core install    # 校验/安装内核
   sudo ./chengliu-tui import --file /path/to/config.json --activate

4. 如需开机自启，可安装附带的 systemd 服务单元：
   sudo cp chengliu-tui.service /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo systemctl enable --now chengliu-tui

5. 如需切换本地代理（LocalProxy）模式：
   sudo ./chengliu-tui --mode local --port 3067
   export http_proxy=http://127.0.0.1:3067
   export https_proxy=http://127.0.0.1:3067
   export all_proxy=socks5h://127.0.0.1:3067
EOF

mkdir -p "${OUTPUT_DIR}"
TARBALL_NAME="${BUNDLE_NAME}.tar.gz"
TARBALL_PATH="${OUTPUT_DIR}/${TARBALL_NAME}"
rm -f "${TARBALL_PATH}"

tar -C "${STAGE_ROOT}" -czf "${TARBALL_PATH}" "${BUNDLE_NAME}"

TARBALL_SHA="$(sha256sum "${TARBALL_PATH}" | awk '{print $1}')"
SUMS_FILE="${OUTPUT_DIR}/SHA256SUMS-linux.txt"
if [ -f "${SUMS_FILE}" ]; then
  grep -E "  Chengliu-TUI-${VERSION}-linux-(amd64|arm64)\.tar\.gz\$" "${SUMS_FILE}" | grep -v "  ${TARBALL_NAME}\$" > "${SUMS_FILE}.tmp" || true
  mv -f "${SUMS_FILE}.tmp" "${SUMS_FILE}"
fi
printf '%s  %s\n' "${TARBALL_SHA}" "${TARBALL_NAME}" >> "${SUMS_FILE}"
sort -k2 "${SUMS_FILE}" -o "${SUMS_FILE}"

echo "==> Built: ${TARBALL_PATH}"
echo "    SHA-256: ${TARBALL_SHA}"
echo "==> Checksums updated: ${SUMS_FILE}"
