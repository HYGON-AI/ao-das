#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/build-hcu-wheel.sh"

install_aicc() (
  : "${RESOURCE_SERVER_URL:?RESOURCE_SERVER_URL repository variable is required}"
  local installer
  installer="$(mktemp)"
  trap 'rm -f -- "${installer}"' EXIT
  wget --quiet --tries=3 --timeout=120 \
    --output-document="${installer}" -- \
    "${RESOURCE_SERVER_URL%/}/ai_cc/Nightly/hcu_llvm_installer.sh"
  local aicc_major=2.0.0
  if [[ "${DTK_VERSION}" == 2604 ]]; then
    aicc_major=1.0.0
  fi
  bash "${installer}" --major "${aicc_major}" --dtk-dir /opt/dtk
  test -x /opt/dtk/bin/aicc
)

install_aicc
: "${LOCAL_RUN_ROOT:?LOCAL_RUN_ROOT is required}"
dependency_dir="${LOCAL_RUN_ROOT}/hcu-deps"
pip_download_hcu "${dependency_dir}" "torch==${TORCH_VERSION}"
pip_install "${dependency_dir}"/*.whl openai==2.25.0 \
  transformers==5.20.2 safetensors==0.8.0 \
  pytest expecttest parameterized fire tabulate Pillow
selected_wheels="$(python - <<'PY'
from html.parser import HTMLParser
from urllib.parse import unquote, urljoin, urlsplit
from urllib.request import urlopen
import os
import re
import sys


class Links(HTMLParser):
    def __init__(self):
        super().__init__()
        self.hrefs = []

    def handle_starttag(self, tag, attrs):
        if tag == "a":
            self.hrefs.append(dict(attrs).get("href", ""))


dtk = os.environ["DTK_VERSION"]
torch = os.environ["TORCH_VERSION"].replace(".", "")
py = f"cp{sys.version_info.major}{sys.version_info.minor}"
for package in ("aiter", "torchvision", "lightop", "triton"):
    index = f"{os.environ['PYPI_URL'].rstrip('/')}/{os.environ['PIP_INDEX_PATH']}/+simple/{package}/"
    links = Links()
    with urlopen(index, timeout=60) as response:
        links.feed(response.read().decode())
    candidates = []
    for href in links.hrefs:
        filename = unquote(urlsplit(href).path.rsplit("/", 1)[-1])
        build = re.search(r"\.(\d{10})\.", filename)
        if (f"+dtk{dtk}.torch{torch}." in filename
                and (f"-{py}-{py}-" in filename or "-py3-none-" in filename)
                and build):
            candidates.append((build.group(1), urljoin(index, href)))
    if not candidates:
        raise SystemExit(f"No {package} wheel for DTK {dtk}, Torch {torch}, Python {py}")
    print(max(candidates)[1])
PY
)"
mapfile -t internal_wheels <<< "${selected_wheels}"
pip_internal install --no-deps "${internal_wheels[@]}"
python - <<'PY'
from importlib.metadata import version
import os

tag = f"dtk{os.environ['DTK_VERSION']}.torch{os.environ['TORCH_VERSION'].replace('.', '')}."
for package in ("aiter", "torchvision", "lightop", "triton"):
    installed = version(package)
    if tag not in installed:
        raise SystemExit(f"{package} {installed} does not match {tag}")
PY
if [[ "${DTK_VERSION}" == 2604 ]]; then
  prepare_hcu
fi
python -m pip install --no-deps --force-reinstall \
  "${LOCAL_RUN_ROOT}"/dist/*.whl

source /opt/dtk/env.sh
mv torchao/__init__.py torchao/__init__.py.bak
trap 'mv torchao/__init__.py.bak torchao/__init__.py' EXIT

mkdir -p reports
python -m pytest -vs -p no:cacheprovider -o junit_family=xunit1 \
  --junitxml="reports/junit-dtk${DTK_VERSION}.xml" test \
  --deselect=test/quantization/pt2e/test_x86inductor_quantizer.py::TestQuantizePT2EX86Inductor::test_linear_reused_with_fusable_post_op
