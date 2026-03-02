# pack_venv

Bundle shared-library dependencies into a Python venv so it can be copied to minimal Docker images without missing `.so` errors.

Single static binary with [patchelf](https://github.com/NixOS/patchelf) linked in. No dependencies besides `ldd`.

## Usage

```dockerfile
FROM python:3.13-slim AS builder

RUN python -m venv /app/.venv
COPY requirements.txt .
RUN /app/.venv/bin/pip install -r requirements.txt

# Bundle system .so files into the venv
COPY --from=ghcr.io/hyzyla/pack_venv:latest /pack_venv /usr/bin/pack_venv
RUN pack_venv /app/.venv

# --- Runtime: no system libs needed ---
FROM gcr.io/distroless/base-debian12
COPY --from=builder /app/.venv /app/.venv
COPY . /app
CMD ["/app/.venv/bin/python", "-m", "myapp"]
```

## How it works

1. Finds all `.so` files in the venv
2. Runs `ldd` to discover external shared-library dependencies
3. Copies them into `<venv>/bundled/`, preserving filesystem layout
4. Patches ELF `RPATH` with `$ORIGIN`-relative paths so libraries are found at runtime

Core system libraries (`libc`, `libm`, `libpthread`, `ld-linux`, etc.) are excluded.

## License

GPL-3.0 (see [LICENSE](LICENSE)).
