#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
RUNTIME_DIR_CREATED=0
USER_RUNTIME_DIR="/tmp/runtime-$(id -u)"

if [ ! -d "$USER_RUNTIME_DIR" ]; then
	RUNTIME_DIR_CREATED=1
fi

cleanup() {
	rm -rf "$TEST_TMP"
	if [ "$RUNTIME_DIR_CREATED" -eq 1 ] && [ -d "$USER_RUNTIME_DIR" ]; then
		rm -rf "$USER_RUNTIME_DIR"
	fi
}
trap cleanup EXIT

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

assert_eq() {
	local expected="$1"
	local actual="$2"
	local msg="$3"
	if [ "$expected" != "$actual" ]; then
		fail "$msg (expected '$expected', got '$actual')"
	fi
}

# 1. Dockerfile ldd "not found" rejection (positive, negative, boundary)
test_ldd_not_found_guard() {
	local ldd_case
	# shellcheck disable=SC2016
	ldd_case="$(grep -F 'case "$ldd_out" in *"not found"*)' "$REPO_ROOT/Dockerfile" | sed 's/ && \\$//; s/^[[:space:]]*//')"
	[ -n "$ldd_case" ] || fail "Dockerfile missing ldd 'not found' guard"

	# Positive: all shared libraries resolved
	local valid_ldd
	valid_ldd=$'\tlinux-vdso.so.1 (0x00007fff12345000)\n\tlibatomic.so.1 => /lib/x86_64-linux-gnu/libatomic.so.1 (0x00007f0000001000)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000002000)'
	local rc=0
	ldd_out="$valid_ldd" bash -c "$ldd_case" 2>"$TEST_TMP/ldd_valid.err" || rc=$?
	assert_eq "0" "$rc" "valid ldd output should pass"
	[ ! -s "$TEST_TMP/ldd_valid.err" ] || fail "valid ldd output should not write to stderr"

	# Negative: missing shared library
	local missing_ldd
	missing_ldd=$'\tlinux-vdso.so.1 (0x00007fff12345000)\n\tlibatomic.so.1 => not found\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000002000)'
	rc=0
	ldd_out="$missing_ldd" bash -c "$ldd_case" 2>"$TEST_TMP/ldd_missing.err" || rc=$?
	assert_eq "1" "$rc" "missing library in ldd output must fail with exit 1"
	grep -q 'not found' "$TEST_TMP/ldd_missing.err" || fail "missing library error must be printed to stderr"

	# Boundary: exact 'not found' substring
	rc=0
	ldd_out="not found" bash -c "$ldd_case" 2>/dev/null || rc=$?
	assert_eq "1" "$rc" "boundary 'not found' ldd output must fail with exit 1"
}

# 2. Tiled wrapper runtime dir fallback, concurrency, and exit propagation
test_tiled_wrapper() {
	local wrapper_gen="$TEST_TMP/gen_tiled.sh"
	local wrapper="$TEST_TMP/tiled"
	local mock_bin="$TEST_TMP/bin"
	mkdir -p "$mock_bin"

	{
		printf 'tiled_bin=/opt/tiled/squashfs-root/usr/bin/tiled\n'
		awk '/^[[:space:]]*printf '\''%s\\n'\'' \\$/{flag=1} flag{print; if (/> \/usr\/local\/bin\/tiled/) exit}' "$REPO_ROOT/Dockerfile" \
			| sed "s|> /usr/local/bin/tiled.*|> \"$wrapper\"|"
	} > "$wrapper_gen"
	sh "$wrapper_gen"
	chmod +x "$wrapper"

	grep -q 'xvfb-run -a ' "$wrapper" || fail "tiled wrapper must invoke xvfb-run -a"
	if grep -q 'exec xvfb-run' "$wrapper"; then
		fail "tiled wrapper must not exec xvfb-run as PID 1 (deadlocks Xvfb SIGUSR1 wait)"
	fi
	# shellcheck disable=SC2016
	grep -Fq 'XDG_RUNTIME_DIR="/tmp/runtime-$(id -u)"' "$wrapper" || fail "tiled wrapper must fall back to per-UID runtime dir"

	cat <<'EOF' > "$mock_bin/xvfb-run"
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" != "-a" ]; then
	printf 'missing -a flag: %s\n' "$1" >&2
	exit 99
fi
if [ -z "${XDG_RUNTIME_DIR:-}" ] || [ ! -w "$XDG_RUNTIME_DIR" ]; then
	printf 'XDG_RUNTIME_DIR not writable: %s\n' "${XDG_RUNTIME_DIR:-}" >&2
	exit 98
fi
if [ -n "${MOCK_LOG:-}" ]; then
	printf '%s|%s\n' "$XDG_RUNTIME_DIR" "$*" >> "$MOCK_LOG"
fi
exit "${MOCK_EXIT_CODE:-0}"
EOF
	chmod +x "$mock_bin/xvfb-run"

	# Positive: writable XDG_RUNTIME_DIR is preserved and args forwarded
	local writable_rt="$TEST_TMP/rt-writable"
	install -d -m 0700 "$writable_rt"
	local log_pos="$TEST_TMP/pos.log"
	local rc=0
	PATH="$mock_bin:$PATH" XDG_RUNTIME_DIR="$writable_rt" MOCK_LOG="$log_pos" \
		"$wrapper" --export-map json "my map.tmx" "out.json" || rc=$?
	assert_eq "0" "$rc" "writable XDG_RUNTIME_DIR should succeed"
	grep -q "^$writable_rt|-a /opt/tiled/squashfs-root/usr/bin/tiled --export-map json my map.tmx out.json\$" "$log_pos" \
		|| fail "tiled wrapper did not forward args or preserve writable XDG_RUNTIME_DIR"

	# Negative: empty/non-existent XDG_RUNTIME_DIR falls back to 0700 per-UID dir
	local log_neg="$TEST_TMP/neg.log"
	rc=0
	PATH="$mock_bin:$PATH" XDG_RUNTIME_DIR="$TEST_TMP/nonexistent-runtime-root" MOCK_LOG="$log_neg" \
		"$wrapper" --version || rc=$?
	assert_eq "0" "$rc" "unwritable XDG_RUNTIME_DIR fallback should succeed"
	[ -d "$USER_RUNTIME_DIR" ] || fail "fallback runtime dir $USER_RUNTIME_DIR was not created"
	local mode
	mode="$(stat -c '%a' "$USER_RUNTIME_DIR")"
	assert_eq "700" "$mode" "fallback runtime dir must have 0700 permissions"
	grep -q "^$USER_RUNTIME_DIR|-a " "$log_neg" || fail "fallback XDG_RUNTIME_DIR was not exported to xvfb-run"

	# Non-root read-only directory test when running as non-root UID
	if [ "$(id -u)" -ne 0 ]; then
		local ro_rt="$TEST_TMP/rt-readonly"
		install -d -m 0500 "$ro_rt"
		local log_ro="$TEST_TMP/ro.log"
		rc=0
		PATH="$mock_bin:$PATH" XDG_RUNTIME_DIR="$ro_rt" MOCK_LOG="$log_ro" \
			"$wrapper" --help || rc=$?
		assert_eq "0" "$rc" "read-only XDG_RUNTIME_DIR fallback should succeed for non-root UID"
		grep -q "^$USER_RUNTIME_DIR|-a " "$log_ro" || fail "read-only XDG_RUNTIME_DIR did not trigger per-UID fallback"
	fi

	# Negative: non-zero exit propagation
	rc=0
	PATH="$mock_bin:$PATH" XDG_RUNTIME_DIR="$writable_rt" MOCK_EXIT_CODE=42 \
		"$wrapper" --export-map json bad.tmx out.json || rc=$?
	assert_eq "42" "$rc" "tiled wrapper must propagate non-zero exit codes"

	# Concurrency: 8 parallel invocations (7 success, 1 failure)
	local log_conc="$TEST_TMP/conc.log"
	local -a pids=()
	local i
	for i in 1 2 3 4 5 6 7 8; do
		local exit_code=0
		if [ "$i" -eq 5 ]; then
			exit_code=7
		fi
		PATH="$mock_bin:$PATH" XDG_RUNTIME_DIR="$writable_rt" MOCK_EXIT_CODE="$exit_code" MOCK_LOG="$log_conc" \
			"$wrapper" --export-map json "job-$i.tmx" "job-$i.json" &
		pids+=("$!")
	done

	local ok_count=0
	local fail_count=0
	for pid in "${pids[@]}"; do
		rc=0
		wait "$pid" || rc=$?
		if [ "$rc" -eq 0 ]; then
			ok_count=$((ok_count + 1))
		elif [ "$rc" -eq 7 ]; then
			fail_count=$((fail_count + 1))
		else
			fail "unexpected concurrent exit code: $rc"
		fi
	done
	assert_eq "7" "$ok_count" "expected 7 successful concurrent tiled invocations"
	assert_eq "1" "$fail_count" "expected 1 failing concurrent tiled invocation"
	assert_eq "8" "$(wc -l < "$log_conc" | tr -d '[:space:]')" "expected 8 logged concurrent invocations"
}

# 3. Taskfile.yml test non-zero failure propagation and Bake check coverage
test_taskfile_contracts() {
	local cmd_block
	cmd_block="$(awk '/if docker image inspect/{flag=1} flag{print; if (/^[[:space:]]*fi$/) exit}' "$REPO_ROOT/Taskfile.yml" | sed 's/^[[:space:]]*//')"
	[ -n "$cmd_block" ] || fail "Taskfile.yml missing conditional non-free smoke test block"

	local mock_bin="$TEST_TMP/task-bin"
	mkdir -p "$mock_bin"
	cat <<'EOF' > "$mock_bin/docker"
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
	exit "${MOCK_INSPECT_EXIT:-0}"
fi
if [ "$1" = "run" ]; then
	printf '%s\n' "$*" >> "${MOCK_DOCKER_LOG}"
	exit "${MOCK_RUN_EXIT:-0}"
fi
exit 97
EOF
	chmod +x "$mock_bin/docker"

	# Positive: image present and aseprite --version succeeds
	local docker_log="$TEST_TMP/docker.log"
	local rc=0
	PATH="$mock_bin:$PATH" MOCK_INSPECT_EXIT=0 MOCK_RUN_EXIT=0 MOCK_DOCKER_LOG="$docker_log" \
		bash -c "$cmd_block" || rc=$?
	assert_eq "0" "$rc" "Taskfile non-free test should pass when container exits 0"
	grep -q 'aseprite --version' "$docker_log" || fail "Taskfile non-free test did not run aseprite --version"

	# Boundary: non-free image absent -> skipped cleanly with exit 0
	: > "$docker_log"
	rc=0
	PATH="$mock_bin:$PATH" MOCK_INSPECT_EXIT=1 MOCK_RUN_EXIT=23 MOCK_DOCKER_LOG="$docker_log" \
		bash -c "$cmd_block" || rc=$?
	assert_eq "0" "$rc" "Taskfile non-free test should skip when image is absent"
	[ ! -s "$docker_log" ] || fail "docker run should not be called when non-free image is absent"

	# Negative: non-free image present and aseprite --version fails -> must propagate exit 23
	rc=0
	PATH="$mock_bin:$PATH" MOCK_INSPECT_EXIT=0 MOCK_RUN_EXIT=23 MOCK_DOCKER_LOG="$docker_log" \
		bash -c "$cmd_block" || rc=$?
	assert_eq "23" "$rc" "Taskfile non-free test must propagate non-zero exit codes"

	grep -q -- '--call=check gdtk gdtk-non-free' "$REPO_ROOT/Taskfile.yml" \
		|| fail "Taskfile.yml lint:bake must check both gdtk and gdtk-non-free"
	grep -q 'lint:shellcheck' "$REPO_ROOT/Taskfile.yml" \
		|| fail "Taskfile.yml must define lint:shellcheck"
	grep -q 'bash tests/toolkit_test.sh' "$REPO_ROOT/Taskfile.yml" \
		|| fail "Taskfile.yml test:unit must invoke tests/toolkit_test.sh"
	if grep -qE 'gdtk(-non-free)?:latest"' "$REPO_ROOT/Taskfile.yml"; then
		fail "Taskfile.yml smoke tests must use \${IMAGES_TAG:-latest}, not hardcoded :latest"
	fi
	# shellcheck disable=SC2016
	assert_eq "7" "$(grep -c '\${IMAGES_TAG:-latest}' "$REPO_ROOT/Taskfile.yml")" \
		"Taskfile.yml test/test:gdtk/test:non-free must parameterize image tags via \${IMAGES_TAG:-latest}"
}

# 4. clean.yml exclude-tags matching and rejection
test_clean_workflow_tags() {
	local pattern
	pattern="$(sed -n "s/.*exclude-tags:[[:space:]]*'\(.*\)'/\1/p" "$REPO_ROOT/.github/workflows/clean.yml")"
	[ -n "$pattern" ] || fail "clean.yml missing exclude-tags regex"

	local tag
	for tag in "latest" "1.0.0" "v1.2.3" "2026.11.0" "v2026.11.0-rc1"; do
		if ! grep -Eq "$pattern" <<< "$tag"; then
			fail "clean.yml exclude-tags should retain release/latest tag '$tag'"
		fi
	done

	for tag in "sha-5a36b5d" "sha-5a36b5d-amd64" "sha-5a36b5d-arm64" "pr-59" "dev" "latest-dev" "v1.2" "1.2" ""; do
		if grep -Eq "$pattern" <<< "$tag"; then
			fail "clean.yml exclude-tags must not protect ephemeral tag '$tag'"
		fi
	done
}

assert_dockerfile_tmp_prune_counts() {
	local dockerfile="$1"
	local toolkit_count nonfree_count
	read -r toolkit_count nonfree_count < <(awk '
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*[Ff][Rr][Oo][Mm][[:space:]]/ {
			stage = ""
			n = split($0, fields, /[[:space:]]+/)
			for (i = 1; i < n; i++) {
				if (tolower(fields[i]) == "as") {
					stage = fields[i + 1]
				}
			}
			next
		}
		index($0, "find /tmp -mindepth 1 -maxdepth 1 ! -name runtime-root -exec rm -rf {} +") > 0 {
			if (stage == "toolkit") toolkit_count++
			else if (stage == "non-free") nonfree_count++
		}
		END { printf "%d %d\n", toolkit_count + 0, nonfree_count + 0 }
	' "$dockerfile")

	assert_eq "2" "$toolkit_count" \
		"Dockerfile toolkit stage must prune /tmp in both cleanup steps"
	assert_eq "2" "$nonfree_count" \
		"Dockerfile non-free stage must prune /tmp in both cleanup steps"
}

test_dockerfile_tmp_prune_counts_boundaries() {
	local prune_cmd='find /tmp -mindepth 1 -maxdepth 1 ! -name runtime-root -exec rm -rf {} +'
	local rc

	# Negative: per-stage imbalance (3 in toolkit, 1 in non-free) must fail closed on toolkit
	cat > "$TEST_TMP/Dockerfile.imbalance" <<-EOF
		FROM ubuntu:26.04 AS toolkit
		RUN $prune_cmd
		RUN $prune_cmd
		RUN $prune_cmd
		FROM toolkit AS non-free
		RUN $prune_cmd
	EOF
	rc=0
	( assert_dockerfile_tmp_prune_counts "$TEST_TMP/Dockerfile.imbalance" ) 2>"$TEST_TMP/prune_imbalance.err" || rc=$?
	assert_eq "1" "$rc" "per-stage imbalance (3/1) must fail closed"
	grep -Fq "Dockerfile toolkit stage must prune /tmp in both cleanup steps (expected '2', got '3')" "$TEST_TMP/prune_imbalance.err" \
		|| fail "imbalance failure must report toolkit expected '2', got '3'"

	# Negative: non-free stage shortfall (2 in toolkit, 1 in non-free) must fail closed on non-free
	cat > "$TEST_TMP/Dockerfile.nonfree_short" <<-EOF
		FROM ubuntu:26.04 AS toolkit
		RUN $prune_cmd
		RUN $prune_cmd
		FROM toolkit AS non-free
		RUN $prune_cmd
	EOF
	rc=0
	( assert_dockerfile_tmp_prune_counts "$TEST_TMP/Dockerfile.nonfree_short" ) 2>"$TEST_TMP/prune_nonfree_short.err" || rc=$?
	assert_eq "1" "$rc" "non-free stage shortfall (2/1) must fail closed"
	grep -Fq "Dockerfile non-free stage must prune /tmp in both cleanup steps (expected '2', got '1')" "$TEST_TMP/prune_nonfree_short.err" \
		|| fail "shortfall failure must report non-free expected '2', got '1'"

	# Boundary: commented # find /tmp ... lines must not satisfy stage count
	{
		printf 'FROM ubuntu:26.04 AS toolkit\n'
		printf 'RUN %s\n' "$prune_cmd"
		printf '# %s\n' "$prune_cmd"
		printf '  # RUN %s\n' "$prune_cmd"
		printf 'FROM toolkit AS non-free\n'
		printf 'RUN %s\n' "$prune_cmd"
		printf 'RUN %s\n' "$prune_cmd"
	} > "$TEST_TMP/Dockerfile.commented"
	rc=0
	( assert_dockerfile_tmp_prune_counts "$TEST_TMP/Dockerfile.commented" ) 2>"$TEST_TMP/prune_commented.err" || rc=$?
	assert_eq "1" "$rc" "commented # find /tmp lines must be ignored and fail closed"
	grep -Fq "Dockerfile toolkit stage must prune /tmp in both cleanup steps (expected '2', got '1')" "$TEST_TMP/prune_commented.err" \
		|| fail "commented line failure must report toolkit expected '2', got '1'"

	# Positive boundary: 2 active per stage with extra commented # find /tmp lines must pass
	{
		printf 'FROM ubuntu:26.04 AS toolkit\n'
		printf 'RUN %s\n' "$prune_cmd"
		printf '# %s\n' "$prune_cmd"
		printf 'RUN %s\n' "$prune_cmd"
		printf 'FROM toolkit AS non-free\n'
		printf 'RUN %s\n' "$prune_cmd"
		printf '  # RUN %s\n' "$prune_cmd"
		printf 'RUN %s\n' "$prune_cmd"
	} > "$TEST_TMP/Dockerfile.valid_comments"
	rc=0
	( assert_dockerfile_tmp_prune_counts "$TEST_TMP/Dockerfile.valid_comments" ) 2>"$TEST_TMP/prune_valid_comments.err" || rc=$?
	assert_eq "0" "$rc" "2 active prune commands per stage with commented lines must pass"
	[ ! -s "$TEST_TMP/prune_valid_comments.err" ] || fail "valid commented Dockerfile fixture must not write to stderr"
}

assert_trivy_platform_steps() {
	local workflow_file="$1"
	# shellcheck disable=SC2016
	assert_eq "2" "$(grep -cE '^[[:space:]]*TRIVY_PLATFORM: \$\{\{ matrix\.platform \}\}[[:space:]]*$' "$workflow_file" || true)" \
		"build.yml must set TRIVY_PLATFORM: \${{ matrix.platform }} for both Trivy scan steps"
	awk '
		/^[[:space:]]*- name: Run Trivy Vulnerability Scanner \(gdtk\)[[:space:]]*$/ {
			in_trivy="gdtk"; in_env=0; env_indent=0; next
		}
		/^[[:space:]]*- name: Run Trivy Vulnerability Scanner \(gdtk-non-free\)[[:space:]]*$/ {
			in_trivy="gdtk-non-free"; in_env=0; env_indent=0; next
		}
		/^[^[:space:]#]/ || /^  [a-zA-Z0-9_-]+:/ || /^[[:space:]]*- / {
			in_trivy=""; in_env=0; env_indent=0
		}
		in_trivy != "" && /^[[:space:]]*env:[[:space:]]*$/ {
			match($0, /^[[:space:]]*/)
			env_indent=RLENGTH
			in_env=1
			next
		}
		in_trivy != "" && in_env && !/^[[:space:]]*($|#)/ {
			match($0, /^[[:space:]]*/)
			if (RLENGTH <= env_indent) {
				in_env=0
				env_indent=0
			}
		}
		in_trivy != "" && in_env && /^[[:space:]]*TRIVY_PLATFORM: \$\{\{ matrix\.platform \}\}[[:space:]]*$/ {
			if (in_trivy == "gdtk") gdtk++
			else if (in_trivy == "gdtk-non-free") nonfree++
		}
		END {
			if (gdtk != 1 || nonfree != 1) exit 1
		}
	' "$workflow_file" || fail "build.yml must set TRIVY_PLATFORM: \${{ matrix.platform }} inside both Trivy scanner steps' env blocks"
}

test_trivy_platform_steps_boundaries() {
	local rc
	# shellcheck disable=SC2016
	local trivy_expr='TRIVY_PLATFORM: ${{ matrix.platform }}'

	assert_trivy_fixture_fails() {
		local name="$1" expected_err="$2" msg="$3"
		local fixture="$TEST_TMP/${name}.yml"
		local errfile="$TEST_TMP/${name}.err"
		local status=0
		cat > "$fixture"
		( assert_trivy_platform_steps "$fixture" ) 2>"$errfile" || status=$?
		assert_eq "1" "$status" "$msg"
		grep -Fq "$expected_err" "$errfile" \
			|| fail "$msg: expected stderr to contain '$expected_err'"
	}

	# Negative: commented # TRIVY_PLATFORM line must not satisfy count
	printf '%s\n' \
		'jobs:' \
		'  build-gdtk:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk)' \
		'        env:' \
		"          # $trivy_expr" \
		'  build-gdtk-non-free:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk-non-free)' \
		'        env:' \
		"          $trivy_expr" \
		| assert_trivy_fixture_fails "trivy_commented" "expected '2', got '1'" \
			"commented # TRIVY_PLATFORM line must fail closed"

	# Negative: 2/0 target imbalance (2 in gdtk, 0 in gdtk-non-free) must fail closed
	printf '%s\n' \
		'jobs:' \
		'  build-gdtk:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk)' \
		'        env:' \
		"          $trivy_expr" \
		"          $trivy_expr" \
		'  build-gdtk-non-free:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk-non-free)' \
		'        with:' \
		'          image-ref: test' \
		| assert_trivy_fixture_fails "trivy_imbalance" "inside both Trivy scanner steps' env blocks" \
			"2/0 target imbalance must fail closed"

	# Negative: TRIVY_PLATFORM placed under with: instead of env: must fail closed
	printf '%s\n' \
		'jobs:' \
		'  build-gdtk:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk)' \
		'        with:' \
		"          $trivy_expr" \
		'        env:' \
		'          OTHER_VAR: value' \
		'  build-gdtk-non-free:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk-non-free)' \
		'        env:' \
		"          $trivy_expr" \
		| assert_trivy_fixture_fails "trivy_with" "inside both Trivy scanner steps' env blocks" \
			"TRIVY_PLATFORM under with: must fail closed"

	# Negative: TRIVY_PLATFORM in trailing unnamed - uses: step must fail closed
	printf '%s\n' \
		'jobs:' \
		'  build-gdtk:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk)' \
		'        uses: aquasecurity/trivy-action@v0.35.0' \
		'      - uses: actions/upload-artifact@v4' \
		'        env:' \
		"          $trivy_expr" \
		'  build-gdtk-non-free:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk-non-free)' \
		'        env:' \
		"          $trivy_expr" \
		| assert_trivy_fixture_fails "trivy_trailing_uses" "inside both Trivy scanner steps' env blocks" \
			"TRIVY_PLATFORM in trailing unnamed - uses: step must fail closed"

	# Negative: TRIVY_PLATFORM in subsequent job block must fail closed
	printf '%s\n' \
		'jobs:' \
		'  build-gdtk:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk)' \
		'        uses: aquasecurity/trivy-action@v0.35.0' \
		'  merge-gdtk:' \
		'    steps:' \
		'      - name: Merge manifests' \
		'        env:' \
		"          $trivy_expr" \
		'  build-gdtk-non-free:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk-non-free)' \
		'        env:' \
		"          $trivy_expr" \
		| assert_trivy_fixture_fails "trivy_next_job" "inside both Trivy scanner steps' env blocks" \
			"TRIVY_PLATFORM in subsequent job block must fail closed"

	# Positive boundary: valid per-step env blocks with surrounding with:/uses:/jobs must pass
	printf '%s\n' \
		'jobs:' \
		'  build-gdtk:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk)' \
		'        uses: aquasecurity/trivy-action@v0.35.0' \
		'        env:' \
		"          $trivy_expr" \
		'        with:' \
		'          image-ref: test' \
		'      - uses: actions/upload-artifact@v4' \
		'  merge-gdtk:' \
		'    steps:' \
		'      - name: Merge manifests' \
		'  build-gdtk-non-free:' \
		'    steps:' \
		'      - name: Run Trivy Vulnerability Scanner (gdtk-non-free)' \
		'        with:' \
		'          image-ref: test-non-free' \
		'        env:' \
		"          $trivy_expr" \
		> "$TEST_TMP/build.trivy_valid.yml"
	rc=0
	( assert_trivy_platform_steps "$TEST_TMP/build.trivy_valid.yml" ) 2>"$TEST_TMP/trivy_valid.err" || rc=$?
	assert_eq "0" "$rc" "valid per-step TRIVY_PLATFORM env blocks must pass"
	[ ! -s "$TEST_TMP/trivy_valid.err" ] || fail "valid TRIVY_PLATFORM fixture must not write to stderr"
}

# 5. dependabot.yml LTS ignore rules, build.yml least-privilege/Trivy, Dockerfile hygiene, .gitignore
test_repo_governance_invariants() {
	local dep="$REPO_ROOT/.github/dependabot.yml"
	awk '
		/dependency-name: node/ { in_node=1; in_ubuntu=0; next }
		/dependency-name: ubuntu/ { in_ubuntu=1; in_node=0; next }
		/version-update:semver-major/ { if (in_node) node_major=1; if (in_ubuntu) ubuntu_major=1 }
		/version-update:semver-minor/ { if (in_ubuntu) ubuntu_minor=1 }
		END {
			if (!node_major || !ubuntu_major || !ubuntu_minor) exit 1
		}
	' "$dep" || fail "dependabot.yml missing expected LTS semver ignore rules"

	local build="$REPO_ROOT/.github/workflows/build.yml"
	awk '
		/^permissions:/ { in_top=1; next }
		/^concurrency:/ { in_top=0 }
		in_top && /packages: write/ { exit 1 }
	' "$build" || fail "build.yml top-level permissions must not grant packages: write"

	grep -q 'run: task test:unit' "$build" || fail "build.yml lint job must run task test:unit"
	if grep -q 'setup-qemu-action' "$build"; then
		fail "build.yml must not use QEMU emulation (setup-qemu-action)"
	fi
	if [ -e "$REPO_ROOT/.github/actionlint.yaml" ]; then
		fail ".github/actionlint.yaml must not exist to allow-list self-hosted-runner labels"
	fi
	assert_eq "2" "$(grep -c "load: \${{ github.event_name == 'pull_request' }}" "$build")" \
		"build.yml must load per-arch PR candidate images for both gdtk and gdtk-non-free"
	assert_eq "2" "$(grep -c 'runner: ubuntu-latest' "$build")" \
		"build.yml must define ubuntu-latest (amd64) matrix leg for both bake jobs"
	assert_eq "2" "$(grep -c 'runner: ubuntu-24.04-arm' "$build")" \
		"build.yml must define ubuntu-24.04-arm (arm64) matrix leg for both bake jobs"
	# shellcheck disable=SC2016
	assert_eq "2" "$(grep -c '\*\.platform=\${{ matrix\.platform }}' "$build")" \
		"build.yml must pass *.platform=\${{ matrix.platform }} for both bake jobs"
	assert_trivy_platform_steps "$build"
	assert_eq "2" "$(grep -c 'docker buildx imagetools create' "$build")" \
		"build.yml must merge multi-arch manifests via imagetools create for both targets"
	# shellcheck disable=SC2016
	grep -Fq 'group: ${{ github.workflow }}-${{ github.event.pull_request.number || github.ref }}' "$build" \
		|| fail "build.yml concurrency group must use github.event.pull_request.number || github.ref"
	# shellcheck disable=SC2016
	grep -Fq "cancel-in-progress: \${{ github.event_name == 'pull_request' }}" "$build" \
		|| fail "build.yml concurrency cancel-in-progress must only cancel pull_request runs"
	# Positive & negative: merge-gdtk and merge-gdtk-non-free must scope concurrency by github.ref with cancel-in-progress: false
	# shellcheck disable=SC2016
	grep -Fq 'group: ${{ github.workflow }}-merge-gdtk-${{ github.ref }}' "$build" \
		|| fail "build.yml merge-gdtk concurrency group must scope by github.ref"
	# shellcheck disable=SC2016
	grep -Fq 'group: ${{ github.workflow }}-merge-gdtk-non-free-${{ github.ref }}' "$build" \
		|| fail "build.yml merge-gdtk-non-free concurrency group must scope by github.ref"
	# shellcheck disable=SC2016
	awk '
		/^  merge-gdtk(-non-free)?:/ { job=$1; sub(/:$/, "", job); in_job=1; in_conc=0; next }
		in_job && /^  [A-Za-z0-9_-]+:/ { in_job=0; in_conc=0 }
		in_job && /^    concurrency:/ { in_conc=1; next }
		in_conc && /^    [A-Za-z0-9_-]+:/ { in_conc=0 }
		in_conc && /group:/ {
			if (job == "merge-gdtk" && $0 ~ /group: \$\{\{ github\.workflow \}\}-merge-gdtk-\$\{\{ github\.ref \}\}[[:space:]]*$/) grp_free=1
			else if (job == "merge-gdtk-non-free" && $0 ~ /group: \$\{\{ github\.workflow \}\}-merge-gdtk-non-free-\$\{\{ github\.ref \}\}[[:space:]]*$/) grp_nonfree=1
			else bad=1
		}
		in_conc && /cancel-in-progress: false[[:space:]]*$/ {
			if (job == "merge-gdtk") cip_free=1
			if (job == "merge-gdtk-non-free") cip_nonfree=1
		}
		END {
			if (bad || !grp_free || !grp_nonfree || !cip_free || !cip_nonfree) exit 1
		}
	' "$build" || fail "build.yml merge-gdtk and merge-gdtk-non-free concurrency blocks must scope group by github.ref with cancel-in-progress: false"
	# shellcheck disable=SC2016
	if grep -vqE '\$\{\{[[:space:]]*github\.ref[[:space:]]*\}\}' < <(grep -E '^[[:space:]]*group:.*merge-gdtk' "$build"); then
		fail "build.yml must not use un-scoped merge concurrency groups"
	fi
	if grep -qE '(image-ref:|gdtk(-non-free)?\.tags=).*(:latest|latest})' "$build"; then
		fail "build.yml bake tags and Trivy image-ref must not target mutable :latest"
	fi
	# shellcheck disable=SC2016
	assert_eq "4" "$(grep -c "format('pr-{0}-{1}', github.sha, matrix.arch)" "$build")" \
		"build.yml must tag and scan PR-scoped candidate images for both gdtk and gdtk-non-free"
	# shellcheck disable=SC2016
	assert_eq "2" "$(grep -c 'IMAGES_TAG: pr-${{ github.sha }}-${{ matrix.arch }}' "$build")" \
		"build.yml smoke test steps must set PR-scoped IMAGES_TAG for both gdtk and gdtk-non-free"
	if grep -qE 'if:.*github\.actor' "$build"; then
		fail "build.yml guards must not key on mutable github.actor"
	fi
	assert_eq "5" "$(grep -cF "if: \${{ github.event_name != 'pull_request' || (!github.event.pull_request.head.repo.fork && github.event.pull_request.head.repo.full_name == github.repository && github.event.pull_request.user.login != 'dependabot[bot]') }}" "$build")" \
		"build.yml must guard all 5 trusted steps/jobs against fork and Dependabot PRs without skipping push/release"
	assert_eq "1" "$(grep -cF "if: \${{ github.event_name == 'pull_request' && (github.event.pull_request.head.repo.fork || github.event.pull_request.head.repo.full_name != github.repository || github.event.pull_request.user.login == 'dependabot[bot]') }}" "$build")" \
		"build.yml must guard untrusted PR lint step with scoped pull_request condition"
	# shellcheck disable=SC2016
	grep -Fq 'docker buildx bake -f docker-bake.hcl --print gdtk gdtk-non-free' "$build" \
		|| fail "build.yml release-bom must resolve versions via docker buildx bake --print"
	local var
	for var in TILED_VERSION TILE_EXTRUDER_VERSION YAML_VERSION ASEPRITE_GIT_REF; do
		grep -Fq "${var}=" "$build" \
			|| fail "build.yml release-bom must dynamically extract ${var} via jq"
	done
	if grep -qE '\| \*\*(Tiled|tile-extruder|yaml|Aseprite)\*\* \| [0-9v]' "$build"; then
		fail "build.yml release-bom must not hardcode tool versions"
	fi
	# shellcheck disable=SC2016
	grep -Fq 'Ubuntu 26.04 LTS \`apt\` (\`arm64\`)' "$build" \
		|| fail "build.yml release-bom Tiled row must state Ubuntu 26.04 LTS apt (arm64) source"

	local hcl_tiled hcl_extruder hcl_yaml hcl_aseprite
	hcl_tiled="$(sed -n 's/^variable "TILED_VERSION" { default = "\([^"]*\)" }/\1/p' "$REPO_ROOT/docker-bake.hcl")"
	hcl_extruder="$(sed -n 's/^variable "TILE_EXTRUDER_VERSION" { default = "\([^"]*\)" }/\1/p' "$REPO_ROOT/docker-bake.hcl")"
	hcl_yaml="$(sed -n 's/^variable "YAML_VERSION" { default = "\([^"]*\)" }/\1/p' "$REPO_ROOT/docker-bake.hcl")"
	hcl_aseprite="$(sed -n 's/^variable "ASEPRITE_GIT_REF" { default = "\([^"]*\)" }/\1/p' "$REPO_ROOT/docker-bake.hcl")"
	[ -n "$hcl_tiled" ] && [ -n "$hcl_extruder" ] && [ -n "$hcl_yaml" ] && [ -n "$hcl_aseprite" ] \
		|| fail "docker-bake.hcl missing expected default tool version variables"
	grep -Fq "| **[Tiled](https://github.com/mapeditor/tiled)** | ${hcl_tiled} (\`amd64\` AppImage)" "$REPO_ROOT/README.md" \
		|| fail "README.md Tiled BOM version must match docker-bake.hcl ($hcl_tiled)"
	grep -Fq "| **[tile-extruder](https://github.com/sporadic-labs/tile-extruder)** | ${hcl_extruder} |" "$REPO_ROOT/README.md" \
		|| fail "README.md tile-extruder BOM version must match docker-bake.hcl ($hcl_extruder)"
	grep -Fq "| **[yaml](https://github.com/eemeli/yaml)** | ${hcl_yaml} |" "$REPO_ROOT/README.md" \
		|| fail "README.md yaml BOM version must match docker-bake.hcl ($hcl_yaml)"
	grep -Fq "| **[Aseprite](https://github.com/aseprite/aseprite)** | ${hcl_aseprite} |" "$REPO_ROOT/README.md" \
		|| fail "README.md Aseprite BOM version must match docker-bake.hcl ($hcl_aseprite)"

	grep -q 'find /tmp/runtime-root -mindepth 1 -delete' "$REPO_ROOT/Dockerfile" \
		|| fail "Dockerfile must clear /tmp/runtime-root contents after build smoke tests"
	if grep -q '/root/\.npm' "$REPO_ROOT/Dockerfile"; then
		fail "Dockerfile should not contain dead rm -rf /root/.npm when HOME=/tmp"
	fi
	assert_dockerfile_tmp_prune_counts "$REPO_ROOT/Dockerfile"

	grep -qx '\.ci-local/' "$REPO_ROOT/.gitignore" \
		|| fail ".gitignore must ignore .ci-local/"

	local ci_local="$REPO_ROOT/scripts/ci-local.ps1"
	[ -f "$ci_local" ] || fail "scripts/ci-local.ps1 must exist"
	# shellcheck disable=SC2016
	grep -Fq '$GateResults = [ordered]@{' "$ci_local" \
		|| fail "scripts/ci-local.ps1 must statically declare \$GateResults for Schema v2 receipts"
	grep -Fq 'Write-CiGateSummary' "$ci_local" \
		|| fail "scripts/ci-local.ps1 must emit Write-CiGateSummary output"
	grep -Fq 'task lint' "$ci_local" \
		|| fail "scripts/ci-local.ps1 must wrap task lint"
	grep -Fq 'task test:unit' "$ci_local" \
		|| fail "scripts/ci-local.ps1 must run task test:unit"
	# Negative / boundary: -CI mode must fail closed on 403 Forbidden / denied rather than falling back
	# shellcheck disable=SC2016
	grep -Fq '(-not $IsCI) -and' "$ci_local" \
		|| fail "scripts/ci-local.ps1 must restrict GHCR 403 Forbidden fallback strictly to non-CI local runs"
	# Negative / boundary: degraded Gate 2 must record pass-degraded rather than undegraded pass
	grep -Fq '"pass-degraded"' "$ci_local" \
		|| fail "scripts/ci-local.ps1 must record pass-degraded when Gate 2 falls back locally"
	awk '
		/^function Write-CiGateSummary / { in_summary=1; next }
		in_summary && /^}/ { in_summary=0 }
		in_summary && /\$DegradedGates -contains/ { in_degraded=1; next }
		in_degraded && /lint:bake/ && /gdtk-non-free/ { summary_ok=1 }
		/\$GateResults\["gate2_task_lint"\] = "pass-degraded"/ { in_gate2_deg=1; next }
		in_gate2_deg && /Write-Pass/ && /lint:bake/ && /gdtk-non-free/ { gate2_ok=1; in_gate2_deg=0 }
		END { if (!summary_ok || !gate2_ok) exit 1 }
	' "$ci_local" || fail "scripts/ci-local.ps1 degraded summary and Gate 2 output must name skipped lint:bake target gdtk-non-free"
	# Negative / boundary: -CI mode must fail closed if ignored fingerprint entries exceed MaxIgnoredFiles
	# shellcheck disable=SC2016
	grep -Fq 'if ($IsCI -and $skippedByCount -gt 0)' "$ci_local" \
		|| fail "scripts/ci-local.ps1 must fail closed in -CI mode when fingerprint entries are skipped by count"
	# Negative / boundary: Gate 0 must anchor scratch/ and docs/learnings/ to the repo root
	grep -Fq '|^(?:scratch|docs/learnings)/' "$ci_local" \
		|| fail "scripts/ci-local.ps1 Gate 0 must anchor scratch/ and docs/learnings/ to repo root"
	# Negative / boundary: Gate 0 must reject tracked .ci-local/ and agent leaks while allowing local .ci-local/ untracked
	# shellcheck disable=SC2016
	grep -Eq '^[[:space:]]*\$TrackedLeakPattern[[:space:]]*=.*\\\.ci-local/' "$ci_local" \
		|| fail "scripts/ci-local.ps1 Gate 0 \$TrackedLeakPattern must reject tracked .ci-local/ files"
	# shellcheck disable=SC2016
	if grep -Eq '^[[:space:]]*\$UntrackedLeakPattern[[:space:]]*=.*\\\.ci-local/' "$ci_local"; then
		fail "scripts/ci-local.ps1 Gate 0 \$UntrackedLeakPattern must allow untracked .ci-local/ receipts"
	fi
	# shellcheck disable=SC2016
	if grep -qE '\[switch\]\$(Quick|Skip)' "$ci_local"; then
		fail "scripts/ci-local.ps1 must reject/omit skip or quick switches"
	fi
	# shellcheck disable=SC2016
	grep -Fq -- '--user "$(id -u):$(id -g)"' "$REPO_ROOT/README.md" \
		|| fail "README.md must document --user \"\$(id -u):\$(id -g)\" host-UID volume usage"
}

# 6. Dynamic release BOM extraction against live docker buildx bake --print output
test_release_bom_extraction() {
	local bake_json="$TEST_TMP/bake-print.json"
	docker buildx bake -f "$REPO_ROOT/docker-bake.hcl" --print gdtk gdtk-non-free > "$bake_json" \
		|| fail "docker buildx bake --print gdtk gdtk-non-free failed"

	local hcl_tiled hcl_extruder hcl_yaml hcl_aseprite
	hcl_tiled="$(sed -n 's/^variable "TILED_VERSION" { default = "\([^"]*\)" }/\1/p' "$REPO_ROOT/docker-bake.hcl")"
	hcl_extruder="$(sed -n 's/^variable "TILE_EXTRUDER_VERSION" { default = "\([^"]*\)" }/\1/p' "$REPO_ROOT/docker-bake.hcl")"
	hcl_yaml="$(sed -n 's/^variable "YAML_VERSION" { default = "\([^"]*\)" }/\1/p' "$REPO_ROOT/docker-bake.hcl")"
	hcl_aseprite="$(sed -n 's/^variable "ASEPRITE_GIT_REF" { default = "\([^"]*\)" }/\1/p' "$REPO_ROOT/docker-bake.hcl")"

	grep -Fq "\"tiled_version\": \"$hcl_tiled\"" "$bake_json" \
		|| fail "bake --print JSON missing expected tiled_version '$hcl_tiled'"
	grep -Fq "\"tile_extruder_version\": \"$hcl_extruder\"" "$bake_json" \
		|| fail "bake --print JSON missing expected tile_extruder_version '$hcl_extruder'"
	grep -Fq "\"yaml_version\": \"$hcl_yaml\"" "$bake_json" \
		|| fail "bake --print JSON missing expected yaml_version '$hcl_yaml'"
	grep -Fq "\"aseprite-upstream\": \"docker-image://ghcr.io/kidthales/aseprite:${hcl_aseprite}-headless\"" "$bake_json" \
		|| fail "bake --print JSON missing expected aseprite-upstream context"

	if ! command -v jq >/dev/null 2>&1; then
		if [ -n "${GITHUB_ACTIONS:-}" ]; then
			fail "jq must be available in CI to verify release-bom filters"
		fi
		printf 'SKIP: jq not installed; skipping release-bom jq filter checks\n' >&2
		return 0
	fi

	local build="$REPO_ROOT/.github/workflows/build.yml"
	local f_tiled f_extruder f_yaml f_aseprite
	f_tiled="$(sed -n "s/.*TILED_VERSION=\$(printf '%s\\\\n' \"\$BAKE_JSON\" | jq -er '\(.*\)')/\1/p" "$build")"
	f_extruder="$(sed -n "s/.*TILE_EXTRUDER_VERSION=\$(printf '%s\\\\n' \"\$BAKE_JSON\" | jq -er '\(.*\)')/\1/p" "$build")"
	f_yaml="$(sed -n "s/.*YAML_VERSION=\$(printf '%s\\\\n' \"\$BAKE_JSON\" | jq -er '\(.*\)')/\1/p" "$build")"
	f_aseprite="$(sed -n "s/.*ASEPRITE_GIT_REF=\$(printf '%s\\\\n' \"\$BAKE_JSON\" | jq -er '\(.*\)')/\1/p" "$build")"
	[ -n "$f_tiled" ] && [ -n "$f_extruder" ] && [ -n "$f_yaml" ] && [ -n "$f_aseprite" ] \
		|| fail "failed to extract jq filter expressions from build.yml"

	assert_eq "$hcl_tiled" "$(jq -er "$f_tiled" "$bake_json")" "jq filter for TILED_VERSION failed"
	assert_eq "$hcl_extruder" "$(jq -er "$f_extruder" "$bake_json")" "jq filter for TILE_EXTRUDER_VERSION failed"
	assert_eq "$hcl_yaml" "$(jq -er "$f_yaml" "$bake_json")" "jq filter for YAML_VERSION failed"
	assert_eq "$hcl_aseprite" "$(jq -er "$f_aseprite" "$bake_json")" "jq filter for ASEPRITE_GIT_REF failed"

	# Boundary: digest-pinned aseprite-upstream context must still extract clean git ref
	local digest_json="$TEST_TMP/digest-bake.json"
	printf '{"target":{"gdtk-non-free":{"contexts":{"aseprite-upstream":"docker-image://ghcr.io/kidthales/aseprite:%s-headless@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}}}\n' "$hcl_aseprite" > "$digest_json"
	assert_eq "$hcl_aseprite" "$(jq -er "$f_aseprite" "$digest_json")" "jq filter must handle digest-pinned aseprite-upstream context"

	# Boundary: registry host with port and tag must extract tag, not host:port
	local port_tag_json="$TEST_TMP/port-tag-bake.json"
	printf '{"target":{"gdtk-non-free":{"contexts":{"aseprite-upstream":"docker-image://localhost:5000/aseprite:%s-headless"}}}}\n' "$hcl_aseprite" > "$port_tag_json"
	assert_eq "$hcl_aseprite" "$(jq -er "$f_aseprite" "$port_tag_json")" "jq filter must extract tag when registry includes a port"

	# Negative: registry host with port and no tag must fail closed
	local port_notag_json="$TEST_TMP/port-notag-bake.json"
	printf '{"target":{"gdtk-non-free":{"contexts":{"aseprite-upstream":"docker-image://localhost:5000/aseprite"}}}}\n' > "$port_notag_json"
	local rc=0
	jq -er "$f_aseprite" "$port_notag_json" >/dev/null 2>&1 || rc=$?
	[ "$rc" -ne 0 ] || fail "jq -er must fail when registry has port and no tag"

	# Negative: digest-only reference with no tag must fail closed
	local digest_only_json="$TEST_TMP/digest-only-bake.json"
	printf '{"target":{"gdtk-non-free":{"contexts":{"aseprite-upstream":"docker-image://ghcr.io/kidthales/aseprite@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}}}\n' > "$digest_only_json"
	rc=0
	jq -er "$f_aseprite" "$digest_only_json" >/dev/null 2>&1 || rc=$?
	[ "$rc" -ne 0 ] || fail "jq -er must fail when digest-only context omits tag"

	# Negative: empty arg must fail closed with jq -er
	local empty_json="$TEST_TMP/empty-bake.json"
	printf '{"target":{"gdtk":{"args":{"tiled_version":""}}}}\n' > "$empty_json"
	rc=0
	jq -er "$f_tiled" "$empty_json" >/dev/null 2>&1 || rc=$?
	[ "$rc" -ne 0 ] || fail "jq -er must fail when tiled_version is empty"
}

# 7. notify job needs.*.result precedence (failure > cancelled > success, skipped non-failing)
test_notify_result_precedence() {
	local build="$REPO_ROOT/.github/workflows/build.yml"

	# Verify notify runs unconditionally and depends on every other top-level job in build.yml
	awk '
		/^jobs:/ { in_jobs=1; next }
		in_jobs && /^  [A-Za-z0-9_-]+:/ {
			job=$1; sub(/:$/, "", job)
			if (job != "notify") all_jobs[job]=1
			in_notify=(job == "notify")
			next
		}
		in_notify && /^[[:space:]]*needs:[[:space:]]*\[/ {
			line=$0
			sub(/^.*\[/, "", line)
			sub(/\].*$/, "", line)
			n=split(line, arr, ",")
			for (i=1; i<=n; i++) {
				gsub(/^[[:space:]]+|[[:space:]]+$/, "", arr[i])
				if (arr[i] != "") needed[arr[i]]=1
			}
			has_needs=1
		}
		in_notify && /^[[:space:]]*if:[[:space:]]*always\(\)[[:space:]]*$/ { has_always=1 }
		END {
			if (!has_needs || !has_always) exit 1
			for (j in all_jobs) {
				if (!(j in needed)) exit 1
			}
		}
	' "$build" || fail "build.yml notify job must set if: always() and include all upstream jobs in needs"

	# Extract JOB_STATUS expression from notify job
	local raw_expr
	# shellcheck disable=SC2016
	raw_expr="$(awk '
		/^  notify:/ { in_notify=1; next }
		in_notify && /^  [A-Za-z0-9_-]+:/ { in_notify=0 }
		in_notify && /^[[:space:]]*JOB_STATUS:[[:space:]]*\$\{\{/ {
			line=$0
			sub(/^[[:space:]]*JOB_STATUS:[[:space:]]*\$\{\{[[:space:]]*/, "", line)
			sub(/[[:space:]]*\}\}[[:space:]]*$/, "", line)
			print line
			exit
		}
	' "$build")"
	[ -n "$raw_expr" ] || fail "build.yml notify job missing JOB_STATUS expression"

	# Negative: JOB_STATUS must not classify skipped as failure or cancelled, and must enforce failure > cancelled > success
	if grep -Fq 'skipped' <<< "$raw_expr"; then
		fail "build.yml notify JOB_STATUS must treat skipped upstream jobs as non-failing"
	fi
	# shellcheck disable=SC2016
	assert_eq \
		"contains(needs.*.result, 'failure') && 'failure' || (contains(needs.*.result, 'cancelled') && 'cancelled' || 'success')" \
		"$raw_expr" \
		"build.yml notify JOB_STATUS must enforce failure > cancelled > success precedence"

	# Verify shell status mapping handles success, failure, and cancelled cleanly
	awk '
		/^  notify:/ { in_notify=1; next }
		in_notify && /^  [A-Za-z0-9_-]+:/ { in_notify=0 }
		in_notify && /if \[ "\$JOB_STATUS" = "success" \]/ { has_success=1 }
		in_notify && /elif \[ "\$JOB_STATUS" = "failure" \]/ { has_failure=1 }
		in_notify && /TITLE="CI Build Cancelled:/ { has_cancelled=1 }
		END { if (!has_success || !has_failure || !has_cancelled) exit 1 }
	' "$build" || fail "build.yml notify script must handle success, failure, and cancelled JOB_STATUS values"

	# Translate extracted expression into a safe bash boolean evaluator and test truth-table cases
	local eval_expr
	eval_expr="$(printf '%s\n' "$raw_expr" | sed -E \
		-e "s/contains\(needs\.\*\.result, '([a-z]+)'\)/has_result \1/g" \
		-e "s/'([a-z]+)'/printf '%s' '\1'/g")"

	eval_notify_status() {
		local results="$1"
		RESULTS="$results" bash -c "
			has_result() {
				local target=\"\$1\" item
				for item in \$RESULTS; do
					[ \"\$item\" = \"\$target\" ] && return 0
				done
				return 1
			}
			$eval_expr
		"
	}

	assert_eq "success" "$(eval_notify_status "success success success success success success")" \
		"notify must report success when all jobs succeed"
	assert_eq "success" "$(eval_notify_status "success success skipped success skipped skipped")" \
		"notify must treat skipped merge/release-bom jobs on trusted PR as success"
	assert_eq "success" "$(eval_notify_status "success success skipped skipped skipped skipped")" \
		"notify must treat skipped non-free/merge/release-bom jobs on untrusted PR as success"
	assert_eq "success" "$(eval_notify_status "success success success success success skipped")" \
		"notify must treat skipped release-bom on main push as success"
	assert_eq "success" "$(eval_notify_status "skipped skipped skipped skipped skipped skipped")" \
		"notify boundary: all-skipped upstream jobs must remain non-failing (success)"
	assert_eq "cancelled" "$(eval_notify_status "success cancelled skipped success skipped skipped")" \
		"notify must report cancelled when any job is cancelled and none failed"
	assert_eq "failure" "$(eval_notify_status "failure skipped skipped skipped skipped skipped")" \
		"notify must report failure when lint fails and downstream jobs are skipped"
	assert_eq "failure" "$(eval_notify_status "success failure skipped cancelled skipped skipped")" \
		"notify must prioritize failure over cancelled and skipped"
	assert_eq "failure" "$(eval_notify_status "cancelled success skipped failure skipped skipped")" \
		"notify must prioritize failure over cancelled regardless of job order"
}

test_ldd_not_found_guard
test_tiled_wrapper
test_taskfile_contracts
test_clean_workflow_tags
test_repo_governance_invariants
test_trivy_platform_steps_boundaries
test_dockerfile_tmp_prune_counts_boundaries
test_release_bom_extraction
test_notify_result_precedence

printf 'PASS: all toolkit unit and boundary tests succeeded\n'
