import http from 'k6/http';
import { check } from 'k6';

// Steady profile: continuous traffic routed through the PRIMARY checkout-api Service
// so Argo Rollouts receives meaningful canary-isolated Prometheus samples at every gate.
const BASE_URL = __ENV.BASE_URL || 'http://checkout-api.checkout.svc.cluster.local:8000';
const RPS = Number(__ENV.RPS || 15);
const DURATION = __ENV.DURATION || '3m';

export const options = {
  // Disable HTTP keep-alive reuse so kube-proxy distributes requests across both
  // stable and newly scaled canary pods behind the ClusterIP Service.
  noConnectionReuse: true,
  scenarios: {
    steady_orders: {
      executor: 'constant-arrival-rate',
      rate: RPS,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: 10,
      maxVUs: 40,
    },
  },
  thresholds: {
    http_req_duration: ['p(95)<500'],
  },
};

export default function () {
  const res =
    Math.random() < 0.7
      ? http.get(`${BASE_URL}/api/orders`, { tags: { endpoint: 'list_orders' } })
      : http.post(
          `${BASE_URL}/api/orders`,
          JSON.stringify({ item: 'mechanical-keyboard', quantity: 1 }),
          { headers: { 'Content-Type': 'application/json' }, tags: { endpoint: 'create_order' } }
        );

  check(res, {
    'status is 2xx': (r) => r.status >= 200 && r.status < 300,
  });
}
