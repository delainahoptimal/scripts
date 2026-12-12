import http from "k6/http";
import { check, sleep } from "k6";

const baseUrl = (__ENV.BASE_URL ?? "").replace(/\/+$/, "");
const testEmail = __ENV.TEST_EMAIL ?? "";
const testPassword = __ENV.TEST_PASSWORD ?? "";
const targetEnvironment = (__ENV.TARGET_ENV ?? "").toLowerCase();
const endpointName = __ENV.ENDPOINT ?? "farmer-dashboard";
const maxVus = Number(__ENV.MAX_VUS ?? 20);
const holdMinutes = Number(__ENV.HOLD_MINUTES ?? 1);

if (!baseUrl || !testEmail || !testPassword) {
  throw new Error("Set BASE_URL, TEST_EMAIL, and TEST_PASSWORD to staging values before running this test.");
}

if (targetEnvironment !== "staging") {
  throw new Error("This smoke test is restricted to staging. Set TARGET_ENV=staging to confirm.");
}

const isLocalTarget = /^http:\/\/(?:localhost|127\.0\.0\.1)(?::\d+)?(?:\/|$)/i.test(baseUrl);
if (!/^https:\/\//i.test(baseUrl) && !isLocalTarget) {
  throw new Error("Use HTTPS for non-local staging targets.");
}

if (!Number.isInteger(maxVus) || maxVus < 1 || maxVus > 100) {
  throw new Error("MAX_VUS must be a whole number from 1 to 100.");
}

if (!Number.isInteger(holdMinutes) || holdMinutes < 1 || holdMinutes > 10) {
  throw new Error("HOLD_MINUTES must be a whole number from 1 to 10.");
}

const dashboardUrl = `${baseUrl}/api/v1/farmer-dashboard/`;
const endpoints = {
  "farmer-dashboard": dashboardUrl,
  "auth-me": `${baseUrl}/api/v1/auth/me/`,
};
const endpointUrl = endpoints[endpointName];
if (!endpointUrl) {
  throw new Error('ENDPOINT must be "farmer-dashboard" or "auth-me".');
}

const rampPlan = [
  { duration: "1m", target: 5 },
  { duration: "1m", target: 10 },
  { duration: "2m", target: 20 },
  { duration: "2m", target: 40 },
  { duration: "2m", target: 60 },
  { duration: "2m", target: 80 },
];
const stages = rampPlan.filter((stage) => stage.target < maxVus);
stages.push({ duration: maxVus >= 40 ? "2m" : "1m", target: maxVus });
stages.push(
  { duration: `${holdMinutes}m`, target: maxVus },
  { duration: "1m", target: 0 },
);

export const options = {
  stages,
  thresholds: {
    [`http_req_failed{endpoint:${endpointName}}`]: [
      "rate<0.01",
      { threshold: "rate<0.02", abortOnFail: true, delayAbortEval: "30s" },
    ],
    [`http_req_duration{endpoint:${endpointName}}`]: [
      "p(95)<1000",
      { threshold: "p(95)<15000", abortOnFail: true, delayAbortEval: "30s" },
    ],
    checks: ["rate>0.99"],
  },
};

export function setup() {
  const loginResponse = http.post(
    `${baseUrl}/api/v1/auth/login/`,
    JSON.stringify({ email: testEmail, password: testPassword }),
    {
      headers: { "Content-Type": "application/json", Accept: "application/json" },
      tags: { endpoint: "login" },
    },
  );
  if (loginResponse.status !== 200) {
    throw new Error(`Staging login failed with HTTP ${loginResponse.status}; stopping before the load test.`);
  }

  const accessToken = loginResponse.json("access");
  if (typeof accessToken !== "string" || !accessToken) {
    throw new Error("Staging login response did not contain an access token.");
  }

  const response = http.get(endpointUrl, {
    headers: { Authorization: `Bearer ${accessToken}`, Accept: "application/json" },
    tags: { endpoint: `${endpointName}-preflight` },
  });
  if (response.status !== 200) {
    throw new Error(`Staging ${endpointName} preflight failed with HTTP ${response.status}; stopping before the load test.`);
  }

  return { accessToken };
}

export default function (data) {
  const response = http.get(endpointUrl, {
    headers: { Authorization: `Bearer ${data.accessToken}`, Accept: "application/json" },
    tags: { endpoint: endpointName },
  });
  check(response, { [`${endpointName} returns HTTP 200`]: (result) => result.status === 200 });
  sleep(2 + Math.random() * 3);
}
