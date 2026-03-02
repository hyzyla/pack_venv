# pack_venv

Bundle external shared-library dependencies into a Python venv so it becomes fully self-contained and can be copied between Docker stages or machines.

## Problem

Python packages with C extensions (lxml, Pillow, psycopg2, etc.) link against system shared libraries (`libxml2.so`, `libz.so`, `libjpeg.so`, ...). When you copy a `.venv` to a distroless or minimal runtime image, those system libraries are missing and imports fail with `ImportError: libxml2.so.2: cannot open shared object file`.

## Solution

`pack_venv` is a single static binary that copies the required system libraries into the venv and patches the ELF binaries' RPATH so they find them at runtime — no `LD_LIBRARY_PATH` hacks needed.

[patchelf](https://github.com/NixOS/patchelf) is statically linked into the binary — no external dependencies besides `ldd` (always present on Linux).

**Before:**
```
.venv/lib/python3.13/site-packages/
  lxml/etree.cpython-313.so  → depends on /usr/lib/libxml2.so.2  (system)
  PIL/_imaging.cpython-313.so → depends on /usr/lib/libz.so.1     (system)
```

**After:**
```
.venv/
  bundled/usr/lib/
    libxml2.so.2     ← copied from system
    libz.so.1        ← copied from system
  lib/python3.13/site-packages/
    lxml/etree.cpython-313.so  → RPATH patched to $ORIGIN/../../../../bundled/usr/lib/
    PIL/_imaging.cpython-313.so → RPATH patched to $ORIGIN/../../../../bundled/usr/lib/
```

## Usage with Docker

The image is available on GHCR and contains a single static binary at `/pack_venv`:

```dockerfile
FROM ghcr.io/vchasno/pack_venv:latest AS pack_venv

FROM python:3.13-slim AS builder

COPY --from=pack_venv /pack_venv /usr/bin/pack_venv

# Install system build dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    libxml2-dev libxslt1-dev gcc

# Create and populate the venv
RUN python -m venv /app/.venv
COPY requirements.txt .
RUN /app/.venv/bin/pip install -r requirements.txt

# Bundle shared libraries into the venv
RUN pack_venv /app/.venv

# --- Runtime stage: no system libs needed ---
FROM gcr.io/distroless/base-debian12

COPY --from=builder /app/.venv /app/.venv
COPY . /app
CMD ["/app/.venv/bin/python", "-m", "myapp"]
```

## How it works

1. Scans the venv for all `.so` files
2. Runs `ldd` on each to discover external shared-library dependencies
3. Copies those libraries into `<venv>/bundled/`, preserving the original filesystem layout
4. Recursively processes transitive dependencies
5. Uses patchelf (statically linked) to set `DT_RPATH` with `$ORIGIN`-relative paths

Core system libraries (`libc`, `libm`, `libpthread`, `ld-linux`, etc.) are excluded — they must always come from the OS.

## Building the image locally

```bash
docker build -t pack_venv .
```

## License

GPL-3.0 (see [LICENSE](LICENSE)).
