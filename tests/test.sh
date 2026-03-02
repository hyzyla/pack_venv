#!/bin/sh
set -e

ARCH=$(uname -m)
case "$ARCH" in arm64) ARCH=aarch64 ;; esac

# Build the tool locally
echo "=== Building pack_venv ==="
if ! command -v zig >/dev/null 2>&1; then
    echo "zig not found, building via Docker..."
    docker build -t pack_venv-builder -f - . <<'BUILDER'
FROM alpine:3.21
ARG ZIG_VERSION=0.14.0
RUN apk add --no-cache curl tar xz \
    && ARCH=$(uname -m) \
    && curl -sL "https://ziglang.org/download/${ZIG_VERSION}/zig-linux-${ARCH}-${ZIG_VERSION}.tar.xz" \
       | tar xJ -C /opt \
    && mv /opt/zig-linux-*-${ZIG_VERSION} /opt/zig
ENV PATH="/opt/zig:$PATH"
WORKDIR /src
COPY . .
RUN ARCH=$(uname -m) && zig build --prefix .zig-out -Doptimize=ReleaseSafe -Dtarget="${ARCH}-linux-musl"
BUILDER
    CONTAINER=$(docker create pack_venv-builder true)
    docker cp "$CONTAINER:/src/.zig-out/bin/pack_venv" /tmp/pack_venv-test-bin
    docker rm "$CONTAINER" >/dev/null
    docker rmi pack_venv-builder >/dev/null 2>&1 || true
else
    echo "Using local zig..."
    zig build --prefix .zig-out -Doptimize=ReleaseSafe -Dtarget="${ARCH}-linux-musl"
    cp .zig-out/bin/pack_venv /tmp/pack_venv-test-bin
fi

# Build scratch image with the binary
mkdir -p /tmp/pack_venv-ctx
cp /tmp/pack_venv-test-bin /tmp/pack_venv-ctx/pack_venv
chmod +x /tmp/pack_venv-ctx/pack_venv
docker build -t pack_venv -f - /tmp/pack_venv-ctx <<'EOF'
FROM scratch
COPY pack_venv /usr/bin/pack_venv
EOF
rm -rf /tmp/pack_venv-ctx /tmp/pack_venv-test-bin

PASS=0
FAIL=0
ERRORS=""

run_test() {
    name="$1"
    base_image="$2"
    pip_install="$3"
    test_import="$4"

    echo ""
    echo "=== TEST: $name ==="
    if docker build --build-arg BASE_IMAGE="$base_image" \
                    --build-arg PIP_INSTALL="$pip_install" \
                    --build-arg TEST_IMPORT="$test_import" \
                    -t "pack_venv-test-$$" \
                    -f tests/test.Dockerfile . 2>&1 | tail -5; then
        echo "PASS: $name"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $name"
        FAIL=$((FAIL + 1))
        ERRORS="$ERRORS\n  - $name"
    fi
    docker rmi "pack_venv-test-$$" 2>/dev/null || true
}

# glibc tests
run_test "Debian 12 + numpy" \
    "python:3.12-slim-bookworm" \
    "numpy==2.2.3" \
    "import numpy; print('numpy', numpy.__version__)"

run_test "Debian 12 + lxml" \
    "python:3.12-slim-bookworm" \
    "lxml==5.3.1" \
    "from lxml import etree; print('lxml', etree.LXML_VERSION)"

run_test "Debian 12 + Pillow" \
    "python:3.12-slim-bookworm" \
    "Pillow==11.1.0" \
    "from PIL import Image; print('Pillow', Image.__version__)"

run_test "Ubuntu 24.04 + numpy" \
    "ubuntu:24.04" \
    "numpy==2.2.3" \
    "import numpy; print('numpy', numpy.__version__)"

run_test "Python 3.11 + numpy" \
    "python:3.11-slim-bookworm" \
    "numpy==2.2.3" \
    "import numpy; print('numpy', numpy.__version__)"

run_test "Python 3.13 + numpy" \
    "python:3.13-slim-bookworm" \
    "numpy==2.2.3" \
    "import numpy; print('numpy', numpy.__version__)"

# musl tests
run_test "Alpine 3.21 (musl) + numpy" \
    "python:3.12-alpine3.21" \
    "numpy==2.2.3" \
    "import numpy; print('numpy', numpy.__version__)"

run_test "Alpine 3.20 (musl) + lxml" \
    "python:3.12-alpine3.20" \
    "lxml==5.3.1" \
    "from lxml import etree; print('lxml', etree.LXML_VERSION)"

run_test "Alpine 3.21 (musl) + Pillow" \
    "python:3.12-alpine3.21" \
    "Pillow==11.1.0" \
    "from PIL import Image; print('Pillow', Image.__version__)"

# cleanup
docker rmi pack_venv 2>/dev/null || true

echo ""
echo "=============================="
echo "Results: $PASS passed, $FAIL failed"
if [ "$FAIL" -gt 0 ]; then
    echo "Failed tests:$ERRORS"
    exit 1
fi
