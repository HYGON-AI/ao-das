#!/usr/bin/env bash
set -euo pipefail

dtk_version_value="${DTK_VERSION:-}"
if [[ -z "${dtk_version_value}" ]]; then
  dtk_version_value="$(tr -d '.[:space:]' < /opt/dtk/.info/rocm_version)"
fi
case "${dtk_version_value}" in
  *2604*) DTK_VERSION=2604 ;;
  *2610*) DTK_VERSION=2610 ;;
  *2704*) DTK_VERSION=2704 ;;
  *) echo "Unsupported DTK version: ${dtk_version_value}" >&2; exit 1 ;;
esac
if [[ -z "${PIP_INDEX_PATH:-}" ]]; then
  case "${DTK_VERSION}" in
    2604) PIP_INDEX_PATH=nightly/dtk2604 ;;
    2610) PIP_INDEX_PATH=nightly/dtk2610 ;;
    2704) PIP_INDEX_PATH=nightly/dtk2704 ;;
    *) echo "Unsupported DTK version: ${DTK_VERSION}" >&2; exit 1 ;;
  esac
fi
export DTK_VERSION PIP_INDEX_PATH

pip_install() {
  : "${PYPI_URL:?PYPI_URL repository variable is required}"
  local host="${PYPI_URL#*://}"
  host="${host%%/*}"
  host="${host%%:*}"
  python -m pip install \
    --index-url "${PYPI_URL%/}/open/pypi/+simple/" \
    --trusted-host "${host}" "$@"
}

pip_internal() {
  local pip_command="$1"
  shift
  : "${PYPI_URL:?PYPI_URL repository variable is required}"
  : "${PIP_INDEX_PATH:?PIP_INDEX_PATH is required}"
  local host="${PYPI_URL#*://}"
  host="${host%%/*}"
  host="${host%%:*}"
  python -m pip "${pip_command}" \
    --index-url "${PYPI_URL%/}/${PIP_INDEX_PATH}/+simple/" \
    --trusted-host "${host}" "$@"
}

pip_download_hcu() {
  local wheel_dir="$1"
  shift
  mkdir -p "${wheel_dir}"
  pip_internal download --no-deps --only-binary=:all: \
    --dest "${wheel_dir}" "$@"
}

prepare_hcu() {
  local work_dir hipblaslt_dir hipblaslt_lib
  work_dir="$(mktemp -d)"
  curl -fL -C - -o "${work_dir}/hipblastLlib.tar.gz" \
    "https://ksefile.hpccube.com:65241/efile/s/d/c2NubXFneDI4ZQ==/06d7d4df13daa892"
  tar -xzf "${work_dir}/hipblastLlib.tar.gz" -C "${work_dir}"
  hipblaslt_dir="$(find "${work_dir}" -type d -name hipblaslt -print -quit)"
  hipblaslt_lib="$(find "${work_dir}" -name libhipblaslt.so.0.10 -print -quit)"
  rm -rf /opt/dtk/lib/hipblaslt
  rm -f /opt/dtk/lib/libhipblaslt.so.0.10
  cp -a "${hipblaslt_dir}" /opt/dtk/lib/hipblaslt
  cp -a "${hipblaslt_lib}" /opt/dtk/lib/libhipblaslt.so.0.10
}

build_hcu_wheel() {
  : "${LOCAL_RUN_ROOT:?LOCAL_RUN_ROOT is required}"
  local dependency_dir="${LOCAL_RUN_ROOT}/hcu-deps"
  pip_download_hcu "${dependency_dir}" "torch==${TORCH_VERSION}"
  pip_install "${dependency_dir}"/*.whl setuptools wheel
  if [[ "${DTK_VERSION}" == 2604 ]]; then
    prepare_hcu
  fi
  source /opt/dtk/env.sh
  local raw_wheel_dir="${LOCAL_RUN_ROOT}/raw-dist"
  local wheel_dir="${LOCAL_RUN_ROOT}/dist"
  mkdir -p "${raw_wheel_dir}" "${wheel_dir}"
  python setup.py bdist_wheel --dist-dir "${raw_wheel_dir}"
  build_manylinux_wheel "${raw_wheel_dir}" "${wheel_dir}"
}

build_manylinux_wheel() {
  local raw_wheel_dir="$1"
  local wheel_dir="$2"
  local glibc_version platform
  local -a wheels excludes auditwheel_excludes

  pip_install auditwheel patchelf

  shopt -s nullglob
  wheels=("${raw_wheel_dir}"/*-linux_x86_64.whl)
  shopt -u nullglob
  (( ${#wheels[@]} == 1 )) || {
    echo "Expected one Linux wheel in ${raw_wheel_dir}, found ${#wheels[@]}" >&2
    exit 1
  }

  glibc_version="$(getconf GNU_LIBC_VERSION 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' || true)"
  [[ -n "${glibc_version}" ]] || {
    echo "Unable to determine the glibc version for the manylinux tag" >&2
    exit 1
  }
  platform="manylinux_${glibc_version/./_}_x86_64"

  # torchao._C is loaded into a DTK-enabled PyTorch process.  Do not bundle
  # DTK or PyTorch runtime libraries: they must match the installed torch/DTK.
  excludes=(
    'libgalaxyhip.so*' 'libMIOpen.so*' 'librccl.so*'
    'libhipblas.so*' 'libhipblaslt.so*' 'libhipfft.so*' 'libhiprand.so*'
    'libhiprtc.so*' 'libhipsolver.so*' 'libhipsparse.so*' 'libhipnn.so*'
    'librocblas.so*' 'librocsolver.so*' 'librocfft.so*' 'librocrand.so*'
    'librocsparse.so*' 'librocm_smi64.so*' 'librocfft-device-*.so*'
    'libhsa-runtime64.so*' 'libamdhip64.so*' 'libamd_comgr.so*' 'libhsakmt.so*'
    'libc10.so*' 'libc10_hip.so*' 'libtorch_cpu.so*' 'libtorch_hip.so*'
    'libtorch_python.so*' 'libtorch.so*'
  )
  for library in "${excludes[@]}"; do
    auditwheel_excludes+=(--exclude "${library}")
  done

  echo "========== Inspecting ${wheels[0]} for ${platform} =========="
  auditwheel show "${wheels[0]}"
  echo "========== Generating manylinux wheel (${platform}) =========="
  auditwheel repair --plat "${platform}" \
    "${auditwheel_excludes[@]}" \
    --wheel-dir "${wheel_dir}" \
    "${wheels[0]}"

  shopt -s nullglob
  wheels=("${wheel_dir}"/*manylinux*.whl)
  shopt -u nullglob
  (( ${#wheels[@]} == 1 )) || {
    echo "Expected one repaired manylinux wheel in ${wheel_dir}, found ${#wheels[@]}" >&2
    exit 1
  }
  echo "Generated manylinux wheel: ${wheels[0]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  build_hcu_wheel
fi
