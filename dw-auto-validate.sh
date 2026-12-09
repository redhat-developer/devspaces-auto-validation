#! /bin/bash
VERBOSE=0
FULL=0
DEBUG=0
SCENARIO=""
PR_NUMBER=""
CUSTOM_IMAGE=""

# colors for fun
RED='\033[1;91m'
GREEN='\033[1;92m'
YELLOW='\033[1;93m'
BLUE='\033[1;94m'
PURPLE='\033[1;95m'
NC='\033[0m' # No Color

# Log file: always captures verbose-level output
LOG_FILE=$(mktemp /tmp/dw-auto-validate-XXXXXX.log)
STRIP_ANSI='s/\x1b\[[0-9;]*m//g'

# -f flag forces output to console regardless of verbose mode
log() {
  local force=0
  if [ "$1" = "-f" ]; then
    force=1
    shift
  fi
  if [ ${VERBOSE} -eq 1 ] || [ ${force} -eq 1 ]; then
    echo -e "${@}"
  fi
  echo -e "${@}" | sed "${STRIP_ANSI}" >> "${LOG_FILE}"
}

run_cmd() {
  if [ ${VERBOSE} -eq 1 ]; then
    "$@" 2>&1 | tee >(sed "${STRIP_ANSI}" >> "${LOG_FILE}")
    return "${PIPESTATUS[0]}"
  else
    "$@" 2>&1 | sed "${STRIP_ANSI}" >> "${LOG_FILE}"
    return "${PIPESTATUS[0]}"
  fi
}

SPINNER_CHARS='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
SPINNER_PID=""
SPINNER_MSG_FILE=$(mktemp /tmp/spinner-msg-XXXXXX)
TEST_LABEL=""

start_spin() {
  [ ${VERBOSE} -eq 1 ] && return
  echo "${1}" > "${SPINNER_MSG_FILE}"
  if [ -n "${SPINNER_PID}" ] && kill -0 "${SPINNER_PID}" 2>/dev/null; then
    return
  fi
  (
    # Background jobs start with SIGINT ignored in a non-interactive shell, so
    # reset it in order to stop the spinner when the user presses Ctrl+C.
    trap - INT
    trap 'exit 0' INT TERM
    local idx=0
    while true; do
      local msg
      msg=$(cat "${SPINNER_MSG_FILE}" 2>/dev/null)
      printf "\r\033[K%s %s — %s " "${SPINNER_CHARS:idx:1}" "${TEST_LABEL}" "${msg}"
      idx=$(( (idx + 1) % ${#SPINNER_CHARS} ))
      sleep 0.1
    done
  ) &
  SPINNER_PID=$!
}

stop_spin() {
  if [ -n "${SPINNER_PID}" ]; then
    kill "${SPINNER_PID}" 2>/dev/null
    wait "${SPINNER_PID}" 2>/dev/null
    printf "\r\033[K"
    SPINNER_PID=""
  fi
}

# Make sure the spinner is stopped when the user interrupts the script;
# otherwise it keeps running in the background and keeps writing to the terminal.
cleanup() {
  stop_spin
  trap - INT TERM
  exit 130
}
trap cleanup INT TERM


#################################
# Parameters for fun or experts #
#################################

while getopts "vfdhs:p:i:" o; do
  case "${o}" in
    v)
    VERBOSE=1
    log -f "Using verbose mode."
    ;;
    f)
    FULL=1
    log -f "Using full test matrix. ${YELLOW}WARNING${NC} - Can take a long time to complete."
    ;;
    d)
    DEBUG=1
    FULL=0
    VERBOSE=1
    log -f "Using verbose mode AND do not clean resource. ${YELLOW}WARNING${NC} - This mode uses only the first item of the test matrix."
    ;;
    s)
    SCENARIO="${OPTARG}"
    if [[ ! "${SCENARIO}" =~ ^(sshd|jetbrains|vscode)$ ]]; then
      log -f "${RED}Error:${NC} Invalid scenario '${SCENARIO}'. Valid options are: sshd, jetbrains, vscode." >&2
      exit 1
    fi
    log -f "Using '${SCENARIO}' scenario."
    ;;
    p)
    PR_NUMBER="${OPTARG}"
    if [[ ! "${PR_NUMBER}" =~ ^[0-9]+$ ]]; then
      log -f "${RED}Error:${NC} PR number must be a positive integer." >&2
      exit 1
    fi
    ;;
    i)
    CUSTOM_IMAGE="${OPTARG}"
    log -f "Using custom editor image: ${CUSTOM_IMAGE}"
    ;;
    h)
    echo -e "Usage: $0 [OPTIONS]\n"
    echo -e "Options:"
    echo -e "  -v\t\t\tVerbose mode"
    echo -e "  -d\t\t\tDebug mode (verbose + keep resources, single test only)"
    echo -e "  -f\t\t\tFull test matrix (all images)"
    echo -e "  -s <scenario>\t\tSkip scenario prompt (sshd|jetbrains|vscode)"
    echo -e "  -p <PR_NUMBER>\tTest an editor PR image (requires -s vscode|jetbrains)"
    echo -e "  -i <IMAGE>\t\tTest a custom editor image (requires -s vscode|jetbrains|sshd)"
    echo -e "  -h\t\t\tShow this help message"
    echo -e "\n-p and -i are mutually exclusive."
    exit 0
    ;;
    \?)
    log -f "Invalid option: -$OPTARG"
    ;;
  esac
done

# Validate option combinations
#   -s <scenario>                  -> main editor definition
#   -s <vscode|jetbrains> -p <pr>  -> PR editor image
#   -s <scenario> -i <image>       -> custom editor image
# -p and -i are mutually exclusive
if [ -n "${PR_NUMBER}" ] && [ -n "${CUSTOM_IMAGE}" ]; then
  log -f "${RED}Error:${NC} -p and -i options are mutually exclusive." >&2
  exit 1
fi

# -s is required with -p or -i, so the override image matches the intended scenario
if { [ -n "${PR_NUMBER}" ] || [ -n "${CUSTOM_IMAGE}" ]; } && [ -z "${SCENARIO}" ]; then
  log -f "${RED}Error:${NC} -s <scenario> is required when using -p or -i." >&2
  exit 1
fi

# PR images only exist for vscode (che-code) and jetbrains (jetbrains-ide-dev-server)
if [ -n "${PR_NUMBER}" ] && [ "${SCENARIO}" == "sshd" ]; then
  log -f "${RED}Error:${NC} -p is only supported with the 'vscode' or 'jetbrains' scenarios." >&2
  exit 1
fi

####################
# Common Functions #
####################

# Resolves the pod name and main container name for the current DevWorkspace.
# Sets global variables: podName, mainContainerName
# Returns 1 if pod or container cannot be found.
resolve_devworkspace_pod() {
  podNameAndDWName=$(oc get pods --field-selector=status.phase=Running -o 'jsonpath={range .items[*]}{.metadata.name}{","}{.metadata.labels.controller\.devfile\.io/devworkspace_name}{"\n"}{end}')
  log "${YELLOW}podNameAndDWName: \n${NC}${podNameAndDWName}"
  podName=$(echo "${podNameAndDWName}" | grep ${DEVWORKSPACE_NAME} | head -1 | cut -d, -f1)
  log "${YELLOW}podName: \n${NC}${podName}"
  mainContainerName=$(oc get pod "${podName}" -o json | jq -r '[.status.containerStatuses[] | select(.state.running and (.name | test("^che-") | not))] | first | .name // empty')
  log "${YELLOW}mainContainerName: \n${NC}${mainContainerName}"
  if [ -z "${podName}" ] || [ -z "${mainContainerName}" ]; then
    log "Could not find pod/container matching ${DEVWORKSPACE_NAME}"
    return 1
  fi
  log "${GREEN}Found ${YELLOW}${mainContainerName}${NC} container in ${YELLOW}${podName}${NC} pod"
  return 0
}

# Stops or deletes the current DevWorkspace to prepare for the next test.
cleanup_test() {
  [ ${DEBUG} -eq 1 ] && log "\n${YELLOW}Debug mode:${NC} Skipping test cleanup, DevWorkspace (${DEVWORKSPACE_NAME}) not deleted." && return 0
  current_phase=$(oc get dw ${DEVWORKSPACE_NAME} -o 'jsonpath={.status.phase}' 2>/dev/null)
  if [ "${current_phase}" == "Failed" ]; then
    log -n "Force-deleting ${DEVWORKSPACE_NAME} (Failed state) "
    start_spin "Cleaning up..."
    oc delete dw ${DEVWORKSPACE_NAME} &>/dev/null
    # wait for pods to fully terminate before next test
    while oc get pods -l "controller.devfile.io/devworkspace_name=${DEVWORKSPACE_NAME}" --no-headers 2>/dev/null | grep -q .; do
      sleep 1s
      log -n "."
    done
    stop_spin
    log "\n${GREEN}deleted.${NC}"
  elif [ "${current_phase}" == "Running" ] || [ "${current_phase}" == "Starting" ]; then
    run_cmd oc patch dw "${DEVWORKSPACE_NAME}" --type merge -p '{"spec":{"started":false}}'
    log -n "Stopping ${DEVWORKSPACE_NAME} ."
    start_spin "Stopping..."
    stop_count=0
    stop_timeout=$((TIMEOUT / 4))
    while [ "$(oc get dw ${DEVWORKSPACE_NAME} -o 'jsonpath={.status.phase}' 2>/dev/null)" != "Stopped" ] && [ ${stop_count} -lt ${stop_timeout} ]; do
      sleep 1s
      log -n "."
      stop_count=$((stop_count+1))
    done
    stop_spin
    if [ ${stop_count} -ge ${stop_timeout} ]; then
      log "\n${YELLOW}${DEVWORKSPACE_NAME} failed to stop (timed out after ${stop_timeout}s)${NC}"
    fi
    log "\n${GREEN}stopped.${NC}"
  fi
}

shouldExclude() {
  for imagePattern in "${EXCLUDED_IMAGE_PATTERNS[@]}"; do
    if [[ ${1} =~ ${imagePattern} ]]; then
      return 0
    fi
  done
  return 1
}

# Detects whether a command's output indicates the cluster session has been
# lost (token expired / Unauthorized). Returns 0 (true) when it has.
is_auth_lost() {
  echo "${1}" | grep -qiE "Unauthorized|must be logged in to the server"
}

########
# Main #
########

# oc must be installed
log -f "\n${BLUE}Checking oc installation...${NC}"
log "Executing 'which oc'..."
if ! [ -x "$(command -v oc)" ]; then
  log -f "${RED}Error:${NC} oc is not installed. Please install oc CLI. You can find a getting started guide here: https://docs.redhat.com/en/documentation/openshift_container_platform/latest/html/cli_tools/openshift-cli-oc" >&2
  exit 1
else
  log -f "${GREEN}Ok!${NC}"
fi

# jq must be installed
log -f "\n${BLUE}Checking jq installation...${NC}"
log "Executing 'which jq'..."
if ! [ -x "$(command -v jq)" ]; then
  log -f "${RED}Error:${NC} jq is not installed. Please install jq package." >&2
  exit 1
else
  log -f "${GREEN}Ok!${NC}"
fi

# skopeo must be installed when using an override image (-p or -i)
if [ -n "${PR_NUMBER}" ] || [ -n "${CUSTOM_IMAGE}" ]; then
  log -f "\n${BLUE}Checking skopeo installation...${NC}"
  log "Executing 'which skopeo'..."
  if ! [ -x "$(command -v skopeo)" ]; then
    log -f "${RED}Error:${NC} skopeo is not installed. Please install skopeo package." >&2
    exit 1
  else
    log -f "${GREEN}Ok!${NC}"
  fi
fi

OVERRIDE_IMAGE=""
if [ -n "${CUSTOM_IMAGE}" ]; then
  log -f "\n${BLUE}Checking custom image...${NC}"
  log "Executing 'skopeo inspect'..."
  run_cmd skopeo inspect --no-tags --retry-times 2 --override-arch amd64 --override-os linux "docker://${CUSTOM_IMAGE}"
  if [ $? -ne 0 ]; then
    log -f "${RED}Error:${NC} Could not verify custom image '${CUSTOM_IMAGE}'. Verify URL." >&2
    exit 1
  else
    log -f "${GREEN}Ok!${NC}"
    OVERRIDE_IMAGE="${CUSTOM_IMAGE}"
  fi
fi

# Choose scenario
if [ -z "${SCENARIO}" ]; then
  log -f "\n${BLUE}Choose the dedicated scenario to run the validation test suite.${NC}\n1-sshd\n2-jetbrains\n3-vscode"
  while true; do
    read -rp "(1/2/3)? : " scenario
    case $scenario in
      1 ) SCENARIO=sshd; break;;
      2 ) SCENARIO=jetbrains; break;;
      3 ) SCENARIO=vscode; break;;
      * ) echo "Please answer 1 or 2 or 3";;
    esac
  done
fi

# Read values from scenario's setting
# shellcheck source=settings/settings-vscode.env
. settings/settings-"${SCENARIO}".env

# Resolve PR image now that scenario is known
if [ -n "${PR_NUMBER}" ]; then
  if [ "${SCENARIO}" == "jetbrains" ]; then
    PR_IMAGE="quay.io/che-incubator-pull-requests/che-idea-dev-server:pr-${PR_NUMBER}"
  else
    PR_IMAGE="quay.io/che-incubator-pull-requests/che-code:pr-${PR_NUMBER}-amd64"
  fi
  log -f "Using ${EDITOR_NAME} image from PR #${PR_NUMBER}."
  log -f "\n${BLUE}Checking PR image...${NC}"
  log "Executing 'skopeo inspect'..."
  run_cmd skopeo inspect --no-tags --retry-times 2 --override-arch amd64 --override-os linux "docker://${PR_IMAGE}"
  if [ $? -ne 0 ]; then
    log -f "${RED}Error:${NC} PR image '${PR_IMAGE}' not found. Make sure the GitHub Action has published the image." >&2
    exit 1
  fi
  log -f "${GREEN}Ok!${NC}"
  OVERRIDE_IMAGE="${PR_IMAGE}"
fi

# You must be logged into your OpenShift Cluster
log -f "\n${BLUE}Checking cluster connection...${NC}"
log "Executing 'oc whoami'..."
current_cluster=$(oc config current-context)
run_cmd oc whoami --insecure-skip-tls-verify
if [ $? -eq 1 ]; then
  log -f "${YELLOW}Not connected.${NC} Do you want to login to current cluster? Current cluster is ${PURPLE}${current_cluster}.${NC}"
  while true; do
    read -rp "(y/n)? : " yn
    case $yn in
      [Yy]* ) oc login --web; break;;
      [Nn]* ) exit;;
      * ) echo "Please answer (Yy)es or (Nn)o.";;
    esac
  done
else
  log -f "${GREEN}Ok!${NC}\nUsing current context ${PURPLE}${current_cluster}${NC}"
fi

# user namespace where testing will occur
DEVWORKSPACE_NS=$(oc project -q)

# Override image mode: override the editor definition with a custom or PR image
EDITOR_DWT_NAME=""
if [ -n "${OVERRIDE_IMAGE}" ]; then
  log -f "\n${BLUE}Setting up editor definition from override image: ${OVERRIDE_IMAGE}${NC}"

  TMP_EDITOR_DEF=$(mktemp -t editor-def-XXX.yaml)
  curl -sL -o "${TMP_EDITOR_DEF}" "${EDITOR_DEFINITION}"

  sed -i.bak "/name: ${EDITOR_COMPONENT_NAME}/,/image:/ s|image:.*|image: ${OVERRIDE_IMAGE}|" "${TMP_EDITOR_DEF}" && rm -f "${TMP_EDITOR_DEF}.bak"

  if [ -n "${PR_NUMBER}" ]; then
    EDITOR_DWT_NAME="${EDITOR_NAME}-pr-${PR_NUMBER}"
  else
    EDITOR_DWT_NAME="${EDITOR_NAME}-custom"
  fi
  TMP_DWT=$(mktemp -t editor-dwt-XXX.yaml)
  cat > "${TMP_DWT}" <<DWTEOF
apiVersion: workspace.devfile.io/v1alpha2
kind: DevWorkspaceTemplate
metadata:
  name: ${EDITOR_DWT_NAME}
  namespace: ${DEVWORKSPACE_NS}
spec:
$(sed -n '/^commands:/,$ p' "${TMP_EDITOR_DEF}" | sed 's/^/  /')
DWTEOF

  log "Applying DevWorkspaceTemplate ${EDITOR_DWT_NAME}..."
  run_cmd oc apply -f "${TMP_DWT}"
  if [ $? -ne 0 ]; then
    log -f "${RED}Error:${NC} Failed to apply DevWorkspaceTemplate." >&2
    exit 1
  fi
  log -f "${GREEN}DevWorkspaceTemplate ${EDITOR_DWT_NAME} applied.${NC}"
fi

# Temporary storage for generated files
TMP_DEVFILE=$(mktemp -t devfile-"${SCENARIO}"-XXX.yaml)
TMP_DEVWORKSPACE=$(mktemp -t devworkspace-XXX.yaml)

# parsing images list
IMAGES_LIST=()
IMAGE_LIST_PATH=
if [ ${FULL} -eq 0 ]; then
  IMAGE_LIST_PATH="images/images.txt"
else
  IMAGE_LIST_PATH="images/images-full.txt"
fi

while IFS= read -r image; do
  # Skip empty lines
  [[ -z "$image" ]] && continue

  IMAGES_LIST+=("$image")

done < ${IMAGE_LIST_PATH}

# parsing devfiles list
DEVFILE_URL_LIST=()
DEVFILE_LIST_PATH=
if [ ${FULL} -eq 0 ]; then
  DEVFILE_LIST_PATH="devfiles/devfiles.txt"
else
  DEVFILE_LIST_PATH="devfiles/devfiles-full.txt"
fi

while IFS= read -r devfile; do
  # Skip empty lines
  [[ -z "$devfile" ]] && continue

  DEVFILE_URL_LIST+=("$devfile")

done < ${DEVFILE_LIST_PATH}

#Run the tests now that everything is set up
CURRENT_SERVER=$(oc whoami --show-server)
log -f "\n${BLUE}Running test scenario '${SCENARIO}' using ${DEVWORKSPACE_NAME} devworkspace in ${DEVWORKSPACE_NS} namespace against server ${CURRENT_SERVER}...${NC}"
log -f "Full logs can be found in: ${BLUE}${LOG_FILE}${NC}"

failed_test=()
success_count=0
total_count=0
AUTH_LOST=0

# Start timing
START_TIME=$SECONDS

if [ ${DEBUG} -eq 0 ]; then
  total_tests=$(( ${#DEVFILE_URL_LIST[@]} * ${#IMAGES_LIST[@]} ))
  log "Iterating over ${#DEVFILE_URL_LIST[@]} Devfiles and ${#IMAGES_LIST[@]} Images"
else
  total_tests=1
  log "${YELLOW}DEBUG MODE!${NC} Only first devfile and first image used."
fi

# echo numbers of tests that will be ran
log -f "${BLUE}There will be ${total_tests} tests performed in total.${NC}"

for devfile_url in "${DEVFILE_URL_LIST[@]}"; do
  http_code=$(curl -sL -o "${TMP_DEVFILE}" -w '%{http_code}' "${devfile_url}")
  if [ "${http_code}" != "200" ]; then
    echo "${devfile_url} — fetch failed (HTTP ${http_code}), skipping this devfile. Numbers might not be accurate. ❌"
    failed_test+=("Devfile '${devfile_url}' — fetch failed (HTTP ${http_code})")
    continue
  fi

  # Build the projects block: use the devfile's starterProjects if present,
  # otherwise fall back to the default sample project.
  # Must check before indenting the devfile.
  TMP_PROJECTS=$(mktemp -t projects-XXX.yaml)
  if grep -q '^starterProjects:' "${TMP_DEVFILE}"; then
    sed -n '/^starterProjects:/,/^[a-zA-Z]/{/^starterProjects:/p; /^  /p}' "${TMP_DEVFILE}" | \
    sed 's/^starterProjects:/projects:/' | \
    sed 's/^/    /' > "${TMP_PROJECTS}"

  else
    cat > "${TMP_PROJECTS}" <<'PROJEOF'
    projects:
      - name: project-sample
        git:
          remotes:
            origin: PROJECT_URL
PROJEOF
  fi

  sed -i.tmp 's/^/    /' "${TMP_DEVFILE}" && rm -f "${TMP_DEVFILE}.tmp"

  for image in "${IMAGES_LIST[@]}"; do
    #debug mode: stop after one iteration
    [[ ${DEBUG} -eq 1 && ${total_count} == 1 ]] && continue
    ((total_count++))
    TEST_LABEL="TEST [${total_count}/${total_tests}]"
    log "\n${BLUE}Begin test of ${devfile_url} with ${image}${NC}"
    start_spin "Initializing..."

    # Retry configuration: MAX_RETRIES can be set via environment variable
    # Default is 2 retries to handle intermittent failures
    MAX_RETRIES=${MAX_RETRIES:-2}

    # Don't retry excluded images since their failure is expected
    if shouldExclude "${image}"; then
      actual_max_retries=0
    else
      actual_max_retries=${MAX_RETRIES}
    fi

    retry_attempt=0
    test_passed=0

    # Retry loop: attempt test up to actual_max_retries + 1 times (initial attempt + retries)
    while [ ${retry_attempt} -le ${actual_max_retries} ] && [ ${test_passed} -eq 0 ]; do
      if [ ${retry_attempt} -gt 0 ]; then
        log "\n${YELLOW}Retry attempt ${retry_attempt}/${actual_max_retries} for ${devfile_url} with ${image}${NC}"
        start_spin "Retrying..."
      fi

      # Modify DevWorkspace template
      # Goal is to apply a devworkspace resource to the cluster,
      # with a replacement of the below placeholder in the template:
      # DEVWORKSPACE_NAME -> the devworksapce name in the setting
      # DEVWORKSPACE_NS -> the devworkspace namespace from current context
      # DEVFILE -> one of the devfile url in a list
      # PROJECT_URL -> one the project sample url in a list
      # EDITOR_DEFINITION -> the editor definition url
      # When using PR mode, replace uri with kubernetes reference; otherwise use uri
      if [ -n "${OVERRIDE_IMAGE}" ]; then
        EDITOR_SED_EXPR="s|uri: EDITOR_DEFINITION|kubernetes:\\
               name: ${EDITOR_DWT_NAME}|"
      else
        EDITOR_SED_EXPR="s|EDITOR_DEFINITION|${EDITOR_DEFINITION}|"
      fi
      cat devworkspace-template.yaml | \
      sed \
      -e "/DEVFILE/r ${TMP_DEVFILE}" \
      -e '/DEVFILE/ d' \
      -e "/PROJECTS/r ${TMP_PROJECTS}" \
      -e '/PROJECTS/ d' \
      -e "s|DEVWORKSPACE_NAME|${DEVWORKSPACE_NAME}|" \
      -e "s|DEVWORKSPACE_NS|${DEVWORKSPACE_NS}|" \
      -e "${EDITOR_SED_EXPR}" \
      -e "s|PROJECT_URL|${PROJECT_URL}|" | \
      # Modify the result (must be separate)
      # here is the replacement of the container image used in the devfile from an image in the list
      eval "sed \"s|image: .*|image: ${image}|\" > ${TMP_DEVWORKSPACE}"
      apply_output=$(oc apply -f "${TMP_DEVWORKSPACE}" 2>&1)
      [ ${VERBOSE} -eq 1 ] && echo -e "${apply_output}"
      echo -e "${apply_output}" | sed "${STRIP_ANSI}" >> "${LOG_FILE}"
      # Fail fast: if the cluster session has expired, every remaining test will
      # fail the same way. Abort the whole suite instead of grinding through them.
      if is_auth_lost "${apply_output}"; then
        stop_spin
        log -f "\n${RED}Error:${NC} Lost cluster session (Unauthorized / token expired). Aborting remaining tests. ⛔"
        AUTH_LOST=1
        break 2  # break out of both retry and image loops
      fi
      state=""
      log -n "Waiting for ${DEVWORKSPACE_NAME} to run ."
      count=0
      while [ "${state}" != "Running" ] && [ "${state}" != "Failed" ] && [ ${count} -lt ${TIMEOUT} ]; do
        state=$(oc get dw ${DEVWORKSPACE_NAME} -o 'jsonpath={.status.phase}')
        start_spin "Waiting for [Running] pod state... [Currently: ${state:-Pending}]"
        sleep 1s
        log -n "."
        count=$((count+1))
      done
      stop_spin

      # Check if workspace started successfully
      if [ "${state}" == "Running" ]; then
        log "\n${GREEN}${DEVWORKSPACE_NAME} is Running${NC}"

        # Validate the workspace
        log "Validating ${DEVWORKSPACE_NAME} .."
        start_spin "Validating..."
        validate_devworkspace
        validate_rc=$?

        if [ ${validate_rc} -eq 0 ]; then
          # Validation passed
          test_passed=1
          cleanup_test
          stop_spin
          if [ ${retry_attempt} -gt 0 ]; then
            log -f "TEST [${total_count}/${total_tests}] ${devfile_url} with ${image} PASSED ✅ (after ${retry_attempt} retries)"
          else
            log -f "TEST [${total_count}/${total_tests}] ${devfile_url} with ${image} PASSED ✅"
          fi
          ((success_count++))
        else
          # Validation failed
          stop_spin
          if [ ${retry_attempt} -lt ${actual_max_retries} ]; then
            log "\n${YELLOW}Validation failed, will retry...${NC}"
            cleanup_test
          else
            # Last attempt failed
            cleanup_test
            if shouldExclude "${image}"; then
              log -f "TEST [${total_count}/${total_tests}] ${devfile_url} with ${image} FAILED ❌ (EXCLUDED ↩️ ) after $((retry_attempt + 1)) attempts"
              excluded_test+=("Devfile '$devfile_url' using image '$image'")
            else
              log -f "TEST [${total_count}/${total_tests}] ${devfile_url} with ${image} FAILED ❌ after $((retry_attempt + 1)) attempts"
              failed_test+=("Devfile '$devfile_url' using image '$image'")
            fi
          fi
        fi
      else
        # Workspace failed to start
        if [ "${state}" == "Failed" ]; then
          dw_message=$(oc get dw ${DEVWORKSPACE_NAME} -o 'jsonpath={.status.message}' 2>/dev/null)
          log "\n${YELLOW}${DEVWORKSPACE_NAME} failed to start (state: Failed after ${count}s)${NC}"
          log "${RED}Reason: ${dw_message}${NC}"
        else
          log "\n${YELLOW}${DEVWORKSPACE_NAME} failed to start (timed out after ${TIMEOUT}s, last state: ${state})${NC}"
        fi

        if [ ${retry_attempt} -lt ${actual_max_retries} ]; then
          log "\n${YELLOW}Workspace failed to start, will retry...${NC}"
          cleanup_test
        else
          # Last attempt failed
          cleanup_test
          stop_spin
          if shouldExclude "${image}"; then
            log -f "TEST [${total_count}/${total_tests}] ${devfile_url} with ${image} FAILED ❌ (EXCLUDED ↩️ ) after $((retry_attempt + 1)) attempts"
            excluded_test+=("Devfile '$devfile_url' using image '$image'")
          else
            log -f "TEST [${total_count}/${total_tests}] ${devfile_url} with ${image} FAILED ❌ after $((retry_attempt + 1)) attempts"
            failed_test+=("Devfile '$devfile_url' using image '$image'")
          fi
        fi
      fi

      ((retry_attempt++))
    done # retry loop

    # If auth was lost, break out of image loop
    [[ ${AUTH_LOST} -eq 1 ]] && break

    sleep 1s
  done # image loop
  [[ ${AUTH_LOST} -eq 1 ]] && break
  [[ ${DEBUG} -eq 1 && ${total_count} -ge 1 ]] && break
done # devfile loop

# cleanup suite: delete remote resources and temporary files
cleanup_suite() {
  log -f "\n${BLUE}Cleaning up resources...${NC}"
  run_cmd oc delete dw "${DEVWORKSPACE_NAME}" 2>/dev/null
  if [ -n "${OVERRIDE_IMAGE}" ]; then
    run_cmd oc delete devworkspacetemplate "${EDITOR_DWT_NAME}"
  fi
  sleep 1s

  rm "$TMP_DEVFILE"
  rm "$TMP_PROJECTS"
  rm "$TMP_DEVWORKSPACE"
  if [ -n "${OVERRIDE_IMAGE}" ]; then
    rm "$TMP_EDITOR_DEF"
    rm "$TMP_DWT"
  fi
}

if [ ${DEBUG} -eq 0 ]; then
  cleanup_suite
else
  EXTRA_MSG=""
  [ -n "${OVERRIDE_IMAGE}" ] && EXTRA_MSG="\nTemporary editor definition file (${TMP_EDITOR_DEF}) not deleted\nTemporary devworkspace template file (${TMP_DWT}) not deleted\nRemote DevworkspaceTemplate (${EDITOR_DWT_NAME}) not deleted"
  log "\n${YELLOW}Debug mode:${NC}\nRemote Devworkspace (${DEVWORKSPACE_NAME}) not deleted${DWT_MSG}\nTemporary devfile file ($TMP_DEVFILE) not deleted\nTemporary devworkspace file ($TMP_DEVWORKSPACE) not deleted${EXTRA_MSG}\nPlease delete remote Devworkspace if not needed anymore."
fi

# Calculate elapsed time
ELAPSED_TIME=$((SECONDS - START_TIME))
ELAPSED_HOURS=$((ELAPSED_TIME / 3600))
ELAPSED_MIN=$(((ELAPSED_TIME % 3600) / 60))
ELAPSED_SEC=$((ELAPSED_TIME % 60))
if [ ${ELAPSED_HOURS} -gt 0 ]; then
  ELAPSED_DISPLAY="${ELAPSED_HOURS}h ${ELAPSED_MIN}m ${ELAPSED_SEC}s"
else
  ELAPSED_DISPLAY="${ELAPSED_MIN}m ${ELAPSED_SEC}s"
fi

log -f ""
log -f "======================"
log -f "Summary:"
log -f "  Total tests: ${BLUE}$total_count${NC} "
log -f "  Successful: ${GREEN}$success_count${NC}"
log -f "  Failed: ${RED}${#failed_test[@]}${NC}"
log -f "  Excluded: ${YELLOW}${#excluded_test[@]}${NC}"
log -f "  Elapsed time: ${PURPLE}${ELAPSED_DISPLAY}${NC}"
log -f "======================"

if [ ${#failed_test[@]} -gt 0 ]; then
  log -f ""
  log -f "Failed tests:"
  for tst in "${failed_test[@]}"; do
    log -f "  - $tst"
  done
fi

if [ ${AUTH_LOST} -eq 1 ]; then
  log -f ""
  log -f "${RED}Run aborted early:${NC} cluster session was lost (Unauthorized). Not all tests were executed."
fi

log -f ""
log -f "Log file: ${BLUE}${LOG_FILE}${NC}"

if [ ${#failed_test[@]} -gt 0 ] || [ ${AUTH_LOST} -eq 1 ]; then
  exit 1
fi
