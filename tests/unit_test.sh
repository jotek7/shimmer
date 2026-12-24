#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SHIMMER="${REPO_ROOT}/bin/shimmer"

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    fail "${msg} (expected '${expected}', got '${actual}')"
    return 1
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    fail "${msg} (missing '${needle}' in '${haystack}')"
    return 1
  fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    fail "${msg} (unexpected '${needle}' in '${haystack}')"
    return 1
  fi
}

# Create an isolated environment with a mock docker binary that records all calls.
setup_env() {
  TMP_DIR="$(mktemp -d)"
  MOCK_BIN="${TMP_DIR}/mock-bin"
  HOST_BIN="${TMP_DIR}/host-bin"
  MOCK_STATE="${TMP_DIR}/mock-state"
  MOCK_LOG="${TMP_DIR}/docker.log"
  export SHIMMER_HOME="${TMP_DIR}/shimmer-home"
  mkdir -p "${MOCK_BIN}" "${HOST_BIN}" "${MOCK_STATE}/images" "${MOCK_STATE}/containers"

  cat > "${MOCK_BIN}/docker" <<'EOF'
#!/bin/bash
set -euo pipefail

STATE="${MOCK_DOCKER_STATE}"
LOG="${MOCK_DOCKER_LOG}"

printf '%s\n' "$*" >> "${LOG}"

cmd="$1"
shift

case "${cmd}" in
  build)
    dockerfile="" tag="" context=""
    while (( $# > 0 )); do
      case "$1" in
        -f) dockerfile="$2"; shift 2 ;;
        -t) tag="$2"; shift 2 ;;
        --build-arg|--secret) shift 2 ;;
        *) context="$1"; shift ;;
      esac
    done
    # Extract LABEL shimmer.tools="..." from Dockerfile if present.
    tools="$(sed -n 's/^LABEL[[:space:]]\{1,\}shimmer\.tools="\([^"]*\)".*/\1/p' "${dockerfile}" | tail -n 1)"
    img_id="sha256:$(printf '%s:%s' "${dockerfile}" "$(cat "${dockerfile}")" | sha256sum | cut -c1-16)"
    safe_tag="${tag//[:\/]/_}"
    printf '%s\n' "${img_id}" > "${STATE}/images/${safe_tag}.id"
    printf '%s\n' "${tools}" > "${STATE}/images/${safe_tag}.tools"
    ;;
  image)
    sub="$1"; shift
    if [[ "${sub}" == "inspect" ]]; then
      fmt="" target=""
      while (( $# > 0 )); do
        case "$1" in
          -f) fmt="$2"; shift 2 ;;
          *) target="$1"; shift ;;
        esac
      done
      safe_target="${target//[:\/]/_}"
      [[ -f "${STATE}/images/${safe_target}.id" ]] || exit 1
      if [[ "${fmt}" == *"shimmer.tools"* ]]; then
        cat "${STATE}/images/${safe_target}.tools"
      else
        cat "${STATE}/images/${safe_target}.id"
      fi
    fi
    ;;
  run)
    name="" managed="" image=""
    while (( $# > 0 )); do
      case "$1" in
        -d) shift ;;
        --name) name="$2"; shift 2 ;;
        --label)
          if [[ "$2" == "shimmer.managed=true" ]]; then
            managed="true"
          fi
          shift 2
          ;;
        --entrypoint|--network|-v|-e) shift 2 ;;
        *)
          image="$1"
          break
          ;;
      esac
    done
    safe_img="${image//[:\/]/_}"
    img_id="$(cat "${STATE}/images/${safe_img}.id")"
    tools="$(cat "${STATE}/images/${safe_img}.tools")"
    printf '%s\n' "${img_id}" > "${STATE}/containers/${name}.image"
    printf '%s\n' "${managed}" > "${STATE}/containers/${name}.managed"
    printf '%s\n' "${tools}" > "${STATE}/containers/${name}.tools"
    printf 'running\n' > "${STATE}/containers/${name}.status"
    printf 'mock-container-id-%s\n' "${name}"
    ;;
  inspect)
    fmt="" target=""
    while (( $# > 0 )); do
      case "$1" in
        -f) fmt="$2"; shift 2 ;;
        *) target="$1"; shift ;;
      esac
    done
    [[ -f "${STATE}/containers/${target}.status" ]] || exit 1
    if [[ -z "${fmt}" ]]; then
      printf '{"Name":"%s"}\n' "${target}"
    elif [[ "${fmt}" == *"State.Running"* ]]; then
      if [[ "$(cat "${STATE}/containers/${target}.status")" == "running" ]]; then
        cat "${STATE}/containers/${target}.image"
      fi
    elif [[ "${fmt}" == *"State.Status"* ]]; then
      cat "${STATE}/containers/${target}.status"
    elif [[ "${fmt}" == *"shimmer.managed"* ]]; then
      cat "${STATE}/containers/${target}.managed"
    elif [[ "${fmt}" == *"shimmer.tools"* ]]; then
      cat "${STATE}/containers/${target}.tools"
    fi
    ;;
  rm)
    target="${@: -1}"
    rm -f "${STATE}/containers/${target}."*
    ;;
  exec)
    printf 'MOCK_EXEC:%s\n' "$*"
    if [[ ! -t 0 ]]; then
      cat
    fi
    ;;
  *)
    printf 'unexpected mock docker subcommand: %s\n' "${cmd}" >&2
    exit 99
    ;;
esac
EOF
  chmod +x "${MOCK_BIN}/docker"

  export MOCK_DOCKER_STATE="${MOCK_STATE}"
  export MOCK_DOCKER_LOG="${MOCK_LOG}"
  export ORIG_SYS_PATH="${PATH}"
  export PATH="${SHIMMER_HOME}/shims:${MOCK_BIN}:${HOST_BIN}:${ORIG_SYS_PATH}"
}

teardown_env() {
  export PATH="${ORIG_SYS_PATH}"
  rm -rf "${TMP_DIR}"
}

test_up_default_and_idempotency() {
  setup_env
  local proj="${TMP_DIR}/my-app"
  mkdir -p "${proj}"
  cat > "${proj}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="mytool psql"
EOF

  (
    cd "${proj}"
    HTTP_PROXY="http://proxy.local:8080" "${SHIMMER}" up
  )

  [[ -L "${SHIMMER_HOME}/shims/mytool" ]] || { fail "mytool shim missing"; teardown_env; return; }
  [[ -L "${SHIMMER_HOME}/shims/psql" ]] || { fail "psql shim missing"; teardown_env; return; }

  local log
  log="$(cat "${MOCK_LOG}")"
  assert_contains "${log}" "build -f ${proj}/Dockerfile" "build uses project Dockerfile"
  assert_contains "${log}" "--build-arg HTTP_PROXY=http://proxy.local:8080" "forwards non-empty proxy to build"
  assert_not_contains "${log}" "HTTPS_PROXY=" "does not pass unset proxy vars"
  assert_contains "${log}" "--label shimmer.managed=true" "marks container as managed"
  assert_contains "${log}" "-v ${proj}:${proj}" "mounts project directory at same path"
  assert_contains "${log}" "-e HOME=/tmp" "sets writable HOME"

  # Second 'up' with unchanged Dockerfile must not recreate the container.
  : > "${MOCK_LOG}"
  (cd "${proj}" && "${SHIMMER}" up)
  log="$(cat "${MOCK_LOG}")"
  assert_not_contains "${log}" "run -d" "idempotent up does not recreate container"

  teardown_env
  pass "up default Dockerfile and idempotency"
}

test_up_proxy_ca_secret() {
  setup_env
  local proj="${TMP_DIR}/proxy-app"
  local ca_file="${TMP_DIR}/proxy-ca.crt"
  mkdir -p "${proj}"
  cat > "${proj}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="mytool"
EOF
  printf 'dummy-ca\n' > "${ca_file}"

  : > "${MOCK_LOG}"
  SHIMMER_PROXY_CA="${ca_file}" "${SHIMMER}" up "${proj}"
  local log
  log="$(cat "${MOCK_LOG}")"
  assert_contains "${log}" "--secret id=proxy_ca,src=${ca_file}" "passes proxy_ca secret when CA file exists"

  : > "${MOCK_LOG}"
  SHIMMER_PROXY_CA="${TMP_DIR}/missing-ca.crt" "${SHIMMER}" up "${proj}"
  log="$(cat "${MOCK_LOG}")"
  assert_not_contains "${log}" "--secret" "omits --secret when CA file does not exist"

  teardown_env
  pass "optional proxy_ca BuildKit secret"
}

test_up_dockerfile_paths() {
  setup_env
  local proj="${TMP_DIR}/proj-custom"
  mkdir -p "${proj}/docker"
  cat > "${proj}/docker/dev.Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="toolA"
EOF

  # Pass explicit Dockerfile path from inside project root.
  (cd "${proj}" && "${SHIMMER}" up docker/dev.Dockerfile)
  local log
  log="$(cat "${MOCK_LOG}")"
  assert_contains "${log}" "build -f ${proj}/docker/dev.Dockerfile" "uses explicit Dockerfile"
  assert_contains "${log}" "-v ${proj}:${proj}" "uses PWD as project root for file arg"

  # Pass -C <dir> with relative Dockerfile path from outside project root.
  : > "${MOCK_LOG}"
  (cd "${TMP_DIR}" && "${SHIMMER}" up -C "${proj}" docker/dev.Dockerfile)
  log="$(cat "${MOCK_LOG}")"
  assert_contains "${log}" "build -f ${proj}/docker/dev.Dockerfile" "resolves Dockerfile relative to -C dir"

  # Pass directory path from outside project root.
  local proj2="${TMP_DIR}/proj-dir"
  mkdir -p "${proj2}"
  cat > "${proj2}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="toolB"
EOF
  : > "${MOCK_LOG}"
  (cd "${TMP_DIR}" && "${SHIMMER}" up "${proj2}")
  log="$(cat "${MOCK_LOG}")"
  assert_contains "${log}" "build -f ${proj2}/Dockerfile" "directory arg uses <dir>/Dockerfile"
  assert_contains "${log}" "-v ${proj2}:${proj2}" "directory arg mounts <dir>"

  teardown_env
  pass "up path forms (file, -C, directory)"
}

test_dispatch_resolution_and_nested_projects() {
  setup_env
  local parent="${TMP_DIR}/parent"
  local child="${parent}/child"
  local outside="${TMP_DIR}/outside"
  mkdir -p "${parent}/sub" "${child}/deep" "${outside}"

  # Create a host fallback version of mytool.
  cat > "${HOST_BIN}/mytool" <<'EOF'
#!/bin/bash
printf 'HOST_MYTOOL:%s\n' "$*"
EOF
  chmod +x "${HOST_BIN}/mytool"

  cat > "${parent}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="mytool parentonly"
EOF
  cat > "${child}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="mytool"
EOF

  "${SHIMMER}" up "${parent}"
  "${SHIMMER}" up "${child}"

  # Inside parent/sub -> runs parent container with -i (piped) and -w parent/sub.
  local out
  out="$(cd "${parent}/sub" && printf 'hello\n' | mytool arg1 "arg 2")"
  assert_contains "${out}" "MOCK_EXEC:-i -u $(id -u):$(id -g) -w ${parent}/sub shimmer-parent-" "parent sub dispatches to parent container"
  assert_contains "${out}" "mytool arg1 arg 2" "forwards arguments"
  assert_contains "${out}" "hello" "forwards stdin"

  # Inside child/deep -> longest root (child) wins for mytool.
  out="$(cd "${child}/deep" && mytool --check)"
  assert_contains "${out}" "shimmer-child-" "nested child wins for shared tool"

  # Inside child/deep -> tool only in parent still resolves to parent container.
  out="$(cd "${child}/deep" && parentonly)"
  assert_contains "${out}" "shimmer-parent-" "nested child falls back to parent container for parentonly"

  # Outside both projects -> falls back to host mytool.
  out="$(cd "${outside}" && mytool from-host)"
  assert_eq "HOST_MYTOOL:from-host" "${out}" "outside project falls back to host binary"

  # Outside both projects -> container-only tool exits 127.
  local rc=0
  (cd "${outside}" && parentonly >/dev/null 2>&1) || rc=$?
  assert_eq "127" "${rc}" "missing tool outside project exits 127"

  teardown_env
  pass "dispatch resolution, nesting, fallback, and exit 127"
}

test_shared_shims_and_down() {
  setup_env
  local proj_a="${TMP_DIR}/app-a"
  local proj_b="${TMP_DIR}/app-b"
  mkdir -p "${proj_a}" "${proj_b}/src"

  cat > "${proj_a}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="node psql"
EOF
  cat > "${proj_b}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="node cargo"
EOF

  "${SHIMMER}" up "${proj_a}"
  "${SHIMMER}" up "${proj_b}"

  : > "${MOCK_LOG}"
  "${SHIMMER}" down "${proj_a}"

  [[ ! -e "${SHIMMER_HOME}/shims/psql" ]] || { fail "psql shim should be removed"; teardown_env; return; }
  [[ -L "${SHIMMER_HOME}/shims/node" ]] || { fail "shared node shim should remain"; teardown_env; return; }
  [[ -L "${SHIMMER_HOME}/shims/cargo" ]] || { fail "cargo shim should remain"; teardown_env; return; }
  assert_contains "$(cat "${MOCK_LOG}")" "rm -f shimmer-app-a-" "down removes managed container"

  # Running down from a subdirectory of proj_b stops proj_b.
  (cd "${proj_b}/src" && "${SHIMMER}" down)
  [[ ! -e "${SHIMMER_HOME}/shims/node" ]] || { fail "node shim should be removed"; teardown_env; return; }
  [[ ! -e "${SHIMMER_HOME}/shims/cargo" ]] || { fail "cargo shim should be removed"; teardown_env; return; }

  # Idempotent second down succeeds cleanly.
  "${SHIMMER}" down "${proj_a}"

  teardown_env
  pass "shared shim cleanup and idempotent down"
}

test_attach_and_unmanaged_down() {
  setup_env
  local proj="${TMP_DIR}/compose-app"
  mkdir -p "${proj}"

  # Seed an externally started container in mock docker state.
  printf 'running\n' > "${MOCK_STATE}/containers/ext-db.status"
  printf 'sha256:ext\n' > "${MOCK_STATE}/containers/ext-db.image"
  printf '\n' > "${MOCK_STATE}/containers/ext-db.managed"
  printf '\n' > "${MOCK_STATE}/containers/ext-db.tools"

  "${SHIMMER}" attach ext-db "${proj}" --tools "psql,pg_dump"
  [[ -L "${SHIMMER_HOME}/shims/psql" ]] || { fail "attached psql shim missing"; teardown_env; return; }
  [[ -L "${SHIMMER_HOME}/shims/pg_dump" ]] || { fail "attached pg_dump shim missing"; teardown_env; return; }

  local ls_out
  ls_out="$("${SHIMMER}" ls)"
  assert_contains "${ls_out}" "ext-db" "ls shows attached container"
  assert_contains "${ls_out}" "running" "ls shows container status"

  : > "${MOCK_LOG}"
  "${SHIMMER}" down "${proj}"
  assert_not_contains "$(cat "${MOCK_LOG}")" "rm -f ext-db" "down must not delete externally managed container"
  [[ ! -e "${SHIMMER_HOME}/shims/psql" ]] || { fail "psql shim should be removed after detach"; teardown_env; return; }

  teardown_env
  pass "attach with comma tools and safe down for unmanaged container"
}

test_git_worktree_mount() {
  setup_env
  local main_repo="${TMP_DIR}/main-repo"
  local wt_dir="${TMP_DIR}/wt-feature"
  mkdir -p "${main_repo}"

  git -C "${main_repo}" init -q
  git -C "${main_repo}" config user.email "test@example.com"
  git -C "${main_repo}" config user.name "Test"
  cat > "${main_repo}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="git-lfs"
EOF
  git -C "${main_repo}" add Dockerfile
  git -C "${main_repo}" commit -q -m "init"
  git -C "${main_repo}" worktree add -q -b feature "${wt_dir}"

  : > "${MOCK_LOG}"
  "${SHIMMER}" up "${wt_dir}"
  local log
  log="$(cat "${MOCK_LOG}")"
  assert_contains "${log}" "-v ${main_repo}/.git:${main_repo}/.git" "mounts external git common dir for worktree"

  teardown_env
  pass "automatic git worktree common-dir mount"
}

test_validation_warnings_and_install() {
  setup_env
  local proj="${TMP_DIR}/bad-proj"
  mkdir -p "${proj}"

  # Missing shimmer.tools label must fail without starting container.
  cat > "${proj}/Dockerfile" <<'EOF'
FROM alpine:3.20
EOF
  : > "${MOCK_LOG}"
  local rc=0
  "${SHIMMER}" up "${proj}" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "${rc}" "fails when shimmer.tools label is missing"
  assert_not_contains "$(cat "${MOCK_LOG}")" "run -d" "does not start container when label is missing"

  # Invalid tool names rejected.
  local bad
  for bad in "shimmer" "../escape" "dir/tool" ".." "."; do
    rc=0
    "${SHIMMER}" up "${proj}" --tools "${bad}" >/dev/null 2>&1 || rc=$?
    assert_eq "1" "${rc}" "rejects invalid tool name '${bad}'"
  done

  # Warn when SHIM_DIR is missing from PATH.
  cat > "${proj}/Dockerfile" <<'EOF'
FROM alpine:3.20
LABEL shimmer.tools="goodtool"
EOF
  local stderr_out
  stderr_out="$(PATH="${MOCK_BIN}:${ORIG_SYS_PATH}" "${SHIMMER}" up "${proj}" 2>&1 >/dev/null)"
  assert_contains "${stderr_out}" "shim directory is not on PATH" "warns when SHIM_DIR not on PATH"

  # Verify env output.
  local env_out
  env_out="$("${SHIMMER}" env)"
  assert_eq "export PATH=\"${SHIMMER_HOME}/shims:\${PATH}\"" "${env_out}" "env outputs PATH export"

  # Verify install.sh installs into PREFIX/bin/shimmer.
  local prefix="${TMP_DIR}/prefix"
  PREFIX="${prefix}" SHIMMER_HOME="${TMP_DIR}/inst-home" sh "${REPO_ROOT}/install.sh" >/dev/null
  [[ -x "${prefix}/bin/shimmer" ]] || { fail "install.sh did not install executable"; teardown_env; return; }
  [[ -d "${TMP_DIR}/inst-home/shims" ]] || { fail "install.sh did not create shim dir"; teardown_env; return; }

  teardown_env
  pass "validation, PATH warning, env, and install.sh"
}

test_up_default_and_idempotency
test_up_proxy_ca_secret
test_up_dockerfile_paths
test_dispatch_resolution_and_nested_projects
test_shared_shims_and_down
test_attach_and_unmanaged_down
test_git_worktree_mount
test_validation_warnings_and_install

printf '\nUnit tests: %d passed, %d failed\n' "${PASS}" "${FAIL}"
(( FAIL == 0 ))
