#!/bin/bash
# Tests for launch_jupyter that need no Slurm cluster: fake sbatch, squeue,
# scontrol and jupyter-lab commands stand in for the real ones.
#
# Run from the repo root:  bash tests/run_tests.sh

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
# Run a copy, so a local site config.sh next to the real script is not used.
SCRIPT="${WORK}/launch_jupyter"
cp "${ROOT}/launch_jupyter" "${ROOT}/launch_vscode" "${ROOT}/launch_code_server" "${WORK}/"

PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; echo "----- output -----"; echo "$2"; echo "------------------"; FAIL=$((FAIL + 1)); }

# check <name> <test expression...>   e.g. check "exits 0" "$rc" -eq 0
check() {
    local name="$1"; shift
    if [ "$@" ]; then pass "${name}"; else fail "${name}" "${out:-}"; fi
}

# expect <name> <substring> <output>
expect() {
    if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail "$1 (missing: $2)" "$3"; fi
}

# --------------------------------------------------------------------------
# Fake Slurm and Jupyter
# --------------------------------------------------------------------------

FAKE="${WORK}/bin"
mkdir -p "${FAKE}"
export FAKE_STATE="${WORK}/state"
mkdir -p "${FAKE_STATE}"

# sbatch: records its arguments, writes the log the scenario asks for
# (FAKE_LOG_CONTENT) to the --output path, and prints a job ID.
cat >"${FAKE}/sbatch" <<'EOF'
#!/bin/bash
echo "$@" >"${FAKE_STATE}/sbatch_args"
out=""
for a in "$@"; do
    case "$a" in --output=*) out="${a#--output=}" ;; esac
done
if [[ -n "${FAKE_SBATCH_FAIL:-}" ]]; then
    echo "sbatch: error: Invalid partition name specified" >&2
    exit 1
fi
log="${out//%j/12345}"
[[ -n "$out" ]] && printf '%b' "${FAKE_LOG_CONTENT:-}" >"$log"
echo "12345;cluster"
EOF

# squeue: the end-time query (-o %e) gets FAKE_END; anything else gets
# whatever the scenario sets in FAKE_SQUEUE.
cat >"${FAKE}/squeue" <<'EOF'
#!/bin/bash
if [[ " $* " == *" %e "* ]]; then
    [[ -n "${FAKE_END:-}" ]] && echo "${FAKE_END}"
    exit 0
fi
[[ -n "${FAKE_SQUEUE:-}" ]] && printf '%b\n' "${FAKE_SQUEUE}"
exit 0
EOF

# scontrol: reports the job's StdOut path.
cat >"${FAKE}/scontrol" <<'EOF'
#!/bin/bash
echo "JobId=12345 JobName=jupyter StdOut=${FAKE_STDOUT:-} Command=${FAKE_COMMAND:-}"
EOF

# jupyter-lab: records its arguments and prints a URL like Jupyter does.
cat >"${FAKE}/jupyter-lab" <<'EOF'
#!/bin/bash
echo "$@" >"${FAKE_STATE}/jupyter_args"
echo "${JUPYTER_VSCODE_PROXY_USE_SOCKET:-unset}" >"${FAKE_STATE}/jupyter_proxy_socket"
env | grep '^LJ_' >"${FAKE_STATE}/jupyter_env"
port=""
for a in "$@"; do case "$a" in --port=*) port="${a#--port=}" ;; esac; done
echo "[I ServerApp] http://127.0.0.1:${port}/lab?token=abc123def456"
EOF

# code-server: records its arguments and config (and the config's
# permissions), then prints the line code-server logs once it is listening.
cat >"${FAKE}/code-server" <<'EOF'
#!/bin/bash
echo "$@" >"${FAKE_STATE}/code_server_args"
env | grep '^LJ_' >"${FAKE_STATE}/code_server_env"
conf=""
while [[ $# -gt 0 ]]; do
    case "$1" in --config) conf="$2"; shift 2 ;; *) shift ;; esac
done
cp "${conf}" "${FAKE_STATE}/code_server_config"
stat -c %a "${conf}" >"${FAKE_STATE}/code_server_config_mode"
port=$(sed -n 's/^bind-addr: 127\.0\.0\.1://p' "${conf}")
echo "[info] HTTP server listening on http://127.0.0.1:${port}/"
EOF

scancel_log="${FAKE_STATE}/scancel"
cat >"${FAKE}/scancel" <<EOF
#!/bin/bash
echo "\$@" >>"${scancel_log}"
EOF

chmod +x "${FAKE}"/*
export PATH="${FAKE}:${PATH}"

# Isolate from any real config.
export HOME="${WORK}/home"
mkdir -p "${HOME}"
export LJ_LOG_DIR="${WORK}/logs"
unset LAUNCH_JUPYTER_CONFIG XDG_CONFIG_HOME XDG_STATE_HOME SLURM_JOB_ID 2>/dev/null || true
# Sites with Lmod set BASH_ENV, which would replace the stand-in 'module'.
unset BASH_ENV ENV 2>/dev/null || true

LOG="${LJ_LOG_DIR}/jupyter-12345.log"

# --------------------------------------------------------------------------
# Tests
# --------------------------------------------------------------------------

echo "== basic options"
out=$("${SCRIPT}" --help 2>&1); rc=$?
check "--help exits 0" "$rc" -eq 0
expect "--help shows usage" "Usage: launch_jupyter" "$out"
expect "--help lists --vscode" "--vscode" "$out"

# shellcheck disable=SC2088  # a literal ~ is what the help should show
expect "--help shows the user config path, not a variable" "~/.config/launch_jupyter/config.sh" "$out"
# shellcheck disable=SC2016  # looking for a literal ${ in the output
if [[ "$out" != *'${'* ]]; then pass "--help has no unexpanded variables"
else fail "--help shows a raw variable" "$out"; fi

out=$("${SCRIPT}" -V 2>&1)
expect "-V prints version" "launch_jupyter " "$out"

out=$("${SCRIPT}" --no-such-option 2>&1); rc=$?
check "unknown option exits non-zero" "$rc" -ne 0
expect "unknown option is an error" "unknown option '--no-such-option' (see launch_jupyter --help)" "$out"
if [[ "$out" != *"Usage:"* ]]; then pass "unknown option does not dump the whole help"
else fail "unknown option printed the full help" "$out"; fi

out=$("${SCRIPT}" -c 2>&1); rc=$?
check "missing value exits non-zero" "$rc" -ne 0
expect "missing value is explained" "-c needs a value, e.g. -c 8" "$out"
out=$("${SCRIPT}" -m -t 1:00:00 2>&1)
expect "an option is not taken as a value" "-m needs a value, e.g. -m 32G" "$out"
if [[ ! -e "${FAKE_STATE}/sbatch_args" ]]; then pass "bad options submit nothing"
else fail "a job was submitted despite bad options" "$(cat "${FAKE_STATE}/sbatch_args")"; fi

echo "== launcher: Jupyter"
export FAKE_LOG_CONTENT="  ssh -J me@login.example.org me@node001 -L 8888:127.0.0.1:8888 -N\n[I ServerApp] http://127.0.0.1:8888/lab?token=0123abcd\n"
export FAKE_SQUEUE="RUNNING|None"
out=$(FAKE_END=2026-11-18T23:15:42 "${SCRIPT}" -c 2 -m 4G -t 1:00:00 -p testpart 2>&1); rc=$?
check "launcher exits 0 when Jupyter is ready" "$rc" -eq 0
expect "reports what was requested" "Submitted job 12345: 2 CPUs, 4G, 1:00:00 on testpart" "$out"
expect "prints the tunnel command" "ssh -J me@login.example.org me@node001" "$out"
expect "prints the localhost URL" "http://localhost:8888/lab?token=0123abcd" "$out"
expect "prints when the session ends" "Session ends at 2026-11-18 23:15 (time limit)" "$out"
expect "suggests --stop to finish" "launch_jupyter --stop 12345" "$out"
args=$(cat "${FAKE_STATE}/sbatch_args")
expect "passes --cpus-per-task" "--cpus-per-task=2" "$args"
expect "passes --mem" "--mem=4G" "$args"
expect "passes --time" "--time=1:00:00" "$args"
expect "passes --partition" "--partition=testpart" "$args"
expect "job name is jupyter" "--job-name=jupyter" "$args"

echo "== launcher: bold only on a terminal"
ESC=$'\033'
if [[ "$out" != *"${ESC}"* ]]; then pass "piped output has no escape codes"
else fail "piped output has escape codes" "$out"; fi
if command -v script >/dev/null 2>&1; then
    # script(1) runs the launcher on a pseudo-terminal.
    out=$(script -qec "${SCRIPT}" /dev/null 2>&1)
    expect "tunnel command is bold on a terminal" "${ESC}[1m   ssh -J me@login.example.org" "$out"
    expect "URL is bold on a terminal" "${ESC}[1m   http://localhost:8888/lab?token=0123abcd${ESC}[0m" "$out"
    out=$(FAKE_END=2026-11-18T23:15:42 script -qec "${SCRIPT}" /dev/null 2>&1)
    expect "end time is bold on a terminal" "Session ends at ${ESC}[1m2026-11-18 23:15${ESC}[0m (time limit)" "$out"
    out=$(NO_COLOR=1 script -qec "${SCRIPT}" /dev/null 2>&1)
    if [[ "$out" == *"ssh -J"* && "$out" != *"${ESC}[1m"* ]]; then pass "NO_COLOR turns bold off"
    else fail "NO_COLOR did not turn bold off" "$out"; fi
else
    echo "SKIP: script(1) not found; terminal bold not tested"
fi

echo "== launcher: extra sbatch options after --"
out=$("${SCRIPT}" -- --account=proj 2>&1)
expect "passes options after --" "--account=proj" "$(cat "${FAKE_STATE}/sbatch_args")"

echo "== launcher: Jupyter moved to another port"
# The port pick_port chose (8888) was taken before Jupyter bound it, so
# Jupyter moved to 8889; the tunnel must follow the URL, not the header.
export FAKE_LOG_CONTENT="  ssh -J me@login.example.org me@node001 -L 8888:127.0.0.1:8888 -N\n[I ServerApp] http://127.0.0.1:8889/lab?token=0123abcd\n"
out=$("${SCRIPT}" 2>&1)
expect "tunnel uses the port Jupyter bound" "me@node001 -L 8889:127.0.0.1:8889 -N" "$out"
printf '  ssh -J me@login me@node001 -L 9000:127.0.0.1:9000 -N\n[I ServerApp] http://127.0.0.1:9001/lab?token=feed\n' >"${LOG}"
out=$(FAKE_SQUEUE="12345|launch_jupyter:jupyter|RUNNING|node001|1:00:00|2026-11-18T23:15:00" \
    FAKE_STDOUT="${LOG}" "${SCRIPT}" --list 2>&1)
expect "--list tunnel uses the port Jupyter bound" "-L 9001:127.0.0.1:9001" "$out"
export FAKE_LOG_CONTENT="  ssh -J me@login.example.org me@node001 -L 8888:127.0.0.1:8888 -N\n[I ServerApp] http://127.0.0.1:8888/lab?token=0123abcd\n"

echo "== launcher: says when the job loaded a module"
if [[ "$("${SCRIPT}" 2>&1)" != *"Loaded module"* ]]; then pass "no module note when none was loaded"
else fail "module note shown though none was loaded" ""; fi
out=$(FAKE_LOG_CONTENT="Loaded module soconda/stable (jupyter-lab was not on your PATH).\n${FAKE_LOG_CONTENT}" "${SCRIPT}" 2>&1)
expect "launcher shows the module the job loaded" "Loaded module soconda/stable (jupyter-lab was not on your PATH)." "$out"

echo "== launcher: placeholder text is not mistaken for the URL"
export FAKE_LOG_CONTENT="2. Open the URL with the token that Jupyter prints below, using localhost\n"
export FAKE_SQUEUE="RUNNING|None"
out=$(LJ_WAIT=1 timeout 20 "${SCRIPT}" 2>&1)
if [[ "$out" != *"Then open in your browser"* ]]; then pass "no URL reported before Jupyter prints one"
else fail "reported a URL from header text" "$out"; fi

echo "== launcher: job fails before Jupyter starts"
export FAKE_LOG_CONTENT="Traceback (most recent call last):\nKeyError: 'so_root'\n"
export FAKE_SQUEUE=""
out=$("${SCRIPT}" 2>&1); rc=$?
check "launcher exits non-zero when the job dies" "$rc" -ne 0
expect "explains the job ended" "ended before it was ready" "$out"
expect "shows the end of the log" "KeyError: 'so_root'" "$out"

echo "== launcher: sbatch rejects the job"
out=$(FAKE_SBATCH_FAIL=1 "${SCRIPT}" 2>&1); rc=$?
check "sbatch failure exits non-zero" "$rc" -ne 0
expect "sbatch failure is reported" "sbatch failed" "$out"

echo "== launcher: log directory is private"
ready_log="  ssh -J me@login me@node001 -L 8888:127.0.0.1:8888 -N\n[I ServerApp] http://127.0.0.1:8888/lab?token=0123abcd\n"
# New directory (with missing parents): created 700.
newdir="${WORK}/state/new/launch_jupyter"
FAKE_LOG_CONTENT="${ready_log}" FAKE_SQUEUE="RUNNING|None" LJ_LOG_DIR="${newdir}" "${SCRIPT}" >/dev/null 2>&1
check "new log directory is private (got $(stat -c %a "${newdir}" 2>/dev/null))" \
    "$(stat -c %a "${newdir}" 2>/dev/null)" = 700
# Existing open directory (as left by older versions): tightened to 700.
opendir="${WORK}/openlogs"
mkdir -p "${opendir}"; chmod 755 "${opendir}"
FAKE_LOG_CONTENT="${ready_log}" FAKE_SQUEUE="RUNNING|None" LJ_LOG_DIR="${opendir}" "${SCRIPT}" >/dev/null 2>&1
check "existing log directory made private (got $(stat -c %a "${opendir}"))" \
    "$(stat -c %a "${opendir}")" = 700
# Directory owned by someone else: warns and carries on; -w 0 stops the
# launcher after one poll. Normally a link to root-owned /usr. As root (CI
# containers) /usr would be "ours" and get chmod 700, so use a directory
# given to another user instead.
if (( $(id -u) == 0 )); then
    mkdir "${WORK}/notmine"; chown 65534 "${WORK}/notmine"
else
    ln -s /usr "${WORK}/notmine"
fi
out=$(FAKE_SQUEUE="RUNNING|None" LJ_LOG_DIR="${WORK}/notmine" "${SCRIPT}" -w 0 2>&1)
expect "warns when the log directory is not the user's" "is not yours, so it cannot be made private" "$out"

echo "== launcher: no jupyter-lab and no module"
out=$(PATH="${FAKE}:/usr/bin:/bin" bash -c "mv '${FAKE}/jupyter-lab' '${FAKE}/jl.off'; '${SCRIPT}' 2>&1; echo rc=\$?; mv '${FAKE}/jl.off' '${FAKE}/jupyter-lab'")
expect "refuses without jupyter-lab or a module" "jupyter-lab is not on PATH and no module is configured" "$out"
check "nothing submitted without jupyter-lab" "$(grep -c 'rc=1' <<<"$out")" -eq 1

echo "== launcher: VS Code and code-server need no Jupyter"
# Run the launcher with no jupyter-lab on PATH and no module configured.
# PATH is limited so a real jupyter-lab (e.g. the tester's own) is not found.
no_jupyter() {  # <fake log content> <command...>; sets out and rc
    local log="$1"; shift
    rm -f "${FAKE_STATE}/sbatch_args"
    mv "${FAKE}/jupyter-lab" "${FAKE}/jl.off"
    out=$(PATH="${FAKE}:/usr/bin:/bin" FAKE_LOG_CONTENT="${log}" FAKE_SQUEUE="RUNNING|None" \
        LJ_MODULE='' "$@" 2>&1); rc=$?
    mv "${FAKE}/jl.off" "${FAKE}/jupyter-lab"
}
no_jupyter "VS Code session ready on node007\n" "${SCRIPT}" --vscode
check "--vscode works without jupyter-lab or a module" "$rc" -eq 0
expect "--vscode submits without Jupyter" "--job-name=vscode" "$(cat "${FAKE_STATE}/sbatch_args" 2>/dev/null)"
no_jupyter "  ssh -J me@login me@node001 -L 8890:127.0.0.1:8890 -N\nPassword: 0123abcd\n[info] HTTP server listening on http://127.0.0.1:8890/\n" \
    "${SCRIPT}" --code-server
check "--code-server works without jupyter-lab or a module" "$rc" -eq 0
expect "--code-server submits without Jupyter" "--job-name=code-server" "$(cat "${FAKE_STATE}/sbatch_args" 2>/dev/null)"

echo "== launcher: no code-server and no module"
rm -f "${FAKE_STATE}/sbatch_args"
out=$(PATH="${FAKE}:/usr/bin:/bin" bash -c "mv '${FAKE}/code-server' '${FAKE}/cs.off'; '${SCRIPT}' --code-server 2>&1; echo rc=\$?; mv '${FAKE}/cs.off' '${FAKE}/code-server'")
expect "refuses without code-server or a module" "code-server is not on PATH and no module is configured; install it" "$out"
expect "exits non-zero without code-server" "rc=1" "$out"
check "nothing submitted without code-server" ! -e "${FAKE_STATE}/sbatch_args"

echo "== launcher: code-server"
out=$(FAKE_LOG_CONTENT="Environment: /opt/cs\n  ssh -J me@login.example.org me@node001 -L 8890:127.0.0.1:8890 -N\nPassword: 0123abcd\n[info] HTTP server listening on http://127.0.0.1:8890/\n" \
    "${SCRIPT}" --code-server 2>&1); rc=$?
check "--code-server exits 0 when ready" "$rc" -eq 0
expect "job name is code-server" "--job-name=code-server" "$(cat "${FAKE_STATE}/sbatch_args")"
expect "code-server tunnel command" "me@node001 -L 8890:127.0.0.1:8890 -N" "$out"
expect "code-server URL" "http://localhost:8890/" "$out"
expect "code-server password" "password: 0123abcd" "$out"

echo "== launcher: VS Code"
export FAKE_LOG_CONTENT="VS Code session ready on node007\n"
export FAKE_SQUEUE="RUNNING|None"
out=$(LJ_SSH_HOST_PATTERN='node*' LJ_LOGIN_HOST=login.example.org "${SCRIPT}" --vscode 2>&1); rc=$?
check "--vscode exits 0 when ready" "$rc" -eq 0
expect "prints ssh config host pattern" "Host node*" "$out"
expect "prints ProxyJump" "ProxyJump" "$out"
expect "suggests not following symlinks in search" '"search.followSymlinks": false' "$out"
expect "names the node to connect to" "enter node007" "$out"
expect "job name is vscode" "--job-name=vscode" "$(cat "${FAKE_STATE}/sbatch_args")"

echo "== shortcuts: launch_vscode and launch_code_server"
# Run them through symlinks in another directory, as an install in
# /usr/local/bin would, to check they find the launch_jupyter beside them.
linkbin="${WORK}/linkbin"
mkdir -p "${linkbin}"
ln -s "${WORK}/launch_vscode" "${linkbin}/launch_vscode"
ln -s "${WORK}/launch_code_server" "${linkbin}/launch_code_server"
rm -f "${FAKE_STATE}/sbatch_args"
out=$("${linkbin}/launch_vscode" -t 2:00:00 2>&1); rc=$?
check "launch_vscode exits 0 when ready" "$rc" -eq 0
expect "launch_vscode starts a VS Code session" "enter node007" "$out"
args=$(cat "${FAKE_STATE}/sbatch_args" 2>/dev/null)
expect "launch_vscode submits a vscode job" "--job-name=vscode" "$args"
expect "launch_vscode passes options through" "--time=2:00:00" "$args"
out=$(FAKE_LOG_CONTENT="  ssh -J me@login me@node001 -L 8890:127.0.0.1:8890 -N\nPassword: 0123abcd\n[info] HTTP server listening on http://127.0.0.1:8890/\n" \
    "${linkbin}/launch_code_server" 2>&1); rc=$?
check "launch_code_server exits 0 when ready" "$rc" -eq 0
expect "launch_code_server submits a code-server job" "--job-name=code-server" "$(cat "${FAKE_STATE}/sbatch_args")"
expect "launch_code_server prints the password" "password: 0123abcd" "$out"
no_jupyter "VS Code session ready on node007\n" "${linkbin}/launch_vscode"
check "launch_vscode works without jupyter-lab or a module" "$rc" -eq 0
expect "launch_vscode submits without Jupyter" "--job-name=vscode" "$(cat "${FAKE_STATE}/sbatch_args" 2>/dev/null)"

echo "== --list"
printf 'Environment: /opt/envs/lab\n  ssh -J me@login me@node001 -L 9000:127.0.0.1:9000 -N\n[I ServerApp] http://127.0.0.1:9000/lab?token=feed\n' >"${LOG}"
out=$(FAKE_SQUEUE="12345|launch_jupyter:jupyter|RUNNING|node001|1:00:00|2026-11-18T23:15:00|8|64G|jupyter\n99|other|RUNNING|node002|2:00|2026-11-19T01:00:00|1|1G|main" \
    FAKE_STDOUT="${LOG}" "${SCRIPT}" --list 2>&1)
expect "--list shows the session" "Job 12345 (jupyter) running on node001" "$out"
expect "--list shows the resources" "resources: 8 CPUs, 64G, partition jupyter" "$out"
expect "--list shows the environment" "env:     /opt/envs/lab" "$out"
expect "--list shows the URL" "http://localhost:9000/lab?token=feed" "$out"
expect "--list shows the end time" "ends:    2026-11-18 23:15 (time limit)" "$out"
if [[ "$out" != *"Job 99"* ]]; then pass "--list ignores other jobs"; else fail "--list showed an unrelated job" "$out"; fi
if [[ "$out" != *" min)"* ]]; then pass "--list gives no warning with an hour left"
else fail "--list warned with an hour left" "$out"; fi
out=$(FAKE_SQUEUE="12345|launch_jupyter:jupyter|RUNNING|node001|42:10|2026-11-18T23:15:00" \
    FAKE_STDOUT="${LOG}" "${SCRIPT}" --list 2>&1)
expect "--list warns when under an hour is left" "ends:    2026-11-18 23:15 (time limit, in 42 min); save your work" "$out"
out=$(FAKE_SQUEUE="12345|launch_jupyter:jupyter|RUNNING|node001|1-00:30:00|2026-11-19T23:15:00" \
    FAKE_STDOUT="${LOG}" "${SCRIPT}" --list 2>&1)
if [[ "$out" != *" min)"* ]]; then pass "--list reads days in the time left"
else fail "--list misread a time left with days" "$out"; fi
out=$(FAKE_SQUEUE="12345|launch_jupyter:jupyter|PENDING||1:00:00|N/A|1|2G|jupyter,main" "${SCRIPT}" --list 2>&1)
expect "--list says 1 CPU, not 1 CPUs" "resources: 1 CPU, 2G, partition jupyter,main" "$out"
out=$(FAKE_SQUEUE="" "${SCRIPT}" --list 2>&1)
expect "--list with nothing running" "No running sessions" "$out"
printf '  ssh -J me@login me@node001 -L 9000:127.0.0.1:9000 -N\n' >"${LOG}"
out=$(FAKE_SQUEUE="12345|launch_jupyter:jupyter|RUNNING|node001|1:00:00|N/A" FAKE_STDOUT="${LOG}" "${SCRIPT}" --list 2>&1)
expect "--list keeps the header port before Jupyter is up" "-L 9000:127.0.0.1:9000 -N" "$out"
printf 'Environment: /opt/cs\n  ssh -J me@login me@node001 -L 9100:127.0.0.1:9100 -N\nPassword: beef\n[info] HTTP server listening on http://127.0.0.1:9100/\n' >"${LOG}"
out=$(FAKE_SQUEUE="12345|launch_jupyter:code-server|RUNNING|node001|1:00:00|N/A|8|64G|jupyter" \
    FAKE_STDOUT="${LOG}" "${SCRIPT}" --list 2>&1)
expect "--list shows a code-server session" "Job 12345 (code-server) running on node001" "$out"
expect "--list shows the code-server URL" "browser: http://localhost:9100/" "$out"
expect "--list shows the code-server password" "password: beef" "$out"

echo "== --stop"
rm -f "${scancel_log}"
out=$(FAKE_SQUEUE="12345|launch_jupyter:jupyter|RUNNING|node001|1:00:00|N/A\n99|other|RUNNING|node002|2:00|N/A" \
    "${SCRIPT}" --stop 2>&1); rc=$?
check "--stop with one session exits 0" "$rc" -eq 0
expect "--stop cancels the only session" "Stopped job 12345 (jupyter)" "$out"
check "--stop called scancel on that job only" "$(cat "${scancel_log}" 2>/dev/null)" = 12345

rm -f "${scancel_log}"
two="12345|launch_jupyter:jupyter|RUNNING|node001|1:00:00|N/A\n12346|launch_jupyter:vscode|PENDING||2:00|N/A"
out=$(FAKE_SQUEUE="${two}" "${SCRIPT}" --stop 2>&1); rc=$?
check "--stop with two sessions exits non-zero" "$rc" -ne 0
expect "--stop lists the choices" "launch_jupyter --stop 12346" "$out"
check "--stop with two sessions cancels nothing" ! -e "${scancel_log}"

out=$(FAKE_SQUEUE="${two}" "${SCRIPT}" --stop 12346 2>&1)
expect "--stop JOBID cancels that session" "Stopped job 12346 (vscode)" "$out"

rm -f "${scancel_log}"
out=$(FAKE_SQUEUE="${two}\n99|other|RUNNING|node002|2:00|N/A" "${SCRIPT}" --stop 99 2>&1); rc=$?
check "--stop refuses a job that is not a session" "$rc" -ne 0
expect "--stop explains the refusal" "job 99 is not one of your sessions" "$out"
check "--stop did not cancel job 99" ! -e "${scancel_log}"

out=$("${SCRIPT}" --stop abc 2>&1)
expect "--stop rejects a non-numeric ID" "--stop takes a job ID (a number), not 'abc'" "$out"

rm -f "${scancel_log}"
out=$(FAKE_SQUEUE="${two}" "${SCRIPT}" --stop-all 2>&1)
expect "--stop-all stops the first" "Stopped job 12345 (jupyter)" "$out"
expect "--stop-all stops the second" "Stopped job 12346 (vscode)" "$out"
check "--stop-all called scancel twice" "$(wc -l <"${scancel_log}")" -eq 2

out=$(FAKE_SQUEUE="" "${SCRIPT}" --stop 2>&1); rc=$?
check "--stop with nothing running exits 0" "$rc" -eq 0
expect "--stop with nothing running says so" "No running sessions" "$out"

echo "== job mode: Jupyter"
JOBLOG="${WORK}/job.log"
: >"${JOBLOG}"; chmod 644 "${JOBLOG}"
out=$(SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODULE='' LJ_MODULEPATH='' \
    LJ_LOGIN_HOST=login.example.org LJ_IDLE_TIMEOUT=0 FAKE_STDOUT="${JOBLOG}" \
    FAKE_END=2026-11-18T23:15:00 "${SCRIPT}" --job 2>&1); rc=$?
check "job mode runs jupyter-lab" "$rc" -eq 0
expect "job header has the ssh tunnel" "ssh -J ${USER:-$(id -un)}@login.example.org" "$out"
expect "job header has the end time" "Session ends at 2026-11-18 23:15" "$out"
jargs=$(cat "${FAKE_STATE}/jupyter_args")
expect "jupyter binds to 127.0.0.1 only" "--ip=127.0.0.1" "$jargs"
expect "jupyter does not open a browser" "--no-browser" "$jargs"
if [[ "$jargs" != *"shutdown_no_activity_timeout"* ]]; then pass "idle shutdown off by default"
else fail "idle shutdown enabled by default" "$jargs"; fi
perm=$(stat -c %a "${JOBLOG}")
check "job log made private (600, got $perm)" "$perm" = 600

echo "== job mode: loads the module when jupyter-lab is not on PATH"
# A stand-in 'module' command whose load puts jupyter-lab on PATH.
modbin="${WORK}/modbin"
mkdir -p "${modbin}"
mv "${FAKE}/jupyter-lab" "${modbin}/jupyter-lab"
# PATH is limited so a real jupyter-lab (e.g. from the tester's own
# environment) is not found instead.
out=$(export MODBIN="${modbin}"
    # shellcheck disable=SC2329  # exported for the script under test to call
    module() { [[ "$1" == load ]] && export PATH="${MODBIN}:${PATH}"; return 0; }
    export -f module
    PATH="${FAKE}:/usr/bin:/bin" SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODULE=test/jupyter LJ_MODULEPATH='' \
    LJ_LOGIN_HOST=x LJ_IDLE_TIMEOUT=0 FAKE_STDOUT="${JOBLOG}" "${SCRIPT}" --job 2>&1); rc=$?
mv "${modbin}/jupyter-lab" "${FAKE}/jupyter-lab"
check "job mode runs jupyter-lab from the module" "$rc" -eq 0
expect "job log says the module was loaded" "Loaded module test/jupyter (jupyter-lab was not on your PATH)." "$out"

echo "== job mode: code-server"
out=$(SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=code-server LJ_MODULE='' LJ_MODULEPATH='' \
    LJ_LOGIN_HOST=login.example.org FAKE_STDOUT="${JOBLOG}" TMPDIR="${WORK}" \
    "${SCRIPT}" --job 2>&1); rc=$?
check "job mode runs code-server" "$rc" -eq 0
expect "code-server job header" "(code-server)" "$out"
expect "code-server job has the ssh tunnel" "ssh -J ${USER:-$(id -un)}@login.example.org" "$out"
pw=$(sed -n 's/^Password: //p' <<<"$out")
check "random 48-character password (got ${#pw})" "${#pw}" -eq 48
csconf=$(cat "${FAKE_STATE}/code_server_config")
expect "code-server binds to 127.0.0.1 only" "bind-addr: 127.0.0.1:" "$csconf"
expect "code-server uses password auth" "auth: password" "$csconf"
expect "code-server gets the printed password" "password: ${pw}" "$csconf"
check "code-server config is private" "$(cat "${FAKE_STATE}/code_server_config_mode")" = 600
if compgen -G "${WORK}/launch_jupyter-code-server.*" >/dev/null; then
    fail "code-server config left behind" "$(ls "${WORK}"/launch_jupyter-code-server.*)"
else pass "code-server config removed when the job ends"; fi
expect "code-server telemetry off" "--disable-telemetry" "$(cat "${FAKE_STATE}/code_server_args")"
expect "code-server extensions go in the user's directory" \
    "--extensions-dir ${HOME}/.local/share/code-server/extensions" "$(cat "${FAKE_STATE}/code_server_args")"

echo "== job mode: code-server missing"
out=$(PATH="${FAKE}:/usr/bin:/bin" bash -c "mv '${FAKE}/code-server' '${FAKE}/cs.off'
    SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=code-server LJ_MODULE='' LJ_MODULEPATH='' \
    LJ_LOGIN_HOST=x FAKE_STDOUT='${JOBLOG}' '${SCRIPT}' --job 2>&1; echo rc=\$?
    mv '${FAKE}/cs.off' '${FAKE}/code-server'")
expect "job explains code-server is missing" "code-server is not on PATH and no module is configured (set LJ_CODE_SERVER_MODULE or use -M)" "$out"
expect "job fails without code-server" "rc=1" "$out"

echo "== job mode: idle timeout"
SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODULE='' LJ_MODULEPATH='' LJ_LOGIN_HOST=x \
    LJ_IDLE_TIMEOUT=30 FAKE_STDOUT="${JOBLOG}" "${SCRIPT}" --job >/dev/null 2>&1
jargs=$(cat "${FAKE_STATE}/jupyter_args")
expect "idle timeout sets server shutdown (1800 s)" "--ServerApp.shutdown_no_activity_timeout=1800" "$jargs"
expect "idle timeout culls kernels" "--MappingKernelManager.cull_idle_timeout=1800" "$jargs"
check "a code-server card would use a private socket" "$(cat "${FAKE_STATE}/jupyter_proxy_socket")" = true

echo "== job mode: VS Code cleanup stops only VS Code server processes"
fakeserver_dir="${WORK}/home/.vscode-server/cli/servers/Stable-x/server"
mkdir -p "${fakeserver_dir}"
# A stand-in VS Code server: a copy of bash whose executable lives under
# .vscode-server/, blocking on a FIFO with the read builtin (no child
# process). Not a copy of sleep: multi-call coreutils builds (e.g. uutils
# on newer Ubuntu) pick the tool from the file name and refuse "node".
fifo="${WORK}/fake-server.fifo"
mkfifo "${fifo}"
cp "$(readlink -f "$(command -v bash)")" "${fakeserver_dir}/node"
# shellcheck disable=SC2016  # $1 is expanded by the stand-in bash, not here
"${fakeserver_dir}/node" -c 'read -r -t 300 _ <>"$1"' fake-server "${fifo}" &
vs_pid=$!
sleep 300 &
other_pid=$!
sleep 0.5
if kill -0 "${vs_pid}" 2>/dev/null && [[ "$(readlink "/proc/${vs_pid}/exe")" == */.vscode-server/* ]]; then
    pass "stand-in VS Code server is running"
else
    fail "stand-in VS Code server did not start, so the cleanup test would be meaningless" \
        "exe: $(readlink "/proc/${vs_pid}/exe" 2>&1)"
fi
# squeue lists only this job (12345): no other vscode job shares the server.
FAKE_SQUEUE="12345|launch_jupyter:vscode" SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=vscode LJ_LOGIN_HOST=x \
    FAKE_STDOUT="${JOBLOG}" "${SCRIPT}" --job >"${WORK}/vscode_job.out" 2>&1 &
job_pid=$!
for _ in $(seq 1 50); do grep -q "session ready" "${WORK}/vscode_job.out" && break; sleep 0.1; done
kill -TERM "${job_pid}"
wait "${job_pid}" 2>/dev/null
sleep 0.5
if kill -0 "${vs_pid}" 2>/dev/null; then fail "VS Code server still running after job ended" "$(cat "${WORK}/vscode_job.out")"
else pass "VS Code server stopped when the job ended"; fi
if kill -0 "${other_pid}" 2>/dev/null; then pass "unrelated process left running"; kill "${other_pid}"
else fail "an unrelated process was killed" ""; fi
expect "cleanup is logged" "stopped 1 VS Code server process(es)" "$(cat "${WORK}/vscode_job.out")"

echo "== job mode: VS Code cleanup leaves a server another vscode job is using"
# shellcheck disable=SC2016  # $1 is expanded by the stand-in bash, not here
"${fakeserver_dir}/node" -c 'read -r -t 300 _ <>"$1"' fake-server "${fifo}" &
vs_pid=$!
sleep 0.5
# squeue lists this job and another vscode job (12399) on the same node.
FAKE_SQUEUE="12345|launch_jupyter:vscode\n12399|launch_jupyter:vscode" SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=vscode LJ_LOGIN_HOST=x \
    FAKE_STDOUT="${JOBLOG}" "${SCRIPT}" --job >"${WORK}/vscode_job.out" 2>&1 &
job_pid=$!
for _ in $(seq 1 50); do grep -q "session ready" "${WORK}/vscode_job.out" && break; sleep 0.1; done
kill -TERM "${job_pid}"
wait "${job_pid}" 2>/dev/null
sleep 0.5
if kill -0 "${vs_pid}" 2>/dev/null; then pass "VS Code server left running for the other job"; kill "${vs_pid}"
else fail "VS Code server stopped although another vscode job uses it" "$(cat "${WORK}/vscode_job.out")"; fi
expect "says which job it was left for" "left the VS Code server on" "$(cat "${WORK}/vscode_job.out")"
expect "names the other job" "vscode job(s) 12399." "$(cat "${WORK}/vscode_job.out")"

echo "== job mode: VS Code cleanup does not wait for jobs of other kinds"
# shellcheck disable=SC2016  # $1 is expanded by the stand-in bash, not here
"${fakeserver_dir}/node" -c 'read -r -t 300 _ <>"$1"' fake-server "${fifo}" &
vs_pid=$!
sleep 0.5
# squeue lists this job and a job that is not a vscode job (12400) on the
# same node: nothing would stop the server later, so this job does.
FAKE_SQUEUE="12345|launch_jupyter:vscode\n12400|(null)" SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=vscode LJ_LOGIN_HOST=x \
    FAKE_STDOUT="${JOBLOG}" "${SCRIPT}" --job >"${WORK}/vscode_job.out" 2>&1 &
job_pid=$!
for _ in $(seq 1 50); do grep -q "session ready" "${WORK}/vscode_job.out" && break; sleep 0.1; done
kill -TERM "${job_pid}"
wait "${job_pid}" 2>/dev/null
sleep 0.5
if readlink "/proc/${vs_pid}/exe" >/dev/null 2>&1; then
    fail "VS Code server left running beside a job that will not stop it" "$(cat "${WORK}/vscode_job.out")"; kill "${vs_pid}"
else pass "VS Code server stopped although a job of another kind is on the node"; fi

echo "== job mode: VS Code cleanup also stops what the server started"
# The stand-in server starts a child (a sleep, as a kernel or a terminal
# command would be) that is not itself a VS Code binary.
# shellcheck disable=SC2016  # expanded by the stand-in bash, not here
"${fakeserver_dir}/node" -c 'sleep 300 & read -r -t 300 _ <>"$1"' fake-server "${fifo}" &
vs_pid=$!
sleep 0.5
child_pid=$(pgrep -P "${vs_pid}" | head -n1)
check "stand-in server has a child process" -n "${child_pid}"
FAKE_SQUEUE="12345|launch_jupyter:vscode" SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=vscode LJ_LOGIN_HOST=x \
    FAKE_STDOUT="${JOBLOG}" "${SCRIPT}" --job >"${WORK}/vscode_job.out" 2>&1 &
job_pid=$!
for _ in $(seq 1 50); do grep -q "session ready" "${WORK}/vscode_job.out" && break; sleep 0.1; done
kill -TERM "${job_pid}"
wait "${job_pid}" 2>/dev/null
wait "${vs_pid}" 2>/dev/null
# Not kill -0: where nothing reaps orphans (a container with no init) the
# stopped child stays as a zombie, which kill -0 still finds. A process that
# has exited has no exe link.
if readlink "/proc/${child_pid}/exe" >/dev/null 2>&1; then fail "a process the server started outlived the job" "$(cat "${WORK}/vscode_job.out")"; kill "${child_pid}"
else pass "process started by the server stopped too"; fi
expect "cleanup counts what the server started" "stopped 1 VS Code server process(es) and 1 they started" "$(cat "${WORK}/vscode_job.out")"

echo "== job mode: VS Code idle release"
# No VS Code server is running: with a 2-"minute" idle timeout (a minute is
# 1 s here) the job ends by itself.
FAKE_SQUEUE="12345|launch_jupyter:vscode" SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=vscode LJ_LOGIN_HOST=x \
    LJ_IDLE_TIMEOUT=2 LJ_TEST_MINUTE=1 FAKE_STDOUT="${JOBLOG}" \
    timeout 20 "${SCRIPT}" --job >"${WORK}/vscode_job.out" 2>&1; rc=$?
check "idle vscode job ends by itself (rc $rc)" "$rc" -eq 0
expect "idle release is announced" "Idle release: on, after 2 minutes" "$(cat "${WORK}/vscode_job.out")"
expect "idle release is logged" "for 2 minutes: ending the job." "$(cat "${WORK}/vscode_job.out")"
# With a server running, the job is still there after the timeout.
# shellcheck disable=SC2016  # expanded by the stand-in bash, not here
"${fakeserver_dir}/node" -c 'read -r -t 300 _ <>"$1"' fake-server "${fifo}" &
vs_pid=$!
FAKE_SQUEUE="12345|launch_jupyter:vscode" SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=vscode LJ_LOGIN_HOST=x \
    LJ_IDLE_TIMEOUT=2 LJ_TEST_MINUTE=1 FAKE_STDOUT="${JOBLOG}" \
    "${SCRIPT}" --job >"${WORK}/vscode_job.out" 2>&1 &
job_pid=$!
sleep 5
if kill -0 "${job_pid}" 2>/dev/null; then pass "vscode job stays while a server is running"
else fail "vscode job ended although a server was running" "$(cat "${WORK}/vscode_job.out")"; fi
kill -TERM "${job_pid}" 2>/dev/null; wait "${job_pid}" 2>/dev/null; wait "${vs_pid}" 2>/dev/null

echo "== job mode: code-server idle timeout"
SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=code-server LJ_MODULE='' LJ_MODULEPATH='' \
    LJ_LOGIN_HOST=x LJ_IDLE_TIMEOUT=30 FAKE_STDOUT="${JOBLOG}" TMPDIR="${WORK}" \
    "${SCRIPT}" --job >/dev/null 2>&1
expect "idle timeout is passed to code-server" "--idle-timeout-seconds 1800" "$(cat "${FAKE_STATE}/code_server_args")"
SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=code-server LJ_MODULE='' LJ_MODULEPATH='' \
    LJ_LOGIN_HOST=x LJ_IDLE_TIMEOUT=1 FAKE_STDOUT="${JOBLOG}" TMPDIR="${WORK}" \
    "${SCRIPT}" --job >/dev/null 2>&1
expect "1 minute becomes 61 s (code-server needs more than 60)" "--idle-timeout-seconds 61" "$(cat "${FAKE_STATE}/code_server_args")"

echo "== job mode: the launcher's settings stay out of the session"
# A terminal inside the session must not inherit them, or a launch from it
# would pick up this session's mode, module and idle timeout.
SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=jupyter LJ_MODULE='' LJ_MODULEPATH='' LJ_LOGIN_HOST=x \
    LJ_IDLE_TIMEOUT=30 LJ_SCRIPT_DIR=/opt/lj FAKE_STDOUT="${JOBLOG}" "${SCRIPT}" --job >/dev/null 2>&1
leaked=$(grep -E '^LJ_(FROM_LAUNCHER|MODE|MODULE|IDLE_TIMEOUT|SCRIPT_DIR|LOGIN_HOST)=' "${FAKE_STATE}/jupyter_env" | paste -sd' ')
check "Jupyter does not inherit the launcher's settings (got '${leaked}')" -z "${leaked}"
expect "the idle timeout was still applied" "shutdown_no_activity_timeout=1800" "$(cat "${FAKE_STATE}/jupyter_args")"
SLURM_JOB_ID=12345 LJ_FROM_LAUNCHER=1 LJ_MODE=code-server LJ_MODULE='' LJ_MODULEPATH='' LJ_LOGIN_HOST=x \
    LJ_IDLE_TIMEOUT=30 FAKE_STDOUT="${JOBLOG}" TMPDIR="${WORK}" "${SCRIPT}" --job >/dev/null 2>&1
leaked=$(grep -E '^LJ_(FROM_LAUNCHER|MODE|MODULE|IDLE_TIMEOUT|SCRIPT_DIR|LOGIN_HOST)=' "${FAKE_STATE}/code_server_env" | paste -sd' ')
check "code-server does not inherit the launcher's settings (got '${leaked}')" -z "${leaked}"

echo "== launcher: numbers are checked before submitting"
export FAKE_LOG_CONTENT="${ready_log}" FAKE_SQUEUE="RUNNING|None"
for bad in "-w 5m" "-w abc" "-c lots" "-i soon"; do
    rm -f "${FAKE_STATE}/sbatch_args"
    # shellcheck disable=SC2086  # the option and its value are two words
    out=$("${SCRIPT}" ${bad} 2>&1); rc=$?
    expect "${bad} is rejected" "must be a whole number, not '${bad#* }'" "$out"
    check "${bad} submits nothing" ! -e "${FAKE_STATE}/sbatch_args"
done
out=$(LJ_LOG_KEEP_DAYS=forever "${SCRIPT}" 2>&1)
expect "a bad LJ_LOG_KEEP_DAYS is rejected" "LJ_LOG_KEEP_DAYS must be a whole number" "$out"

echo "== launcher: sessions are tagged, not recognised by name"
"${SCRIPT}" >/dev/null 2>&1
expect "Jupyter job is tagged" "--comment=launch_jupyter:jupyter" "$(cat "${FAKE_STATE}/sbatch_args")"
out=$(FAKE_SQUEUE="77|(null)|RUNNING|node001|1:00:00|N/A|1|1G|main" "${SCRIPT}" --list 2>&1)
expect "--list ignores an untagged job" "No running sessions" "$out"

echo "== launcher: says when a session is already running"
out=$(FAKE_SQUEUE="12300|launch_jupyter:jupyter|RUNNING|node001|1:00:00|N/A|8|64G|jupyter" "${SCRIPT}" 2>&1)
expect "notes the running session" "Note: you already have a session running (job 12300); see launch_jupyter --list." "$out"
out=$(FAKE_SQUEUE="12300|launch_jupyter:jupyter|RUNNING|node001|1:00:00|N/A|8|64G|jupyter\n12301|launch_jupyter:vscode|RUNNING|node001|1:00:00|N/A|8|64G|jupyter" "${SCRIPT}" 2>&1)
expect "notes several running sessions" "Note: you already have sessions running (jobs 12300 12301); see launch_jupyter --list." "$out"
out=$("${SCRIPT}" 2>&1)
if [[ "$out" != *"already have a session"* ]]; then pass "no note when nothing is running"
else fail "noted a session though none is running" "$out"; fi

echo "== launcher: old logs are removed"
touch -d '40 days ago' "${LJ_LOG_DIR}/jupyter-111.log" "${LJ_LOG_DIR}/keep-me.txt"
touch -d '5 days ago' "${LJ_LOG_DIR}/jupyter-222.log"
"${SCRIPT}" >/dev/null 2>&1
check "a 40-day-old log is removed" ! -e "${LJ_LOG_DIR}/jupyter-111.log"
check "a 5-day-old log is kept" -e "${LJ_LOG_DIR}/jupyter-222.log"
check "other files in the log directory are left alone" -e "${LJ_LOG_DIR}/keep-me.txt"
touch -d '40 days ago' "${LJ_LOG_DIR}/jupyter-111.log"
LJ_LOG_KEEP_DAYS=0 "${SCRIPT}" >/dev/null 2>&1
check "LJ_LOG_KEEP_DAYS=0 keeps old logs" -e "${LJ_LOG_DIR}/jupyter-111.log"
rm -f "${LJ_LOG_DIR}/jupyter-111.log" "${LJ_LOG_DIR}/jupyter-222.log" "${LJ_LOG_DIR}/keep-me.txt"

echo "== launcher: --dir"
mkdir -p "${WORK}/proj"
"${SCRIPT}" -d "${WORK}/proj" >/dev/null 2>&1
expect "--dir is passed to sbatch" "--chdir=$(readlink -f "${WORK}/proj")" "$(cat "${FAKE_STATE}/sbatch_args")"
"${SCRIPT}" >/dev/null 2>&1
if [[ "$(cat "${FAKE_STATE}/sbatch_args")" != *"--chdir"* ]]; then pass "no --chdir without --dir"
else fail "--chdir passed without --dir" "$(cat "${FAKE_STATE}/sbatch_args")"; fi
out=$("${SCRIPT}" -d "${WORK}/no-such-dir" 2>&1); rc=$?
check "--dir refuses a missing directory" "$rc" -ne 0
expect "--dir explains the refusal" "is not a directory" "$out"

echo "== launcher: site message"
out=$(LJ_SITE_MESSAGE="Scratch is purged after 30 days." "${SCRIPT}" 2>&1)
expect "site message is shown" "Scratch is purged after 30 days." "$out"
out=$(LJ_SITE_MESSAGE="Scratch is purged after 30 days." FAKE_LOG_CONTENT="VS Code session ready on node007\n" "${SCRIPT}" --vscode 2>&1)
expect "site message is shown for VS Code" "Scratch is purged after 30 days." "$out"

echo
echo "${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
