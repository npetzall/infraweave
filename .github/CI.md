# GitHub Actions: Workflows, Scripts & Fork Setup

This document describes the CI/CD layout under `.github/`, how workflows and scripts fit together, and how to customize and run the same pipeline on a fork (e.g. on your own default branch).

---

## Workflows

### Triggers and `ci.yml`

All CI jobs are in one reusable workflow, `ci.yml`. It has no triggers of its own. Each trigger is a small workflow that calls it, so each one can be disabled in the Actions UI or filtered on its own, and they all run the same jobs:

| File | Workflow | Runs on | What it adds |
|------|----------|---------|--------------|
| `ci_main_on_pr.yml` | **CI (main) on PR** | Pull requests to `main` | No macOS builds. **Ok to Auto-merge**, which passes if everything did |
| `ci_main_on_push.yml` | **CI (main) on push** | Pushes to `main` | – |
| `ci_main_on_dispatch.yml` | **CI (main) manual** | By hand, with a `mode`: `build`, `pre-release` or `release` | Calls `release.yml` in the release modes, on `main` only |

On pull requests, drafts are skipped (CI and **Ok to Auto-merge** report as skipped) and marking one ready for review runs it. A newer run for the same pull request cancels the one in progress.

To run by hand what a pull request runs, start **CI (main) manual** in `build` mode without `macos`. The release modes always build for macOS.

`release.yml` creates the GitHub release with the binaries and wheels, optionally publishes to PyPI (`PYPI_PUBLISH`), and for `release` deploys the docs.

`ci.yml` takes these inputs:

| Input | Meaning |
|-------|---------|
| `mode` | `build` (default), `pre-release` or `release` |
| `macos` | Also build for macOS (default `true`; releases always do) |
| `release_branch` | The branch that releases and pushes images |

### Jobs in `ci.yml`

```mermaid
flowchart LR
  setup --> ab[arm64 binaries] & aw[arm64 wheel] & mb[amd64 binaries] & rest["amd64 wheel, sdist, macos binaries, macos wheel"]
  bt[arm64 build-tests] --> unit[arm64 unit] & aws[arm64 integration aws] & az[arm64 integration azure]
  ab & bt --> e2e[arm64 e2e]
  ab --> ai[arm64 images]
  mb --> mi[amd64 images]
  ab & aw --> docs
  lint["lint, cargo-deny"]
  unit & aws & az & e2e & ai & mi & docs & rest & lint --> pub["publish images (only when pushing)"]
```

A job waits only for what it uses. Only tagging the images waits for everything.

| Job | What it does |
|-----|--------------|
| `setup` | Calculates the version, lists the images and the binaries they need, and decides whether images are pushed |
| `lint`, `cargo-deny` | fmt and clippy; advisories, bans, licenses and sources |
| `<platform> binaries` | The CLI, and on Linux also the binaries the images need. Linux is built with `cross` on `ubuntu-latest`, macOS natively |
| `<platform> wheel`, `sdist` | The Python package |
| `arm64 build-tests` | Compiles all tests into one nextest archive, uploaded with the `cargo-nextest` that made it. The test jobs use both instead of compiling the tests |
| `arm64 unit` | Unit tests |
| `arm64 integration aws`, `azure` | Integration tests, in shards |
| `arm64 e2e` | End-to-end tests with the binaries. Installs Rust, because the tests build `terraform_runner/fasttime`. Also runs if a unit or integration test fails |
| `<platform> images` | Builds every image for that platform |
| `docs` | Builds the site. See [Documentation](#documentation) |
| `publish <image>` | Tags and attests the images. See [Docker images](#docker-images) |

What runs where is written in the jobs themselves. Two things keep the run graph readable:

- **Don't call more workflows from `ci.yml`.** GitHub shortens the name of a job nested deeper to `CI / ... / build`, and draws every job of a called workflow, even if the call is skipped.
- **No matrix over platforms.** GitHub draws a matrix as one block. The only matrices are the integration-test shards and the published images.

Jobs that differ only by platform share their steps through [YAML anchors](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations): the first job defines them (`steps: &binaries`), the others refer to them (`steps: *binaries`). What differs is in each job's `env`.

To add a platform, copy the jobs you need, change `name`, `runs-on` and `env`, and add them to the `needs` of `publish-images`. For images, also allow the platform in `docker_list-images.sh`.

The repository variables `TARGETS`, `BINARIES` and `PYTHON_WHEELS` are no longer used, and `setup` fails if one is still set.

### Docker images

The `arm64 images` and `amd64 images` jobs build all images of one platform on a runner of that platform (`docker_build-images.sh`). If an image fails, the job builds the others first and then fails; the images that failed are listed at the end of its log. When images are pushed, they are uploaded **by digest, without a tag**. Once every other job is green (on pull requests: finished), `publish <image>` tags them:

| Tag | Content |
|-----|---------|
| `<image>:<version>` | Index of all platforms, with their SBOM and provenance |
| `<image>:<version>-arm64`, `-amd64` | The plain image of that platform, as found in the index. Lambda can't run an index, so it needs these |

A `+` in the version becomes `-` in the tag. On the release branch, a failed run never leaves a usable version behind, only untagged uploads.

| Run | Images are pushed | Example tag |
|-----|-------------------|-------------|
| Release, pre-release (on the release branch) | Always | `1.2.3`, `1.2.3-rc7` |
| Push to the release branch | If the repository variable **`PUSH_MAIN_IMAGE`** is `true` | `1.2.3-dev7-abc1234` |
| Pull request from the same repository | If the repository variable **`PUSH_PR_IMAGE`** is `true` | `1.2.3-dev7-pr42.abc1234` |
| Pull request from a fork, manual `build` run | Never | – |

- Runs that push nothing still build every image, as a check.
- **Pull request images are tagged even if tests or lint fail**, so you can try out a change that isn't finished. The run still fails. Each image is tagged on its own, if it was built for all its platforms.
- Pull request images are not attested. All others are.
- A pull request from a fork never pushes, because its token is read-only. To get images, open the pull request inside your fork, with `PUSH_PR_IMAGE` set there.
- Nothing removes old images. If you clean up GHCR yourself, don't delete all untagged versions: the SBOM and provenance inside every index are untagged.

### Image mirror: `image_mirror.yml`

#### Which mirror is used

CI pulls from the **public upstream mirror `ghcr.io/infraweave-io/infraweave`** by default, so a fork works without mirroring anything itself. The mirror is **pull only**: built images are always pushed to `ghcr.io/${{ github.repository }}`, and `image_mirror.yml` always copies into `ghcr.io/${{ github.repository }}`.

To use your own mirror instead (e.g. to try a new image before it is in upstream), run **Mirror Docker Images to GHCR** on your fork and set the repository variable **`IMAGE_MIRROR_REPOSITORY`** to your lowercase `owner/repo`. The host is always `ghcr.io`. The tests and the image builds then pull from `ghcr.io/<IMAGE_MIRROR_REPOSITORY>`.

#### How it works in integration tests

Integration tests start several container images (floci, floci-az, Python for the Azure test API, k3s, Jaeger, OpenTofu, syft, the testcontainers ryuk reaper, the Rust base of the Python SDK test runner). To avoid Docker Hub throttling, CI pulls those images from the GHCR mirror instead.

- **Environment variable:** `DOCKER_IMAGE_MIRROR` must be a **registry prefix only** (no JSON), for example `ghcr.io/owner/repo`. `ci.yml` sets it to `ghcr.io/<IMAGE_MIRROR_REPOSITORY>` (default `ghcr.io/infraweave-io/infraweave`). For local runs, export the same shape if you want mirrored pulls.
- **Code:** `integration-tests/src/scaffold.rs` defines a helper `get_image_name(original_image, tag)`.
  - If `DOCKER_IMAGE_MIRROR` is unset or empty, it returns `(original_image, tag)` unchanged (upstream image references).
  - If it is set, it matches `original_image` against a fixed list of upstream names (for example `floci/floci`, `rancher/k3s`) and maps each to a **short mirror basename** (for example `floci`, `k3s`). That basename must match the image part of the `to` field in `.github/vars/default.image_mirror.json` (e.g. `to: "floci:2.5.0"` → basename `floci`). It then returns `(format!("{prefix}/{basename}"), tag)`.
  - Any upstream image **not** handled in that `match` is left as the original reference even when the prefix is set, so new services need an explicit mapping in code.
- **OpenTofu:** module/stack publishes run the OpenTofu image for the provider lock (`utils/src/terraform.rs`), overridable with `INFRAWEAVE_TF_IMAGE`. `ci.yml` sets it to `<DOCKER_IMAGE_MIRROR>/opentofu:<version>`, with the version read from `.tofu-version` (see **OpenTofu version** below).
- **syft:** module/stack builds with `--generate-sbom` run `anchore/syft:v1.44.0` to produce the providers SBOM (`utils/src/terraform.rs`), overridable with `INFRAWEAVE_SYFT_IMAGE`. `ci.yml` sets it to the mirror's `syft:v1.44.0`.
- **Private mirrors:** testcontainers reads the `docker login` credentials itself. The pulls that go through bollard directly (the OpenTofu and syft images, and the Python base image of the Azure test API that is pulled before the testcontainers BuildKit build) use `env_utils::pull_image`, which reads the same credentials from the docker config (`$DOCKER_CONFIG` or `~/.docker/config.json`). `ci.yml` logs in to GHCR before the integration and end-to-end tests, so private GHCR packages work as long as the repository has read access to them.

#### Base images in Docker builds

The Dockerfiles take their base images as build args that default to the upstream image (`ALPINE_IMAGE`, `DISTROLESS_IMAGE`, `LAMBDA_ADAPTER_IMAGE`, `RUST_IMAGE`). Each `*/bake.hcl` has an `IMAGE_MIRROR` variable: when it is set, the args point at `<IMAGE_MIRROR>/<to>`; when empty (the default, e.g. local `build_image.sh` runs), the Dockerfile defaults are used. `ci.yml` sets `IMAGE_MIRROR` to `ghcr.io/<IMAGE_MIRROR_REPOSITORY>`. The Python SDK test passes `RUST_IMAGE` from `get_image_name`. `internal-api/Dockerfile.azure.debian` is not built by any bake file, so its base image is neither mirrored nor a build arg.

The SBOM attestation (`type=sbom`) is generated by BuildKit's scanner image, `docker/buildkit-syft-scanner:stable-1`. The `sbom()` function in each bake file points it at the mirror when `IMAGE_MIRROR` is set. This is separate from `INFRAWEAVE_SYFT_IMAGE`, which is only used for the providers SBOM.

#### Populate the mirror

**Mirror Docker Images to GHCR** (`image_mirror.yml`) is a standalone workflow. It runs weekly (Mondays 04:23 UTC) with the full list in `infraweave-io/infraweave` only, so moving tags such as `cc-debian12:latest` pick up upstream fixes, and can be run manually (`workflow_dispatch`) in any repository. It copies each `from` image (amd64 + arm64) to `ghcr.io/<repository>/<to>`, so images are cached under your repo and pulls in CI hit GHCR instead of Docker Hub (or other upstream registries).

- **Inputs:** `from` and `to` (optional). Set both to mirror just that one image, e.g. to add a new image or retry one that failed. Leave both empty to mirror the full list. Setting only one is an error.
- **List:** `.github/scripts/image_mirror_list.sh` builds the list when no inputs are given:
  - `.github/vars/default.image_mirror.json`;
  - the OpenTofu image `ghcr.io/opentofu/opentofu:<version>` → `opentofu:<version>`, with the version read from `.tofu-version` in the repo root;
  - the GitHub Actions repository variable **`DOCKER_IMAGE_MIRROR`**, if set: a **JSON array** of `{ "from", "to" }` objects **merged** on top, where a row with the same `from` **replaces** the earlier one (see the script’s `jq` merge).
- **Copy:** `.github/scripts/image_mirror_copy.sh` copies the images **one at a time** in a single job (running them in parallel caused failures). It continues past a failed image, writes a ✅/❌ table to the job summary, and fails the job if any image failed.
- **Docker Hub (optional):** Set secrets **`DOCKERHUB_USERNAME`** and **`DOCKERHUB_TOKEN`** if you want authenticated pulls and higher rate limits; the workflow logs in to Docker Hub only when `DOCKERHUB_USERNAME` is non-empty.

Run this workflow manually after changing the list or `.tofu-version` (forks: also periodically) so GHCR contains the tags your tests resolve to.

#### Adding a new image

##### Fork or private use only

- Extend the mirror list via the repository variable **`DOCKER_IMAGE_MIRROR`** (JSON array merged as above), or edit `.github/vars/default.image_mirror.json` on your fork if you prefer not to use the variable.
- Add a **new arm** to the `match` in `get_image_name` in `integration-tests/src/scaffold.rs` so the upstream `original_image` maps to the same short name as the `to` field’s image component. Without that change, tests keep pulling the upstream image even when the mirror job pushes to GHCR.
- Ensure GHCR packages are visible to the workflows or actors that pull them (package permissions), run **Mirror Docker Images to GHCR**, and set **`IMAGE_MIRROR_REPOSITORY`** to your `owner/repo` so CI pulls from your mirror.

##### Contributing back to infraweave

- Add a `{ "from", "to" }` entry to `.github/vars/default.image_mirror.json` using the same naming convention as existing rows (`to` is `basename:tag` under this repository’s GHCR path).
- Extend `get_image_name` in `integration-tests/src/scaffold.rs` with the new upstream image string and matching short basename (or, for a Dockerfile base image, add a build arg and set it with `mirrored(...)` in the bake file).
- Open a PR so default CI and the mirror workflow stay in sync.
- After the PR merges, a maintainer runs **Mirror Docker Images to GHCR** (or with `from`/`to` for just the new image) so the upstream mirror has it.

### Documentation

The `docs` job in `ci.yml` builds the MkDocs site with the arm64 CLI binary and Python wheel. It compiles nothing.

- **`release` run on `main`:** uploads the site, and `release.yml` deploys it to **GitHub Pages**.
- **Pull requests:** uploads a **docs-preview** artifact (7-day retention); if the pull request is from the same repo, it comments with instructions to download and view the preview.

---

## Caching

The Rust cache is configured so that **cache, if saved, is only saved (written) on the repository’s default branch**. All branches can **restore** cache; only the default branch **saves** it. This avoids filling the cache with many branch-specific entries and keeps cache keys stable.

- **Where this is used:** `save-if: ${{ github.ref == format('refs/heads/{0}', github.event.repository.default_branch) }}` (or equivalent) appears in:
  - The Rust cache (`Swatinem/rust-cache`) in the jobs below.
  - `cache-binary` (the buildx binary) in the image jobs. Docker layers are not cached.

| Cache (`shared-key`) | Written and read by |
|----------------------|---------------------|
| `lint` | `lint` |
| `cargo-deny-<version>` | `cargo-deny`, mostly for the compiled tool |
| `test` | `arm64 build-tests` |
| `deps-<rust target>` | `<platform> binaries` |
| `wheels-<rust target>` | `<platform> wheel` |

The runner's os and architecture, the Rust version, the dependencies and every environment variable starting with `CARGO`, `CC`, `CFLAGS`, `CXX`, `CMAKE` or `RUST` are also part of the key. Don't name a variable like that unless it changes the build. The jobs that run the tests use the nextest archive and need no Rust cache.

**Implication for forks:** If your fork uses a **different** branch as its development or release branch (e.g. `master` or `trunk`), you should **set that branch as the repository’s default branch** in GitHub (Settings → General → Default branch). Then cache will be saved on your main branch and reused across runs. If you keep the upstream default (e.g. `main`) but do most work on another branch, that other branch will never save cache and will always do cold builds.

---

## Scripts

Scripts under `.github/scripts/` are used by the workflows. They rely on repository defaults (e.g. `vars/`) when corresponding env/vars are not set.

| Script | Purpose |
|--------|---------|
| **calculate-version.sh** | Derives semantic version from last tag and commits (conventional commits); writes `version`, `base_tag`, `commit_count` to `GITHUB_OUTPUT`. |
| **docker_list-images.sh** | Lists and checks the images from `DOCKER_IMAGES` (or default), and the binaries they need. |
| **docker_build-images.sh** | Builds every image for one platform, and uploads them by digest when pushing. |
| **docker_resolve-target.sh** | Finds the bake target and repository name of one image. |
| **docker_publish-index.sh** | Creates and checks one image's index and per-platform tags from the uploaded digests. |
| **image_mirror_list.sh** | Builds the image-mirror list from the `from`/`to` inputs, or from default + `.tofu-version` + JSON in `DOCKER_IMAGE_MIRROR`. |
| **image_mirror_copy.sh** | Copies the listed images to GHCR one at a time and writes a summary table. |

Tests for these scripts live in `.github/scripts_test/` (e.g. `test_calculate-version.sh`). `test_docker_list-images.sh`, `test_docker_resolve-target.sh` and `test_docker_publish-index.sh` check everything without any input. The first needs only `jq`, the others Docker; the last one also tests `docker_build-images.sh` and starts a temporary local registry.

---

## Variables and defaults

- **Repository / organization variables** (e.g. in GitHub Settings → Secrets and variables → Actions) can override defaults:
  - **`DOCKER_IMAGES`**: the Docker images, with the binary, bake file and platforms of each.
  - **`IMAGE_MIRROR_REPOSITORY`** – Optional lowercase `owner/repo` of the GHCR mirror CI pulls from (default `infraweave-io/infraweave`). See **Which mirror is used** above.
  - **`DOCKER_IMAGE_MIRROR`** – Optional **JSON array** for `image_mirror.yml` only: merged into `.github/vars/default.image_mirror.json` by `image_mirror_list.sh` (details under **Image mirror** above). Integration tests use the **same name as an environment variable** with a different meaning (GHCR prefix); in this repo that env is set in `ci.yml` from `IMAGE_MIRROR_REPOSITORY`, not from this var.
  - `VERSION_STABLE`, `RELEASE_ASSETS`, `PYPI_PUBLISH`.
  - **`PUSH_MAIN_IMAGE`**, **`PUSH_PR_IMAGE`**: push images from the release branch and from pull requests (see [Docker images](#docker-images)).
  - **`TEST_SHARDS`**, **`TEST_JOBS`**: integration-test sharding and parallelism (see **Integration-test shards** below).
  - **`RUNNER_DEFAULT`**, **`RUNNERS`**: runners for the build and test jobs (see **Runners** below).
- **Default JSON configs** under `.github/vars/`:
  - `default.docker.json`, `default.image_mirror.json` – used when the corresponding vars are not set.

Workflows pass these vars into the scripts (see the `setup` job in `ci.yml`, with `vars.DOCKER_IMAGES`).

### OpenTofu version

`.tofu-version` in the repo root is the single source for the OpenTofu version. To upgrade, change it and run **Mirror Docker Images to GHCR** so the mirror has the new `opentofu:<version>` tag before CI needs it. It is read by:

- The test jobs in `ci.yml` – `setup-opentofu`, and the `INFRAWEAVE_TF_IMAGE` tag.
- The image jobs in `ci.yml` and `build_image.sh` – passed as `TOFU_VERSION` to `terraform_runner/bake.hcl`, which sets the build arg of `terraform_runner/Dockerfile.tofu.alpine` (the build fails if it is empty).
- `image_mirror_list.sh` – mirrors `ghcr.io/opentofu/opentofu:<version>`.

### Runners

Two repository variables switch the jobs that compile or test to other runners, for example larger ones with more vCPU. The other jobs (`setup`, docs, sdist, images, release) are not affected.

- **`RUNNERS`**: a JSON object that sets the runner for one job.
- **`RUNNER_DEFAULT`**: a runner label for the jobs that are not in `RUNNERS`, as far as the table says so.

| Key in `RUNNERS` | Job | Default | `RUNNER_DEFAULT` applies |
|------------------|-----|---------|--------------------------|
| `lint` | `lint` | `ubuntu-24.04-arm` | yes |
| `cargo-deny` | `cargo-deny` | `ubuntu-24.04-arm` | yes |
| `build-tests` | `arm64 build-tests` | `ubuntu-24.04-arm` | yes |
| `unit-tests` | `arm64 unit` | `ubuntu-24.04-arm` | yes |
| `integration-test` | `arm64 integration aws` and `azure`, every shard | `ubuntu-24.04-arm` | yes |
| `e2e` | `arm64 e2e` | `ubuntu-24.04-arm` | yes |
| `binaries:linux-arm64-musl`, `binaries:linux-amd64-musl` | `arm64 binaries`, `amd64 binaries` | `ubuntu-latest` | yes |
| `binaries:macos-arm64` | `macos binaries` | `macos-latest` | no |
| `wheels:linux-arm64` | `arm64 wheel` | `ubuntu-24.04-arm` | no |
| `wheels:linux-amd64` | `amd64 wheel` | `ubuntu-latest` | yes |
| `wheels:macos-arm64` | `macos wheel` | `macos-latest` | no |

`build-tests`, `unit-tests`, `integration-test` and `e2e` can also be written with the platform, e.g. `e2e:linux-arm64`, which wins over the plain key. Keys that match no job are ignored.

`arm64 build-tests` compiles the tests that the other test jobs run, and `arm64 e2e` also uses the arm64 binaries. So all of them need arm64 runners. The Linux binaries need x64 runners, for `cross`. Since `RUNNER_DEFAULT` applies to both, set the ones that differ in `RUNNERS`.

Example: run the tests on larger arm64 runners, and leave the rest alone:

```
RUNNERS = {"build-tests":"arm64-8core","unit-tests":"arm64-8core","integration-test":"arm64-8core","e2e":"arm64-8core"}
```

The integration tests are tuned to the vCPU count (see **Integration-test shards** below). If the runners you choose have a different number of vCPU, set `TEST_JOBS` and `TEST_SHARDS` to match.

### Integration-test shards

Every shard runs once for aws and once for azure. By default it uses two shards (`operator-runner`, `stack-module`), which suits the 4-vCPU public runners. Runners with less CPU or disk can use more, smaller shards:

- **`TEST_SHARDS`**: a JSON array of `{ "name", "filter" }` that replaces the default shards. `filter` is a [nextest filterset](https://nexte.st/docs/filtersets/), and `name` shows up in the job name and the JUnit artifact name, so it must be unique.
  - Keep each test module (the old per-file binaries, e.g. `operator::`) in one shard. Each module seeds its shared fixture once per runner, so splitting a module repeats that work.
  - Together the filters must select every integration test exactly once. Make the last filter the complement of the others, so new modules land there.
  - The end-to-end tests (the `e2e` test binary, see `E2E_FILTER` in `ci.yml`) run in `arm64 e2e` instead; the shards leave them out whatever their filters say.
- **`TEST_JOBS`**: overrides the nextest `-j` (default `4` per provider). Use one job per vCPU.

Example with four shards, balanced on serial test time per module from a CI run (stack ~590s, infra without deprecation ~455s, module ~350s, deprecation ~290s, runner ~255s, cli_http ~230s, operator ~175s, the rest ~20s). That gives about 660s / 590s / 455s / 660s per shard:

```json
[
  {"name":"operator-runner-cli","filter":"package(integration-tests) & (test(/^operator::/) | test(/^runner::/) | test(/^runner_oci::/) | test(/^cli_http::/))"},
  {"name":"stack","filter":"package(integration-tests) & test(/^stack::/)"},
  {"name":"infra","filter":"package(integration-tests) & test(/^infra::/) - test(/deprecation/)"},
  {"name":"module-misc","filter":"package(integration-tests) - (test(/^operator::/) | test(/^runner::/) | test(/^runner_oci::/) | test(/^cli_http::/) | test(/^stack::/) | (test(/^infra::/) - test(/deprecation/)))"}
]
```

To check that a split covers every test exactly once, run `cargo nextest list -p integration-tests -E '<filter>' --message-format oneline` for each filter and compare the combined list with the unfiltered one.

---

## Fork setup

To run the same CI and (optionally) release flow on **your** fork with **your** default branch (e.g. `main` or `master`), do the following.

### 1. Add triggers for your branch

**Option A – Same branch name (`main`)**  
Use the trigger files as they are. Disable the ones you don't want in the Actions UI.

**Option B – Different branch name (e.g. `master` or `trunk`)**  
Add a workflow that triggers on your branch and calls the same reusable workflows, e.g. `.github/workflows/ci_fork.yml`:

```yaml
name: CI (fork)

on:
  push:
    branches: [master]   # or your default branch
  pull_request:
    branches: [master]
  workflow_dispatch:
    inputs:
      mode:
        description: "Run mode"
        required: true
        type: choice
        options:
          - build
          - pre-release
          - release
        default: build

permissions: {}

jobs:
  ci:
    name: CI
    permissions:
      contents: read
      packages: write
      id-token: write
      attestations: write
      pull-requests: write
    uses: ./.github/workflows/ci.yml
    with:
      release_branch: master   # must match the branch above
      mode: ${{ inputs.mode || 'build' }}
      macos: ${{ github.event_name != 'pull_request' }}

  release:
    name: Release
    needs: ci
    if: ${{ github.ref == 'refs/heads/master' && (inputs.mode == 'release' || inputs.mode == 'pre-release') }}
    permissions:
      contents: write
      id-token: write
      attestations: write
      pages: write
    uses: ./.github/workflows/release.yml
    with:
      base_tag: ${{ needs.ci.outputs.base_tag }}
      version: ${{ needs.ci.outputs.version }}
      release: true
      pre_release: ${{ inputs.mode == 'pre-release' }}
```

Replace `master` with your actual default branch everywhere (in `on.push.branches`, `on.pull_request.branches`, `release_branch`, and `if`).

### 2. Customize behavior (optional)

- **No releases from the fork**  
  Don’t run with mode `release` / `pre-release`, or remove/disable the `release` job in your fork’s workflow. You can still use `build` and `pre-release` for testing.

- **Release but no PyPI**  
  In the fork’s repo variables, either leave `PYPI_PUBLISH` unset or set it to something other than `'true'`. The release job will create the GitHub Release but skip PyPI (see `release.yml`).

- **Different images**  
  Set the repository variable `DOCKER_IMAGES`, or change `.github/vars/default.docker.json` in your fork.

- **Different platforms**  
  Change the jobs in `ci.yml` in your fork.

- **Version calculation**  
  `calculate-version.sh` uses `release_branch` to decide release vs dev versions. Passing your default branch as `release_branch` (as in the example) keeps behavior consistent.

### 3. Summary

| Goal | Action |
|------|--------|
| Run CI on fork’s default branch | Use the trigger files if the branch is `main`, else add a workflow like `ci_fork.yml` with your branch. |
| Use same builds/tests/release flow | Call `ci.yml` with `release_branch` set to your default branch. |
| Have cache saved on your main branch | Set your development/release branch as the repo’s **default branch** (Settings → General → Default branch). See [Caching](#caching). |
| Disable publishing | Avoid `release`/`pre-release` mode or set `PYPI_PUBLISH != true`. |
| Customize images | Set `DOCKER_IMAGES` or edit `.github/vars/default.docker.json` in the fork. |

No changes to the reusable workflows (`ci.yml`, `release.yml`, etc.) or scripts are required for a typical fork; only the triggers (and optionally repo variables) need to reflect your branch and preferences.
