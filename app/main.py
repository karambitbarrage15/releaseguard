"""checkout-api: Instrumented FastAPI microservice for ReleaseGuard progressive delivery."""

from __future__ import annotations

import asyncio
import logging
import os
import random
import time
import uuid
from contextlib import asynccontextmanager
from dataclasses import dataclass

from fastapi import FastAPI, HTTPException, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from pydantic import BaseModel, Field

logger = logging.getLogger("checkout_api")
logging.basicConfig(
    level=os.getenv("LOG_LEVEL", "INFO").upper(),
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)

# Prometheus metrics — exported ONLY for business API routes so health probes
# and /metrics scrapes never inflate canary request counts or dilute error rates.
HTTP_REQUESTS_TOTAL = Counter(
    "http_requests_total",
    "Total HTTP requests handled by checkout-api API routes.",
    ["method", "handler", "status", "version"],
)
HTTP_REQUEST_DURATION_SECONDS = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds for checkout-api API routes.",
    ["method", "handler", "version"],
    buckets=(0.01, 0.025, 0.05, 0.1, 0.2, 0.4, 0.75, 1.5, 3.0),
)

EXCLUDED_METRIC_PATHS = frozenset({"/healthz", "/readyz", "/metrics"})


@dataclass(frozen=True)
class RuntimeConfig:
    """Validated runtime settings with production-safe fault-injection guard."""

    app_version: str
    allow_fault_injection: bool
    error_rate: float
    latency_ms: int
    fault_config_ignored: bool


def load_config() -> RuntimeConfig:
    """Load runtime config from environment variables safely."""
    app_version = os.getenv("APP_VERSION", "1.0.0").strip() or "1.0.0"
    allow_fault = os.getenv("ALLOW_FAULT_INJECTION", "false").strip().lower() == "true"

    raw_error_rate = float(os.getenv("ERROR_RATE", "0.0"))
    raw_latency_ms = int(os.getenv("LATENCY_MS", "0"))

    if not 0.0 <= raw_error_rate <= 1.0:
        raise ValueError("ERROR_RATE must be between 0.0 and 1.0")
    if raw_latency_ms < 0:
        raise ValueError("LATENCY_MS must be >= 0")

    fault_requested = raw_error_rate > 0.0 or raw_latency_ms > 0
    if allow_fault:
        return RuntimeConfig(
            app_version=app_version,
            allow_fault_injection=True,
            error_rate=raw_error_rate,
            latency_ms=raw_latency_ms,
            fault_config_ignored=False,
        )

    # Safety guard: production/default environments MUST ignore fault injection flags.
    return RuntimeConfig(
        app_version=app_version,
        allow_fault_injection=False,
        error_rate=0.0,
        latency_ms=0,
        fault_config_ignored=fault_requested,
    )


class OrderRequest(BaseModel):
    item: str = Field(default="keyboard", min_length=1, max_length=64)
    quantity: int = Field(default=1, ge=1, le=100)


@asynccontextmanager
async def lifespan(application: FastAPI):
    cfg = load_config()
    application.state.config = cfg
    if cfg.fault_config_ignored:
        logger.warning(
            "Fault injection env vars were provided while ALLOW_FAULT_INJECTION=false; "
            "ERROR_RATE and LATENCY_MS are forcibly ignored."
        )
    logger.info(
        "checkout-api starting version=%s allow_fault_injection=%s error_rate=%s latency_ms=%s",
        cfg.app_version,
        cfg.allow_fault_injection,
        cfg.error_rate,
        cfg.latency_ms,
    )
    yield


app = FastAPI(title="checkout-api", version="1.0.0", lifespan=lifespan)


def _get_config(request: Request) -> RuntimeConfig:
    cfg = getattr(request.app.state, "config", None)
    if cfg is None:
        cfg = load_config()
        request.app.state.config = cfg
    return cfg


@app.middleware("http")
async def instrument_requests(request: Request, call_next):
    path = request.url.path
    if path in EXCLUDED_METRIC_PATHS:
        return await call_next(request)

    cfg = _get_config(request)
    start = time.perf_counter()
    status_code = 500
    try:
        response = await call_next(request)
        status_code = response.status_code
        return response
    finally:
        elapsed = time.perf_counter() - start
        HTTP_REQUESTS_TOTAL.labels(
            method=request.method,
            handler=path,
            status=str(status_code),
            version=cfg.app_version,
        ).inc()
        HTTP_REQUEST_DURATION_SECONDS.labels(
            method=request.method,
            handler=path,
            version=cfg.app_version,
        ).observe(elapsed)


async def _maybe_inject_fault(cfg: RuntimeConfig) -> None:
    if not cfg.allow_fault_injection:
        return
    if cfg.latency_ms > 0:
        await asyncio.sleep(cfg.latency_ms / 1000.0)
    if cfg.error_rate > 0.0 and random.random() < cfg.error_rate:
        raise HTTPException(
            status_code=500,
            detail=f"Injected fault from checkout-api {cfg.app_version}",
        )


@app.get("/healthz")
async def healthz() -> dict[str, str]:
    return {"status": "alive"}


@app.get("/readyz")
async def readyz(request: Request) -> dict[str, str]:
    cfg = _get_config(request)
    return {"status": "ready", "version": cfg.app_version}


@app.get("/metrics")
async def metrics() -> Response:
    return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/api/orders")
async def list_orders(request: Request) -> dict[str, object]:
    cfg = _get_config(request)
    await _maybe_inject_fault(cfg)
    return {
        "version": cfg.app_version,
        "orders": [
            {
                "order_id": "ord-1001",
                "item": "mechanical-keyboard",
                "quantity": 1,
                "status": "paid",
            },
            {"order_id": "ord-1002", "item": "usb-c-hub", "quantity": 2, "status": "shipped"},
        ],
    }


@app.post("/api/orders", status_code=201)
async def create_order(order: OrderRequest, request: Request) -> dict[str, object]:
    cfg = _get_config(request)
    await _maybe_inject_fault(cfg)
    return {
        "order_id": f"ord-{uuid.uuid4().hex[:8]}",
        "item": order.item,
        "quantity": order.quantity,
        "status": "accepted",
        "version": cfg.app_version,
    }
