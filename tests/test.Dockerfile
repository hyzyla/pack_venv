ARG BASE_IMAGE=python:3.12-slim
FROM ${BASE_IMAGE}

COPY --from=pack_venv /usr/bin/pack_venv /usr/bin/pack_venv

ARG PIP_INSTALL="numpy"
ARG TEST_IMPORT="import numpy; print('ok')"

# Handle both debian-based and alpine-based images
RUN if command -v apk >/dev/null 2>&1; then \
        apk add --no-cache python3 py3-pip; \
    fi

# Ubuntu doesn't have pip by default
RUN if ! command -v pip3 >/dev/null 2>&1 && ! command -v pip >/dev/null 2>&1; then \
        apt-get update && apt-get install -y --no-install-recommends python3-venv python3-pip && rm -rf /var/lib/apt/lists/*; \
    fi

RUN python3 -m venv /app/.venv \
    && /app/.venv/bin/pip install --no-cache-dir ${PIP_INSTALL}

RUN pack_venv /app/.venv

RUN /app/.venv/bin/python -c "${TEST_IMPORT}"
