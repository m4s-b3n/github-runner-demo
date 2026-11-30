import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { verify } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const execute = promisify(execFile);

test("bootstrap resolves default immutable and legacy OIDC subjects and rejects custom or unknown formats", () => {
  const details = {
    full_name: "Example/Runner-Demo",
    name: "Runner-Demo",
    id: 456,
    owner: { login: "Example", id: 123 },
  };
  for (const [settings, repository, expected] of [
    [
      { use_default: true, use_immutable_subject: true },
      "example/runner-demo",
      "repo:Example@123/Runner-Demo@456",
    ],
    [
      { use_default: true, use_immutable_subject: false },
      "example/runner-demo",
      "repo:Example/Runner-Demo",
    ],
    [
      { use_default: false, use_immutable_subject: true },
      "example/runner-demo",
      null,
    ],
    [{ use_default: true }, "example/runner-demo", null],
    [{ use_default: true, use_immutable_subject: true }, "other/repo", null],
  ]) {
    const result = spawnSync(
      "bash",
      [
        "-c",
        'source scripts/bootstrap.sh; github_oidc_prefix "$REPO" "$SETTINGS" "$DETAILS"',
      ],
      {
        cwd: root,
        encoding: "utf8",
        env: {
          ...process.env,
          REPO: repository,
          SETTINGS: JSON.stringify(settings),
          DETAILS: JSON.stringify(details),
        },
      },
    );
    if (expected === null) {
      assert.notEqual(result.status, 0);
      assert.equal(result.stdout, "");
    } else {
      assert.equal(result.status, 0, result.stderr);
      assert.equal(result.stdout.trim(), expected);
    }
  }
});

test("host encryption bootstrap registers only when needed and fails closed on feature errors", () => {
  const work = mkdtempSync(join(tmpdir(), "arc-host-encryption-"));
  try {
    for (const state of [
      "Registered",
      "NotRegistered",
      "Registering",
      "Pending",
      "read-error",
    ]) {
      const calls = join(work, `${state}-calls`);
      const ready = join(work, `${state}-ready`);
      const result = spawnSync(
        "bash",
        [
          "-c",
          `
        source scripts/bootstrap.sh
        az() {
          printf '%s\\n' "$*" >> "$CALLS"
          if [[ "$1 $2" == "feature show" ]]; then
            [[ "$FEATURE_STATE" != read-error ]] || return 37
            if [[ -f "$READY" ]]; then printf 'Registered\\n'; else printf '%s\\n' "$FEATURE_STATE"; fi
          elif [[ "$1 $2" == "feature register" ]]; then
            : > "$READY"
          elif [[ "$1 $2" != "provider register" ]]; then
            return 38
          fi
        }
        ensure_host_encryption
      `,
        ],
        {
          cwd: root,
          encoding: "utf8",
          env: {
            ...process.env,
            FEATURE_STATE: state,
            CALLS: calls,
            READY: ready,
          },
        },
      );
      const commands = readFileSync(calls, "utf8").trim().split("\n");
      const mutations = commands.filter(
        (command) => !command.startsWith("feature show"),
      );
      if (["Registered", "NotRegistered", "Registering"].includes(state)) {
        assert.equal(result.status, 0, result.stderr);
        assert.equal(mutations.length, state === "Registered" ? 0 : 3);
      } else {
        assert.notEqual(result.status, 0, state);
        assert.equal(
          mutations.length,
          0,
          "failed preflight must not mutate subscription features",
        );
      }
    }
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});

function lifecycle(action, overrides = {}) {
  return spawnSync("bash", [".github/scripts/environment.sh", action], {
    cwd: root,
    encoding: "utf8",
    env: {
      ...process.env,
      GITHUB_ACTIONS: "true",
      GITHUB_REF: "refs/heads/main",
      GITHUB_EVENT_NAME: "workflow_dispatch",
      WORKLOAD_ENVIRONMENTS: '["demo","review-01"]',
      SELECTED_ENVIRONMENT: "review-01",
      ...overrides,
    },
  });
}

test("teardown targets select a bootstrapped environment or all targets for nightly cleanup", () => {
  for (const selected of ["demo", "review-01"]) {
    const result = lifecycle("targets", { SELECTED_ENVIRONMENT: selected });
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(
      JSON.parse(result.stdout.trim().replace(/^environments=/, "")),
      [selected],
    );
  }
  const scheduled = lifecycle("targets", {
    GITHUB_EVENT_NAME: "schedule",
    SELECTED_ENVIRONMENT: "",
  });
  assert.equal(scheduled.status, 0, scheduled.stderr);
  assert.deepEqual(
    JSON.parse(scheduled.stdout.trim().replace(/^environments=/, "")),
    ["demo", "review-01"],
  );
});

test("workflow targets fail closed for unconfigured environments, invalid registries and untrusted refs", () => {
  const cases = [
    { SELECTED_ENVIRONMENT: "manually-created" },
    ...[
      "",
      "null",
      "{}",
      "[]",
      '["demo","demo"]',
      '["bootstrap"]',
      '["demo-plans"]',
      '["bad--name"]',
      '["../../demo"]',
      "[1]",
      JSON.stringify(Array.from({ length: 257 }, (_, index) => `env-${index}`)),
    ].map((WORKLOAD_ENVIRONMENTS) => ({ WORKLOAD_ENVIRONMENTS })),
    { GITHUB_REF: "refs/pull/1/merge" },
    { GITHUB_ACTIONS: "false" },
  ];
  for (const configuration of cases) {
    const result = lifecycle("targets", configuration);
    assert.notEqual(result.status, 0, JSON.stringify(configuration));
    assert.match(result.stderr, /ERROR:/);
    assert.equal(result.stdout, "");
  }
});

test("lifecycle refuses cross-environment storage and wrong teardown confirmations before Azure operations", () => {
  const configuration = {
    AZURE_CLIENT_ID: "test-client",
    AZURE_TENANT_ID: "test-tenant",
    AZURE_SUBSCRIPTION_ID: "00000000-0000-0000-0000-000000000001",
    AZURE_RESOURCE_GROUP: "test-review-01",
    AZURE_KEY_VAULT_NAME: "test-vault",
    TF_STATE_GROUP: "test-state",
    TF_STATE_ACCOUNT: "testaccount",
    TF_STATE_CONTAINER: "review-01",
    TF_PLAN_CONTAINER: "review-01-plans",
    RUNNER_TEMP: tmpdir(),
  };
  for (const [action, overrides, diagnostic] of [
    ["plan", { TF_STATE_CONTAINER: "demo" }, /State container must match/],
    [
      "deploy",
      { TF_PLAN_CONTAINER: "demo-plans" },
      /Plan container must match/,
    ],
    [
      "teardown",
      { CONFIRM_RESOURCE_GROUP: "test-demo" },
      /exact workload resource-group name/,
    ],
    [
      "teardown",
      { GITHUB_EVENT_NAME: "schedule", SCHEDULED_TEARDOWN_ENABLED: "false" },
      /Nightly teardown has not/,
    ],
  ]) {
    const result = lifecycle(action, { ...configuration, ...overrides });
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, diagnostic);
    assert.equal(result.stdout, "");
  }
});

test("bootstrap helpers reject checkout-local keys before authentication", () => {
  const directory = mkdtempSync(join(root, ".bootstrap-refusal-"));
  try {
    const key = join(directory, "key.pem");
    const id = join(directory, "id");
    writeFileSync(key, "not a private key", { mode: 0o600 });
    writeFileSync(id, "123");
    for (const [helper, args] of [
      ["check-github-auth.sh", ["app", "example/demo", "123", "456", key]],
      ["import-github-secret.sh", ["app", id, id, key]],
    ]) {
      const result = spawnSync(
        "bash",
        [join(root, "scripts/bootstrap", helper), ...args],
        {
          encoding: "utf8",
          env: { ...process.env, KEY_VAULT_NAME: "test-vault" },
        },
      );
      assert.equal(result.status, 1, helper);
      assert.match(
        result.stderr,
        /operator-owned file outside the checkout/,
        helper,
      );
      assert.equal(result.stdout, "", helper);
    }
  } finally {
    rmSync(directory, { recursive: true });
  }
});

test("PAT mode rejects missing or malformed credentials without leaking or falling back", () => {
  for (const token of ["", "ghp_fixture\ninjected", 'github_pat_fixture"']) {
    for (const [helper, args] of [
      ["check-github-auth.sh", ["pat", "example/demo"]],
      ["import-github-secret.sh", ["pat"]],
    ]) {
      const result = spawnSync(
        "bash",
        [join(root, "scripts/bootstrap", helper), ...args],
        { encoding: "utf8", env: { ...process.env, ARC_DEMO_GH_PAT: token } },
      );
      assert.equal(result.status, 1, helper);
      assert.match(result.stderr, /Set ARC_DEMO_GH_PAT/, helper);
      assert.equal(result.stdout, "");
      if (token) assert.ok(!result.stderr.includes(token));
    }
  }
});

test("bootstrap accepts optional config and infers App before PAT without falling back", () => {
  for (const [credentials, message] of [
    [{}, /Set ARC_DEMO_GH_PAT/],
    [
      { ARC_DEMO_GH_APP_ID: "123", ARC_DEMO_GH_PAT: "ghp_fixture" },
      /Set the numeric GitHub App installation ID/,
    ],
    [
      {
        ARC_DEMO_GH_APP_KEY_FILE: "/unused/key.pem",
        ARC_DEMO_GH_PAT: "ghp_fixture",
      },
      /Set the numeric GitHub App ID/,
    ],
    [
      {
        ARC_DEMO_GH_APP_ID: "123",
        ARC_DEMO_GH_APP_INSTALLATION_ID: "456",
        ARC_DEMO_GH_APP_KEY_FILE: "/unused/key.pem",
        ARC_DEMO_GH_PAT: "invalid\nPAT",
      },
      /Unset ARM_CLIENT_ID/,
    ],
    [{ ARC_DEMO_GH_PAT: "ghp_fixture" }, /Unset ARM_CLIENT_ID/],
  ]) {
    for (const args of [
      ["apply"],
      ["apply", join(root, "infra/bootstrap/config.tfvars.example")],
      [
        "apply",
        join(root, "infra/bootstrap/config.tfvars.example"),
        "00000000-0000-0000-0000-000000000001",
      ],
    ]) {
      const result = spawnSync(
        "bash",
        [join(root, "scripts/bootstrap.sh"), ...args],
        {
          encoding: "utf8",
          env: {
            ...process.env,
            ARC_DEMO_GH_APP_ID: "",
            ARC_DEMO_GH_APP_INSTALLATION_ID: "",
            ARC_DEMO_GH_APP_KEY_FILE: "",
            ARC_DEMO_GH_PAT: "",
            GH_TOKEN: "unrelated_operator_fixture",
            ARM_CLIENT_ID: "refusal_fixture",
            ...credentials,
          },
        },
      );
      assert.equal(result.status, 1);
      assert.match(result.stderr, message);
      assert.equal(result.stdout, "");
    }
  }
});

test("bootstrap resolves unset, environment and HCL/JSON inputs with native Terraform", (t) => {
  const directory = mkdtempSync(join(tmpdir(), "arc-bootstrap-inputs-"));
  t.after(() => rmSync(directory, { recursive: true }));
  writeFileSync(
    join(directory, "variables.tf"),
    readFileSync(join(root, "infra/bootstrap/variables.tf")),
  );
  const hcl = join(directory, "override.tfvars");
  const json = join(directory, "override.tfvars.json");
  const refresh = join(directory, "refresh.tfvars.json");
  writeFileSync(
    hcl,
    'github_repository = "file/repository"\noperator_api_cidrs = ["198.51.100.2/32"]\n',
  );
  writeFileSync(
    json,
    JSON.stringify({
      github_repository: "json/repository",
      operator_api_cidrs: ["198.51.100.3/32"],
    }),
  );
  writeFileSync(
    refresh,
    JSON.stringify({
      github_repository: "saved/repository",
      operator_api_cidrs: ["198.51.100.3/32", "198.51.100.4/32"],
    }),
  );
  const env = {
    ...process.env,
    BOOTSTRAP_SCRIPT: join(root, "scripts/bootstrap.sh"),
    INPUT_DIRECTORY: directory,
    TF_VAR_github_repository: "environment/repository",
    TF_VAR_operator_api_cidrs: '["198.51.100.1/32"]',
  };
  delete env.ARC_DEMO_GH_PAT;
  const resolve = (expression, extraEnv = {}) =>
    spawnSync(
      "bash",
      [
        "-c",
        `
    source "$BOOTSTRAP_SCRIPT"
    tf_root=$INPUT_DIRECTORY
    var_args=()
    if [[ -n "\${INPUT_FILE:-}" ]]; then var_args=("-var-file=$INPUT_FILE"); fi
    ${expression}
  `,
      ],
      { encoding: "utf8", env: { ...env, ...extraEnv } },
    );
  for (const [file, repository, address] of [
    ["", "environment/repository", "198.51.100.1/32"],
    [hcl, "file/repository", "198.51.100.2/32"],
    [json, "json/repository", "198.51.100.3/32"],
  ]) {
    const result = resolve(
      `jq -cn --arg repository "$(tf_input github_repository)" \\
      --argjson cidrs "$(tf_input operator_api_cidrs)" '{repository:$repository,cidrs:$cidrs}'`,
      { INPUT_FILE: file },
    );
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(JSON.parse(result.stdout), {
      repository,
      cidrs: [address],
    });
  }
  const unset = resolve(
    "unset TF_VAR_github_repository; tf_input github_repository",
  );
  assert.equal(unset.status, 0, unset.stderr);
  assert.equal(unset.stdout.trim(), "null");
  const invalid = resolve("tf_input operator_api_cidrs", {
    TF_VAR_operator_api_cidrs: '["0.0.0.0/0"]',
  });
  assert.notEqual(invalid.status, 0);
  assert.match(invalid.stderr, /no unrestricted/);

  const refreshed = resolve(
    `set_operator_ip_override "$NEW_IP"
    jq -cn --arg repository "$(tf_input github_repository)" \\
      --argjson cidrs "$(tf_input operator_api_cidrs)" '{repository:$repository,cidrs:$cidrs}'`,
    { INPUT_FILE: refresh, NEW_IP: "198.51.100.5" },
  );
  assert.equal(refreshed.status, 0, refreshed.stderr);
  assert.deepEqual(JSON.parse(refreshed.stdout), {
    repository: "saved/repository",
    cidrs: ["198.51.100.5/32"],
  });
  const invalidRefresh = resolve(
    'set_operator_ip_override "$NEW_IP"; tf_input operator_api_cidrs',
    { INPUT_FILE: refresh, NEW_IP: "not-an-ip" },
  );
  assert.notEqual(invalidRefresh.status, 0);
  assert.match(invalidRefresh.stderr, /no unrestricted/);
});

test("vault IP refresh rejects plans beyond existing vault ACL updates", (t) => {
  const directory = mkdtempSync(join(tmpdir(), "arc-vault-plan-"));
  t.after(() => rmSync(directory, { recursive: true }));
  const file = join(directory, "plan.json");
  const vault = (index) => ({
    mode: "managed",
    type: "azurerm_key_vault",
    name: "github",
    index,
    change: {
      actions: ["update"],
      before: {
        name: `vault-${index}`,
        network_acls: [
          { default_action: "Deny", ip_rules: ["198.51.100.1/32"] },
        ],
      },
      after: {
        name: `vault-${index}`,
        network_acls: [
          { default_action: "Deny", ip_rules: ["198.51.100.2/32"] },
        ],
      },
      after_unknown: {},
    },
  });
  const plan = {
    variables: { environments: { value: ["demo", "staging"] } },
    resource_changes: [
      vault("demo"),
      vault("staging"),
      {
        mode: "managed",
        type: "random_string",
        change: { actions: ["no-op"] },
      },
    ],
  };
  const validate = (value) => {
    writeFileSync(file, JSON.stringify(value));
    return spawnSync(
      "bash",
      [
        "-c",
        'source scripts/bootstrap.sh; validate_vault_refresh_plan "$PLAN" \'["198.51.100.2/32"]\'',
      ],
      { cwd: root, encoding: "utf8", env: { ...process.env, PLAN: file } },
    ).status;
  };
  assert.equal(validate(plan), 0);
  for (const change of [
    (p) => p.resource_changes.splice(1, 1),
    (p) => (p.resource_changes[0].change.actions = ["delete", "create"]),
    (p) =>
      (p.resource_changes[0].change.after.network_acls[0].default_action =
        "Allow"),
    (p) =>
      (p.resource_changes[0].change.after.network_acls[0].ip_rules = [
        "0.0.0.0/0",
      ]),
    (p) => (p.resource_changes[0].change.after_unknown = { tags: true }),
    (p) => (p.resource_changes[2].change.actions = ["update"]),
  ]) {
    const changed = structuredClone(plan);
    change(changed);
    assert.notEqual(validate(changed), 0);
  }
});

test("preflight checks PAT and App registration over verified TLS and fails closed", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "arc-auth-test-"));
  t.after(() => rmSync(directory, { recursive: true }));
  const certificate = join(directory, "cert.pem");
  const key = join(directory, "key.pem");
  const generated = spawnSync(
    "openssl",
    [
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-days",
      "1",
      "-subj",
      "/CN=api.github.com",
      "-addext",
      "subjectAltName=DNS:api.github.com",
      "-keyout",
      key,
      "-out",
      certificate,
    ],
    { encoding: "utf8" },
  );
  assert.equal(generated.status, 0, generated.stderr);
  const requests = [];
  let status = 200;
  const upstream = createHttpsServer(
    {
      key: readFileSync(key),
      cert: readFileSync(certificate),
    },
    (request, response) => {
      requests.push({
        method: request.method,
        path: request.url,
        authorization: request.headers.authorization,
      });
      response.writeHead(status, { "Content-Type": "application/json" });
      response.end(
        JSON.stringify(
          status === 200
            ? {
                token:
                  request.url === "/app/installations/456/access_tokens"
                    ? "app_installation_fixture"
                    : "registration_fixture",
                expires_at: "2030-01-01T00:00:00Z",
              }
            : { message: "Resource not accessible by personal access token" },
        ),
      );
    },
  );
  const proxy = createServer();
  const sockets = new Set();
  proxy.on("connection", (socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
  });
  proxy.on("connect", (request, socket, head) => {
    if (request.url !== "api.github.com:443") {
      socket.destroy();
      return;
    }
    socket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
    if (head.length) socket.unshift(head);
    upstream.emit("connection", socket);
  });
  proxy.listen(0, "127.0.0.1");
  await once(proxy, "listening");
  t.after(async () => {
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => proxy.close(resolve));
  });
  const proxyUrl = `http://127.0.0.1:${proxy.address().port}`;
  const env = {
    ...process.env,
    HTTPS_PROXY: proxyUrl,
    https_proxy: proxyUrl,
    NO_PROXY: "",
    no_proxy: "",
    CURL_CA_BUNDLE: certificate,
    GH_TOKEN: "unrelated_operator_fixture",
    GITHUB_TOKEN: "unrelated_operator_fixture",
  };
  for (const token of ["github_pat_fixture", "ghp_fixture"]) {
    const result = await execute(
      "bash",
      [
        join(root, "scripts/bootstrap/check-github-auth.sh"),
        "pat",
        "example/demo",
      ],
      { env: { ...env, ARC_DEMO_GH_PAT: token } },
    );
    assert.match(result.stdout, /PASS: GitHub pat authentication/);
    assert.ok(!result.stdout.includes(token));
    assert.equal(result.stderr, "");
    assert.deepEqual(requests.at(-1), {
      method: "POST",
      path: "/repos/example/demo/actions/runners/registration-token",
      authorization: `Bearer ${token}`,
    });
  }
  status = 403;
  await assert.rejects(
    execute(
      "bash",
      [
        join(root, "scripts/bootstrap/check-github-auth.sh"),
        "pat",
        "example/demo",
      ],
      { env: { ...env, ARC_DEMO_GH_PAT: "github_pat_fixture" } },
    ),
    (error) => {
      assert.match(error.stderr, /cannot register repository runners/);
      assert.ok(!error.stderr.includes("github_pat_fixture"));
      assert.equal(error.stdout, "");
      return true;
    },
  );
  assert.equal(
    requests.length,
    3,
    "PAT failures must not try App authentication",
  );
  status = 200;
  const app = await execute(
    "bash",
    [
      join(root, "scripts/bootstrap/check-github-auth.sh"),
      "app",
      "example/demo",
      "123",
      "456",
      key,
    ],
    { env },
  );
  assert.match(app.stdout, /PASS: GitHub app authentication/);
  assert.equal(app.stderr, "");
  assert.equal(requests.length, 5);
  assert.equal(requests[3].path, "/app/installations/456/access_tokens");
  const jwt = requests[3].authorization.slice("Bearer ".length).split(".");
  assert.equal(JSON.parse(Buffer.from(jwt[1], "base64url")).iss, "123");
  assert.ok(
    verify(
      "RSA-SHA256",
      Buffer.from(`${jwt[0]}.${jwt[1]}`),
      readFileSync(certificate),
      Buffer.from(jwt[2], "base64url"),
    ),
  );
  assert.deepEqual(requests[4], {
    method: "POST",
    path: "/repos/example/demo/actions/runners/registration-token",
    authorization: "Bearer app_installation_fixture",
  });
});
