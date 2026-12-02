import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Rate, Trend } from 'k6/metrics';

const base = (__ENV.BASE_URL || 'http://127.0.0.1:8080').replace(/\/$/, '');
const users = Number(__ENV.VUS || 20);
const count = Number(__ENV.JOBS || 200);
const timeout = Number(__ENV.JOB_TIMEOUT_MS || 20000);
const headers = { 'Content-Type': 'application/json' };
if (__ENV.API_TOKEN) headers.Authorization = 'Bearer ' + __ENV.API_TOKEN;
const completions = new Counter('completed_jobs');
const failures = new Rate('lifecycle_failures');
const duration = new Trend('submit_to_completion_ms', true);
export const options = {
  scenarios: { submitters: { executor: 'shared-iterations', vus: users, iterations: count, maxDuration: __ENV.MAX_DURATION || '2m' } },
  thresholds: {
    completed_jobs: ['count==' + count],
    lifecycle_failures: ['rate==0'],
    submit_to_completion_ms: ['p(95)<5000'],
    http_req_failed: ['rate<0.01'],
  },
  summaryTrendStats: ['avg', 'med', 'p(95)', 'p(99)', 'max'],
};
export default function () {
  const start = Date.now();
  const deadline = start + timeout;
  const token = 'request' + __VU + 'x' + __ITER;
  const text = 'queue jobs queue ' + token;
  let ok = false;
  try {
    const response = http.post(base + '/jobs', JSON.stringify({text}), {headers, timeout: Math.max(1, deadline - Date.now())});
    if (response.status !== 202) return;
    const id = response.json('id');
    if (!id) return;
    while (true) {
      const remaining = deadline - Date.now();
      if (remaining <= 0) return;
      const poll = http.get(base + '/jobs/' + id, {headers, timeout: remaining, tags: { name: 'GET /jobs/{id}' }});
      if (Date.now() >= deadline || poll.status !== 200) return;
      const job = poll.json();
      if (job.id !== id) return;
      if (job.status === 'completed') {
        const result = job.result;
        ok = result && result.words === 4 && result.unique_words === 3 &&
          result.characters === text.length && result.top_words.some(w => w.word === token && w.count === 1);
        const observed = Date.now();
        ok = ok && observed < deadline;
        if (ok) {
          completions.add(1);
          duration.add(observed - start);
        }
        return;
      }
      if (job.status !== 'pending' && job.status !== 'running') return;
      sleep(Math.min(0.1, Math.max(0, deadline - Date.now()) / 1000));
    }
  } finally {
    failures.add(!ok);
    check(ok, { 'job completed with correct text analysis': value => value === true });
  }
}
