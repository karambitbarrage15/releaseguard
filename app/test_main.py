"""Unit tests for checkout-api including production fault-injection guard."""

from __future__ import annotations

import time

from fastapi.testclient import TestClient

from main import app, load_config


def _fresh_client() -> TestClient:
    app.state.config = None
    return TestClient(app)


def test_health_and_readiness(monkeypatch) -> None:
    monkeypatch.setenv("APP_VERSION", "1.0.0")
    monkeypatch.delenv("ALLOW_FAULT_INJECTION", raising=False)
    monkeypatch.delenv("ERROR_RATE", raising=False)
    monkeypatch.delenv("LATENCY_MS", raising=False)

    with _fresh_client() as client:
        assert client.get("/healthz").json() == {"status": "alive"}
        ready = client.get("/readyz")
        assert ready.status_code == 200
        assert ready.json() == {"status": "ready", "version": "1.0.0"}


def test_orders_and_metrics_exposition(monkeypatch) -> None:
    monkeypatch.setenv("APP_VERSION", "1.2.3")
    monkeypatch.setenv("ALLOW_FAULT_INJECTION", "false")
    monkeypatch.setenv("ERROR_RATE", "0.0")
    monkeypatch.setenv("LATENCY_MS", "0")

    with _fresh_client() as client:
        get_resp = client.get("/api/orders")
        assert get_resp.status_code == 200
        assert get_resp.json()["version"] == "1.2.3"

        post_resp = client.post("/api/orders", json={"item": "laptop-stand", "quantity": 2})
        assert post_resp.status_code == 201
        body = post_resp.json()
        assert body["status"] == "accepted"
        assert body["version"] == "1.2.3"

        metrics_resp = client.get("/metrics")
        assert metrics_resp.status_code == 200
        text = metrics_resp.text
        assert 'http_requests_total{' in text
        assert 'version="1.2.3"' in text
        assert 'http_request_duration_seconds_bucket{' in text
        # Health probes and /metrics must NOT pollute business route metrics
        assert 'handler="/healthz"' not in text
        assert 'handler="/readyz"' not in text
        assert 'handler="/metrics"' not in text


def test_prod_guard_blocks_fault_injection_by_default(monkeypatch) -> None:
    monkeypatch.setenv("APP_VERSION", "2.0.0-prod")
    monkeypatch.delenv("ALLOW_FAULT_INJECTION", raising=False)
    monkeypatch.setenv("ERROR_RATE", "1.0")
    monkeypatch.setenv("LATENCY_MS", "500")

    cfg = load_config()
    assert cfg.allow_fault_injection is False
    assert cfg.error_rate == 0.0
    assert cfg.latency_ms == 0
    assert cfg.fault_config_ignored is True

    with _fresh_client() as client:
        start = time.perf_counter()
        resp = client.get("/api/orders")
        elapsed = time.perf_counter() - start
        assert resp.status_code == 200
        assert elapsed < 0.3


def test_prod_guard_blocks_fault_injection_when_explicitly_false(monkeypatch) -> None:
    monkeypatch.setenv("APP_VERSION", "2.0.0-prod")
    monkeypatch.setenv("ALLOW_FAULT_INJECTION", "false")
    monkeypatch.setenv("ERROR_RATE", "1.0")
    monkeypatch.setenv("LATENCY_MS", "500")

    with _fresh_client() as client:
        resp = client.post("/api/orders", json={"item": "mouse", "quantity": 1})
        assert resp.status_code == 201


def test_fault_injection_works_only_when_allowed(monkeypatch) -> None:
    monkeypatch.setenv("APP_VERSION", "2.1.0-err")
    monkeypatch.setenv("ALLOW_FAULT_INJECTION", "true")
    monkeypatch.setenv("ERROR_RATE", "1.0")
    monkeypatch.setenv("LATENCY_MS", "50")

    with _fresh_client() as client:
        start = time.perf_counter()
        resp = client.get("/api/orders")
        elapsed = time.perf_counter() - start
        assert resp.status_code == 500
        assert elapsed >= 0.045

        metrics_text = client.get("/metrics").text
        assert 'status="500"' in metrics_text
        assert 'version="2.1.0-err"' in metrics_text
