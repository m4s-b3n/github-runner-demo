import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const lint = join(root, "scripts/lint.sh");
const git = (directory, ...args) =>
  execFileSync("git", ["-C", directory, ...args], { encoding: "utf8" });
const workspace = (fn) => {
  const directory = mkdtempSync(join(tmpdir(), "lint-test-"));
  try {
    const source = join(directory, "repository");
    mkdirSync(source);
    git(source, "init", "--quiet", "--template=");
    fn(directory, source, join(directory, "work"));
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
};
const call = (operation, source, work) =>
  spawnSync(
    "bash",
    ["-c", 'source "$1"; "$2" "$3" "$4"', "_", lint, operation, source, work],
    {
      encoding: "utf8",
    },
  );

test("lint snapshot excludes ignored inputs and Git credentials but includes untracked source and modes", () => {
  workspace((directory, source, work) => {
    mkdirSync(join(source, ".local"), { recursive: true });
    writeFileSync(join(source, ".gitignore"), ".local/\n*.tfvars\n");
    writeFileSync(join(source, ".local/private.txt"), "private-input-sentinel");
    writeFileSync(join(source, "private.tfvars"), "private-variables-sentinel");
    writeFileSync(join(source, "source.sh"), "#!/bin/sh\nexit 0\n");
    chmodSync(join(source, "source.sh"), 0o755);
    git(source, "config", "http.extraheader", "credential-metadata-sentinel");
    git(source, "add", "--force", ".local/private.txt");
    const result = call("prepare_workspace", source, work);
    assert.equal(result.status, 0, result.stderr);
    const snapshot = join(work, "source");
    assert.equal(existsSync(join(snapshot, ".local")), false);
    assert.equal(existsSync(join(snapshot, "private.tfvars")), false);
    assert.equal(
      readFileSync(join(snapshot, "source.sh"), "utf8"),
      "#!/bin/sh\nexit 0\n",
    );
    assert.equal(statSync(join(snapshot, "source.sh")).mode & 0o777, 0o755);
    const metadata = readFileSync(join(snapshot, ".git/config"), "utf8");
    const objects = git(snapshot, "cat-file", "--batch-all-objects", "--batch");
    assert.doesNotMatch(
      metadata + objects,
      /private-input-sentinel|private-variables-sentinel|credential-metadata-sentinel/,
    );
  });
});

test("lint rejects symlinks to private inputs instead of copying their targets", () => {
  workspace((directory, source, work) => {
    writeFileSync(join(directory, "private.txt"), "outside-private-sentinel");
    symlinkSync(join(directory, "private.txt"), join(source, "source.js"));
    const result = call("prepare_workspace", source, work);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /without symlinks/);
    assert.equal(existsSync(join(work, "source/source.js")), false);
  });
});

test("lint fixes preserve modes and untracked source, reject new symlinks and do not overwrite concurrent edits", () => {
  workspace((directory, source, work) => {
    writeFileSync(join(source, "first.js"), "before\n");
    writeFileSync(join(source, "second.js"), "before\n");
    chmodSync(join(source, "first.js"), 0o755);
    let result = call("prepare_workspace", source, work);
    assert.equal(result.status, 0, result.stderr);
    writeFileSync(join(work, "source/first.js"), "fixed\n");
    writeFileSync(join(work, "source/second.js"), "fixed\n");
    writeFileSync(join(source, "second.js"), "concurrent edit\n");
    result = call("apply_fixes", source, work);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /no fixes copied back/);
    assert.equal(readFileSync(join(source, "first.js"), "utf8"), "before\n");
    assert.equal(
      readFileSync(join(source, "second.js"), "utf8"),
      "concurrent edit\n",
    );
    writeFileSync(join(source, "second.js"), "before\n");
    result = call("apply_fixes", source, work);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(readFileSync(join(source, "first.js"), "utf8"), "fixed\n");
    assert.equal(statSync(join(source, "first.js")).mode & 0o777, 0o755);
    writeFileSync(join(work, "source/generated.js"), "not copied back\n");
    rmSync(join(work, "source/first.js"));
    symlinkSync(join(directory, "outside"), join(work, "source/first.js"));
    result = call("apply_fixes", source, work);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /symlink/);
    assert.equal(existsSync(join(source, "generated.js")), false);
  });
});

const missingHelmTools = ["helm", "trivy"].some(
  (command) => spawnSync(command, ["version"]).error?.code === "ENOENT",
);
test(
  "rendered-chart scan fails for an unsafe nested chart and for invalid Helm templates",
  {
    skip: missingHelmTools
      ? "Run inside the pinned Super-Linter image for Helm/Trivy coverage."
      : false,
  },
  () => {
    workspace((directory) => {
      for (const chart of ["platform", "platform/nested"]) {
        mkdirSync(join(directory, chart, "templates"), { recursive: true });
        writeFileSync(
          join(directory, chart, "Chart.yaml"),
          `---\napiVersion: v2\nname: ${chart === "platform" ? "parent" : "nested"}\nversion: 0.1.0\n`,
        );
      }
      mkdirSync(join(directory, "scripts"));
      mkdirSync(join(directory, ".github/linters"), { recursive: true });
      mkdirSync(join(directory, "platform/benchmark"));
      writeFileSync(
        join(directory, "platform/benchmark/meter.js"),
        "// fixture\n",
      );
      writeFileSync(
        join(directory, "platform/.helmignore"),
        "nested/\nbenchmark/\n",
      );
      writeFileSync(
        join(directory, "platform/templates/config.yaml"),
        "---\napiVersion: v1\nkind: ConfigMap\nmetadata: {name: parent, namespace: lint}\ndata: {mode: test}\n",
      );
      writeFileSync(
        join(directory, ".github/linters/helm-values.json"),
        "{}\n",
      );
      copyFileSync(
        join(root, "scripts/lint-helm.sh"),
        join(directory, "scripts/lint-helm.sh"),
      );
      copyFileSync(
        join(root, ".github/linters/trivy.yaml"),
        join(directory, ".github/linters/trivy.yaml"),
      );
      copyFileSync(
        join(root, ".github/linters/.trivyignore.yaml"),
        join(directory, ".github/linters/.trivyignore.yaml"),
      );
      const manifest = join(directory, "platform/nested/templates/unsafe.yaml");
      writeFileSync(
        manifest,
        [
          "---",
          "apiVersion: v1",
          "kind: Pod",
          "metadata:",
          "  name: {{ .Chart.Name }}",
          "  namespace: lint",
          "spec:",
          "  containers:",
          "    - name: unsafe",
          "      image: nginx:latest",
          "      securityContext: {privileged: true}",
          "",
        ].join("\n"),
      );
      let result = spawnSync(
        "bash",
        [join(directory, "scripts/lint-helm.sh")],
        {
          encoding: "utf8",
          timeout: 120000,
        },
      );
      assert.equal(result.status, 1, result.stderr);
      assert.match(result.stdout, /platform\/nested\/templates\/unsafe.yaml/);
      assert.match(result.stdout, /KSV-0017/);
      writeFileSync(manifest, "{{ invalidTemplateFunction }}\n");
      result = spawnSync("bash", [join(directory, "scripts/lint-helm.sh")], {
        encoding: "utf8",
        timeout: 120000,
      });
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, /invalidTemplateFunction/);
    });
  },
);
