import http from 'k6/http';
import { check, fail, sleep } from 'k6';
import { Rate, Trend } from 'k6/metrics';

const root = (__ENV.BASE_URL || 'http://127.0.0.1:8080').replace(/\/$/, '');
const users = Number(__ENV.VUS || 500);
const polls = new Trend('result_poll_ms', true);
const errors = new Rate('result_poll_errors');
export const options = {
  scenarios: { readers: { executor: 'constant-vus', vus: users, duration: __ENV.DURATION || '30s', gracefulStop: '15s' } },
  thresholds: { result_poll_errors: ['rate<0.01'], result_poll_ms: ['p(95)<1000'] },
  summaryTrendStats: ['avg', 'med', 'p(95)', 'p(99)', 'max'],
};
const auth = __ENV.API_TOKEN ? { Authorization: 'Bearer ' + __ENV.API_TOKEN } : {};
export function setup() {
  const ids = [];
  for (let i = 0; i < 16; i++) {
    const res = http.post(root + '/jobs', JSON.stringify({text: 'Queue reliability and delivery. '.repeat(30) + i}), {
      headers: { ...auth, 'Content-Type': 'application/json' }, tags: { name: 'seed' },
    });
    if (res.status !== 202) fail('Seed job creation returned ' + res.status);
    ids.push(res.json('id'));
  }
  const deadline = Date.now() + 45000;
  for (const id of ids) {
    while (true) {
      const res = http.get(root + '/jobs/' + id, {headers: auth, tags: {name: 'warmup'}});
      if (res.status === 200 && res.json('status') === 'completed') break;
      if (Date.now() >= deadline) fail('Jobs did not complete before warmup deadline');
      sleep(0.1);
    }
  }
  return ids;
}
export default function (ids) {
  const id = ids[(__VU + __ITER) % ids.length];
  const res = http.get(root + '/jobs/' + id, {headers: auth, tags: {name: 'read completed result'}});
  const ok = check(res, { 'read expected completed job': r =>
    r.status === 200 && r.json('id') === id && r.json('status') === 'completed' && r.json('result') !== null });
  errors.add(!ok);
  polls.add(res.timings.duration);
  sleep(0.25);
}
