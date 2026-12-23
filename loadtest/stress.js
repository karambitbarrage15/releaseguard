import http from 'k6/http';
import { check } from 'k6';

// Stress profile: ramp arrival rate to observe latency percentiles and resource limits
const BASE_URL = __ENV.BASE_URL || 'http://checkout-api.checkout.svc.cluster.local:8000';

export const options = {
  scenarios: {
    ramped_stress: {
      executor: 'ramping-arrival-rate',
      startRate: 15,
      timeUnit: '1s',
      preAllocatedVUs: 20,
      maxVUs: 100,
      stages: [
        { target: 30, duration: '20s' },
        { target: 60, duration: '30s' },
        { target: 100, duration: '30s' },
        { target: 15, duration: '20s' },
      ],
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.02'],
    http_req_duration: ['p(95)<400'],
  },
};

export default function () {
  const res = http.get(`${BASE_URL}/api/orders`);
  check(res, { 'status 200': (r) => r.status === 200 });
}
