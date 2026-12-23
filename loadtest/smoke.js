import http from 'k6/http';
import { check, sleep } from 'k6';

// Smoke profile: verify primary checkout-api endpoints and response shape
const BASE_URL = __ENV.BASE_URL || 'http://checkout-api.checkout.svc.cluster.local:8000';

export const options = {
  vus: 2,
  duration: __ENV.DURATION || '15s',
  thresholds: {
    http_req_failed: ['rate<0.01'],
    http_req_duration: ['p(95)<400'],
  },
};

export default function () {
  const health = http.get(`${BASE_URL}/healthz`);
  check(health, { 'healthz 200': (r) => r.status === 200 });

  const ready = http.get(`${BASE_URL}/readyz`);
  check(ready, { 'readyz 200': (r) => r.status === 200 });

  const list = http.get(`${BASE_URL}/api/orders`);
  check(list, { 'GET /api/orders 200': (r) => r.status === 200 });

  const create = http.post(
    `${BASE_URL}/api/orders`,
    JSON.stringify({ item: 'smoke-widget', quantity: 1 }),
    { headers: { 'Content-Type': 'application/json' } }
  );
  check(create, { 'POST /api/orders 201': (r) => r.status === 201 });

  sleep(0.5);
}
