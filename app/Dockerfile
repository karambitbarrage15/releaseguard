# Multi-stage, version- and digest-pinned, non-root FastAPI image.
ARG PYTHON_IMAGE=python:3.12-slim@sha256:d348349087e79cfc52b4a3eda389c62ff9cee8f71f01cafb9e0f4e3e7eb70c14

FROM ${PYTHON_IMAGE} AS builder
WORKDIR /build
ENV PIP_NO_CACHE_DIR=1 \
    PYTHONDONTWRITEBYTECODE=1

COPY requirements.txt .
RUN python -m venv /opt/venv \
    && /opt/venv/bin/pip install --upgrade pip \
    && /opt/venv/bin/pip install -r requirements.txt

FROM ${PYTHON_IMAGE} AS runtime
ENV PATH="/opt/venv/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    APP_VERSION=1.0.0 \
    ALLOW_FAULT_INJECTION=false

RUN groupadd --gid 10001 appuser \
    && useradd --uid 10001 --gid 10001 --shell /usr/sbin/nologin --no-create-home appuser

WORKDIR /app
COPY --from=builder --chown=10001:10001 /opt/venv /opt/venv
# Remove package managers & bundled SBOM metadata from the runtime stage to shrink attack surface
# and eliminate unused build-tool CVEs (e.g., pip's vendored setuptools CVE-2025-47273).
RUN rm -rf /opt/venv/lib/python3.12/site-packages/pip* /opt/venv/bin/pip* \
           /usr/local/lib/python3.12/site-packages/pip* /usr/local/bin/pip* \
           /usr/local/lib/python3.12/ensurepip
COPY --chown=10001:10001 main.py .

USER 10001:10001
EXPOSE 8000

HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/healthz', timeout=2)"]

CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
