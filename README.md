# DevWorkspace Auto Validation

Automated validation tool for testing DevWorkspace instances on OpenShift clusters. Tests container image compatibility with devfiles across three editor scenarios: SSHD, JetBrains IDEA, and VSCode.

## Commands

### Running Tests

```bash
# Basic validation (uses small lists - images/images.txt and devfiles/devfiles.txt)
./dw-auto-validate.sh

# Verbose mode - shows detailed output
./dw-auto-validate.sh -v

# Full test matrix (uses *-full.txt files - all images, all devfiles. Takes significant time to complete!)
./dw-auto-validate.sh -f

# Debug mode - verbose + runs only first test + no cleanup
./dw-auto-validate.sh -d

# Skip interactive scenario choice (valid values: sshd, jetbrains, vscode)
./dw-auto-validate.sh -s vscode

# Test a che-code PR image (from che-incubator/che-code), '-s vscode' is required
./dw-auto-validate.sh -s vscode -p 123

# Test a JetBrains PR image (from che-incubator/jetbrains-ide-dev-server), '-s jetbrains' is required
./dw-auto-validate.sh -s jetbrains -p 123

# Test a custom editor image (-s is required)
./dw-auto-validate.sh -s vscode -i quay.io/redhat-user-workloads/devspaces-tenant/devspaces/code-rhel9:3.29

# Help
./dw-auto-validate.sh -h
```

### Verify Images

```bash
# Check all images in images-full.txt are accessible via skopeo
./verify_images.sh
```

## Dependencies

- `oc` - OpenShift CLI
- `jq` - JSON processor
- `curl` - HTTP client (for fetching devfiles)
- `skopeo` - Container image inspector (required for `verify_images.sh`, and by `dw-auto-validate.sh` when using `-p` or `-i`)

## Architecture

### Main Script Flow (dw-auto-validate.sh)

1. **Prerequisites Check**: Validates `oc`, `jq` (and `skopeo` when using `-p` or `-i`) installation, failing if any is missing. Inspects the override image (`-p` PR image or `-i` custom image) with `skopeo`, failing if it cannot be found. Checks cluster login (prompts for web login if needed)
2. **Scenario Selection**: Interactive prompt to choose scenario (1=sshd, 2=jetbrains, 3=vscode), skipped when `-s` is given (mandatory with `-p`/`-i`)
3. **Settings Loading**: Sources `settings/settings-<SCENARIO>.env` to load configuration and validation function
4. **Test Execution**:
   - Starts timer
   - Iterates through devfiles × images matrix
   - For each combination: creates DevWorkspace, waits for Running state, validates, records results
   - Failed combinations are retried (see [Retries](#retries))
   - If the cluster session is lost (`Unauthorized` / token expired), the remaining tests are aborted
5. **Cleanup**: Deletes DevWorkspace and temporary files (skipped in debug mode)
6. **Summary Report**: Shows test counts, success/failure/excluded, elapsed time, and lists failed tests. The script exits with code `1` if any non-excluded test failed or the run was aborted because the cluster session was lost, `0` otherwise

### Retries

Each devfile × image combination is retried when the DevWorkspace fails to start (`Failed` state or timeout) or when `validate_devworkspace()` fails, so intermittent failures don't fail the whole run.

- `MAX_RETRIES` environment variable sets the number of retries (default `2`, i.e. up to 3 attempts). Example: `MAX_RETRIES=0 ./dw-auto-validate.sh -s vscode` disables retries
- Images matching `EXCLUDED_IMAGE_PATTERNS` are never retried, since they're expected to fail
- `cleanup_test()` runs between attempts so each retry starts from a stopped/deleted DevWorkspace
- A test passing on retry is reported as `PASSED ✅ (after N retries)`; a test failing on every attempt is reported as `FAILED ❌ after N attempts`

### Session Loss Detection

If `oc apply` output reports `Unauthorized` or `must be logged in to the server` (see `is_auth_lost()`), the script stops immediately instead of retrying or failing every remaining test, prints `Run aborted early` in the summary, and exits with code `1`.

### Command-Line Flags

- `-v`: Verbose mode - enables `log()` output, shows detailed progress
- `-f`: Full mode - uses `images/images-full.txt` and `devfiles/devfiles-full.txt` instead of their default counterparts
- `-d`: Debug mode - enables verbose output, runs only first test, skips cleanup (shows skipped resources)
- `-s <scenario>`: Skip interactive scenario prompt by specifying the scenario directly (`sshd`, `jetbrains`, or `vscode`)
- `-p <PR_NUMBER>`: Test an editor PR image — downloads the editor definition, replaces the editor image with the PR image (`quay.io/che-incubator-pull-requests/che-code:pr-<PR_NUMBER>-amd64` for `vscode`, `quay.io/che-incubator-pull-requests/che-idea-dev-server:pr-<PR_NUMBER>` for `jetbrains`), and creates a DevWorkspaceTemplate (`che-code-pr-<PR_NUMBER>`) to use it. Requires `-s vscode` or `-s jetbrains`
- `-i <IMAGE>`: Test a custom editor image — same mechanism as `-p` but with an arbitrary image reference, using a DevWorkspaceTemplate named `che-code-custom`. Requires `-s`
- `-p` and `-i` are mutually exclusive
- `-h`: Help - displays usage information

**Debug mode specifics**: Sets `DEBUG=1`, `FULL=0`, `VERBOSE=1`, runs only the first test iteration (inner image loop uses `[[ ${DEBUG} -eq 1 && ${total_count} == 1 ]] && continue`, outer devfile loop uses `[[ ${DEBUG} -eq 1 && ${total_count} -ge 1 ]] && break`), skips cleanup to allow resource inspection.

### Scenarios

Each scenario in `settings/settings-<SCENARIO>.env` exports:

- `TIMEOUT`: Seconds to wait for DevWorkspace to reach 'Running' state
- `DEVWORKSPACE_NAME`: Name for the DevWorkspace instance (e.g., 'sshd-test', 'jetbrains-idea-test', 'vscode-test')
- `PROJECT_URL`: Git repository URL (must include surrounding double quotes)
- `EDITOR_DEFINITION`: URL to the editor definition YAML
- `EDITOR_COMPONENT_NAME`: Component name in the editor definition that contains the editor image (used by `-i`/`-p` to replace the correct image)
- `EXCLUDED_IMAGE_PATTERNS`: Array of Posix Extended Regular Expressions for images excluded from failure counts
- `IDE_STATUS_TIMEOUT` (jetbrains only; default 120; overall budget to wait for a non-empty joinLink; env-overridable)
- `IDE_STATUS_EXEC_TIMEOUT` (jetbrains only; default 15; per-exec probe bound enforced by the script watchdog; env-overridable)
- `validate_devworkspace()`: Function that evaluates whether the DevWorkspace is valid (scenario-specific checks)

#### Scenario Validation

Each scenario defines its own `validate_devworkspace()` function with checks tailored to its editor:

| Scenario | Timeout | Validation Checks | Editor Component |
|----------|---------|-------------------|------------------|
| sshd | 60s | HTTP 200 on port 3400 via `oc exec` curl (`-m 5`), then `/tmp/sshd.log` for `Server listening on`; if `/tmp/sshd.log` cannot be read, reads `/tmp/poststart-stdout.txt` + `/tmp/poststart-stderr.txt` and logs `/proc/net/tcp{,6}` decoded by `proc_tcp` for socket diagnostics | che-code-sshd-page |
| jetbrains | 120s | HTTP 200 on port 3400 via `oc exec` curl (`-m 5`) as a fast pre-gate, then the same in-container `remote-dev-server.sh status` probe the JetBrains Gateway plugin runs (via `oc exec`) — waits for a non-empty `joinLink` (`IDE_STATUS_TIMEOUT`=120s default, `IDE_STATUS_EXEC_TIMEOUT`=15s default; see *Implementation Details*) | editor-injector |
| vscode | 120s | HTTP 200 on port 3100 via `oc exec` curl (`-m 5`), dumps `/checode/entrypoint-logs.txt` on failure | che-code-injector |

All scenarios use `oc exec` with in-pod `curl` for validation (no port-forwarding); the jetbrains scenario additionally runs the in-container `remote-dev-server.sh status` command. `validate_devworkspace()` takes no arguments — it uses global variables set by the main loop.

### DevWorkspace Generation

Uses `devworkspace-template.yaml` as base. The template uses ephemeral storage (`controller.devfile.io/storage-type: ephemeral`) to avoid PVC provisioning overhead during tests.

Substitutions are performed in two stages:

**Stage 1** - Metadata, devfile, and projects injection:
```bash
cat devworkspace-template.yaml | sed \
  -e "/DEVFILE/r ${TMP_DEVFILE}" \       # Inject devfile content
  -e '/DEVFILE/ d' \                     # Remove DEVFILE placeholder
  -e "/PROJECTS/r ${TMP_PROJECTS}" \     # Inject projects block
  -e '/PROJECTS/ d' \                   # Remove PROJECTS placeholder
  -e "s|DEVWORKSPACE_NAME|...|" \
  -e "s|DEVWORKSPACE_NS|...|" \
  -e "${EDITOR_SED_EXPR}" \             # Editor definition (uri or kubernetes ref)
  -e "s|PROJECT_URL|...|"
```

**Stage 2** - Image override:
```bash
eval "sed \"s|image: .*|image: ${image}|\" > ${TMP_DEVWORKSPACE}"
```

The two-stage approach ensures devfile content is injected before image replacement.

**Devfile fetch**: Each devfile URL is fetched with `curl` and the HTTP status code is checked. If the fetch fails (non-200), the devfile is skipped and recorded as a failure.

**Projects handling**: If the devfile contains `starterProjects`, those are extracted and converted into a `projects:` block. Otherwise, the scenario's `PROJECT_URL` is used as a fallback sample project.

**Editor contribution**: When using `-p` or `-i` (override image), the editor contribution switches from `uri:` to `kubernetes: name:` referencing the applied DevWorkspaceTemplate.

### DevWorkspace Lifecycle Management

After each test, `cleanup_test()` handles the workspace depending on its current state:

- **Running / Starting**: Gracefully stops by patching `spec.started: false` and waiting up to `TIMEOUT/4` seconds for `Stopped` state.
- **Failed**: Force-deletes the workspace (`oc delete dw`) and waits for all associated pods to terminate before returning. This prevents stale pods from interfering with the next test's pod resolution.
- **Stopped / not found**: No action needed.
- **Debug mode**: `cleanup_test()` is skipped entirely to allow resource inspection.

`cleanup_test()` runs after every test iteration (both pass and fail paths), not just at the end of the suite.

At the end of the suite, `cleanup_suite()` deletes the DevWorkspace, any override DevWorkspaceTemplate, and temporary files (skipped in debug mode).

The wait loop detects both `Running` and `Failed` states, breaking early on failure instead of waiting for the full timeout. When a DevWorkspace fails to start, the script logs the failure reason from `.status.message`.

### Logging and Output Control

All output is captured to a temporary log file (created with `mktemp "${TMPDIR:-/tmp}/dw-auto-validate-XXXXXX"`; the template must end in `X`s for BSD/macOS `mktemp`). The resolved path is printed at the start and end of every run.

- `log()`: Always writes to the log file. Only prints to the console when `VERBOSE=1` (set by `-v` or `-d` flags).
  - `log -f`: Forces output to the console regardless of verbose mode (used for test results, status messages, and the summary).
  - Supports `-n` for no-newline output (progress dots).
- `run_cmd()`: Executes external commands (`oc`, `skopeo`) with output captured to the log file. In verbose mode, output is also shown on the console via `tee`.
- `start_spin` / `stop_spin`: In non-verbose mode, a console spinner shows the current test (`TEST [n/total]`) and its step (initializing, waiting for pod status, validating, stopping, cleaning up). Disabled in verbose mode.

### Timing

Tracks test execution time using bash's `$SECONDS` variable:
- `START_TIME=$SECONDS` captured before test loop
- `ELAPSED_TIME=$((SECONDS - START_TIME))` calculated after cleanup
- Displayed in purple in summary as `Xm Ys` or `Xh Ym Zs` when duration exceeds 1 hour

## File Structure

```
settings/
  settings-sshd.env       # SSHD scenario: timeout=60s, port 3400
  settings-jetbrains.env  # JetBrains scenario: timeout=120s, port 3400
  settings-vscode.env     # VSCode scenario: timeout=120s, port 3100

images/
  images.txt              # Default test list (UDI images: ubi8, ubi9, ubi10)
  images-full.txt         # Complete test matrix (219 images including UDI, base-developer-image, and UBI 8/9/10 variants)
  images-simple.txt       # Intermediate list (38 images) for quicker validation; not referenced by the script (the CI workflow copies it over images.txt)

devfiles/
  devfiles.txt            # Default test list (nodejs, go, php-laravel, python, java-maven)
  devfiles-full.txt       # Complete devfile list (30 devfiles from devfile registry including java-maven, ollama, openclaw, picoclaw, zeroclaw)

samples/
  samples.txt             # Sample project URLs (currently unused)
  samples-full.txt        # Extended sample project list (currently unused)

devworkspace-template.yaml  # Base template with placeholders (ephemeral storage)
dw-auto-validate.sh        # Main validation orchestrator
verify_images.sh           # Skopeo-based image accessibility checker
```

## Implementation Details

### Validation Function

Each scenario defines its own `validate_devworkspace()` function in its settings file. All scenarios call `resolve_devworkspace_pod()` to set `podName` and `mainContainerName` globals, then perform scenario-specific checks (landing page HTTP check, log file scraping, or both).

The jetbrains scenario uses the landing-page check as a fast pre-gate (the pre-gate exec is also routed through the same script watchdog, so the whole scenario wait is bounded) and then runs the same `remote-dev-server.sh status` probe as the JetBrains Gateway plugin. It resolves the container that exposes the `idea-server` port and fails the validation if no such container exists (there is deliberately no fallback container, to avoid a false pass). It polls for a non-empty `joinLink` in the status output for up to `IDE_STATUS_TIMEOUT` seconds (default `120`); each probe's timeout is derived from the remaining budget (capped by `IDE_STATUS_EXEC_TIMEOUT`, default `15` seconds), so the overall wait is bounded. Each status-probe `oc exec` (and the diagnostic tail) is bounded by a hard, script-enforced per-exec timeout implemented by killing the local `oc` process (escalating from SIGTERM to SIGKILL); `oc`'s `--request-timeout` flag is only passed as a secondary measure because it does not bound an already-established exec stream (verified live — an exec of `sleep 60` with `--request-timeout=5s` still ran ~61s). Both the status check and the landing-page check dump the last 50 lines of `/idea-server/std.out` as failure diagnostics. In verbose mode the raw status JSON is also logged on success (with `joinLink` redacted); by default only the one-line summary is printed (appVersion, runtimeVersion, projects count). In `-d` debug mode the full joinLink is printed (the workspace is kept, so the link stays valid for manual testing); otherwise it is redacted in the log.

`resolve_devworkspace_pod()` finds the pod by DevWorkspace label (filtering for `status.phase=Running` to exclude terminating pods) and selects the main container from pod status, filtering out containers whose name starts with `che-`.

### Variable Quoting Requirements

`PROJECT_URL` must include its own quotes: `export PROJECT_URL='"https://..."'`

This is because the sed substitution inserts the value directly into YAML:
```yaml
git:
  remotes:
    origin: PROJECT_URL  # becomes: origin: "https://..."
```

### Common DevWorkspace Patterns

**Waiting for Running or Failed state**:
```bash
state=""
count=0
while [ "${state}" != "Running" ] && [ "${state}" != "Failed" ] && [ ${count} -lt ${TIMEOUT} ]; do
  state=$(oc get dw ${DEVWORKSPACE_NAME} -o 'jsonpath={.status.phase}')
  sleep 1s
  count=$((count+1))
done
```

The loop exits early on `Failed` state, avoiding unnecessary waits for workspaces that will never start.

**Finding pod by DevWorkspace label** (filtered to Running pods only):
```bash
podNameAndDWName=$(oc get pods --field-selector=status.phase=Running -o 'jsonpath={range .items[*]}{.metadata.name}{","}{.metadata.labels.controller\.devfile\.io/devworkspace_name}{"\n"}{end}')
podName=$(echo "${podNameAndDWName}" | grep ${DEVWORKSPACE_NAME} | head -1 | cut -d, -f1)
```

**Getting main container name** (from pod status, excluding `che-*` containers):
```bash
mainContainerName=$(oc get pod "${podName}" -o json | jq -r '[.status.containerStatuses[] | select(.state.running and (.name | test("^che-") | not))] | first | .name // empty')
```

### Adding a New Scenario

1. Create `settings/settings-<name>.env`
2. Export required variables: `TIMEOUT`, `DEVWORKSPACE_NAME`, `PROJECT_URL`, `EDITOR_DEFINITION`, `EDITOR_COMPONENT_NAME`, `EXCLUDED_IMAGE_PATTERNS`
3. Define a `validate_devworkspace()` function with scenario-specific validation checks
4. Update scenario selection in dw-auto-validate.sh (add option, update prompts and `-s` validation)
