// Mixed open-model workload: jobs arrive at a fixed rate regardless of how fast the
// system answers. Each arrival submits a job and polls it until it completes, so
// submits, polls and worker processing overlap. A second scenario samples queue depth.
import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Gauge, Rate, Trend } from 'k6/metrics';

const base = (__ENV.BASE_URL || 'http://127.0.0.1:8080').replace(/\/$/, '');
const rate = Number(__ENV.RATE || 100); // job arrivals per second
const duration = __ENV.DURATION || '60s';
const textRepeat = Number(__ENV.TEXT_REPEAT || 40); // ~1.3 KB bodies at 40
const pollEveryMs = Number(__ENV.POLL_MS || 250);
const timeoutMs = Number(__ENV.JOB_TIMEOUT_MS || 30000);
const headers = { 'Content-Type': 'application/json' };
if (__ENV.API_TOKEN) headers.Authorization = 'Bearer ' + __ENV.API_TOKEN;

const submitMs = new Trend('submit_ms', true);
const pollMs = new Trend('poll_ms', true);
const e2eMs = new Trend('submit_to_completion_ms', true);
const completed = new Counter('completed_jobs');
const failed = new Rate('job_failures');
const depthGauge = new Gauge('queue_depth_sampled');
const oldestGauge = new Gauge('queue_oldest_pending_seconds_sampled');

export const options = {
  scenarios: {
    arrivals: {
      executor: 'constant-arrival-rate', rate, timeUnit: '1s', duration,
      preAllocatedVUs: Number(__ENV.PREALLOC || 200), maxVUs: Number(__ENV.MAX_VUS || 2000),
      exec: 'job', gracefulStop: '45s',
    },
    depth: { executor: 'constant-vus', vus: 1, duration, exec: 'sampleDepth', gracefulStop: '5s' },
  },
  thresholds: { job_failures: ['rate<0.01'], http_req_failed: ['rate<0.01'] },
  summaryTrendStats: ['avg', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

export function job() {
  const start = Date.now();
  const token = 'r' + __VU + 'x' + __ITER + 'x' + start;
  const text = ('queue jobs analysis worker ' + token + ' ').repeat(textRepeat);
  let ok = false;
  try {
    const res = http.post(base + '/jobs', JSON.stringify({ text }), { headers, tags: { name: 'POST /jobs' } });
    submitMs.add(res.timings.duration);
    if (res.status !== 202) return;
    const id = res.json('id');
    while (Date.now() - start < timeoutMs) {
      sleep(pollEveryMs / 1000);
      const poll = http.get(base + '/jobs/' + id, { headers, tags: { name: 'GET /jobs/{id}' } });
      pollMs.add(poll.timings.duration);
      if (poll.status !== 200) return;
      const status = poll.json('status');
      if (status === 'completed') { ok = true; e2eMs.add(Date.now() - start); completed.add(1); return; }
      if (status === 'failed') return;
    }
  } finally {
    failed.add(!ok);
    check(ok, { 'job completed': v => v === true });
  }
}

export function sampleDepth() {
  const res = http.get(base + '/metrics', { tags: { name: 'GET /metrics' } });
  if (res.status === 200) {
    const d = res.body.match(/^queue_depth (\S+)/m);
    const o = res.body.match(/^queue_oldest_pending_age_seconds (\S+)/m);
    if (d) depthGauge.add(Number(d[1]));
    if (o) oldestGauge.add(Number(o[1]));
  }
  sleep(1);
}
