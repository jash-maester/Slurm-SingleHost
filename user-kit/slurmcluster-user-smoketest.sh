#!/usr/bin/env bash
# ============================================================
# slurmcluster-user-smoketest.sh
#
# Run AS A REGULAR USER to verify the cluster is healthy from a
# user perspective — no admin tools, no sudo.
#
# Usage:
#   bash slurmcluster-user-smoketest.sh          # quick (~30s, no job submission)
#   bash slurmcluster-user-smoketest.sh --full   # also submits a 1-GPU job (~2 min)
# ============================================================

set -uo pipefail

FULL=0
[[ "${1:-}" == "--full" ]] && FULL=1

GREEN=$'\e[32m'; RED=$'\e[31m'; YELLOW=$'\e[33m'; BOLD=$'\e[1m'; RESET=$'\e[0m'
pass_count=0; fail_count=0; warn_count=0

pass() { printf "  ${GREEN}OK${RESET}    %s\n" "$1"; pass_count=$((pass_count+1)); }
fail() { printf "  ${RED}FAIL${RESET}  %s\n" "$1"; fail_count=$((fail_count+1)); }
warn() { printf "  ${YELLOW}WARN${RESET}  %s\n" "$1"; warn_count=$((warn_count+1)); }
sec()  { printf "\n${BOLD}── %s ──${RESET}\n" "$1"; }

echo "${BOLD}═══════════════════════════════════════════════════════════════${RESET}"
echo "${BOLD}  the cluster user smoke test  —  running as $(whoami)${RESET}"
echo "${BOLD}  Host: $(hostname)   Date: $(date)${RESET}"
echo "${BOLD}═══════════════════════════════════════════════════════════════${RESET}"

# ─── Identity ─────────────────────────────────────────────────
sec "1. Identity & login shell"
if [[ "$(whoami)" == "root" ]]; then
    fail "Running as root. Re-run as your normal user: 'su - <user>' then bash $0"
    exit 1
else
    pass "Running as non-root user: $(whoami) (uid=$(id -u))"
fi

if groups | grep -qw slurmcluster_users; then
    pass "Member of slurmcluster_users group"
else
    fail "NOT in slurmcluster_users — admin needs to run sync_users.yml for you"
fi

tier_grp=$(groups | tr ' ' '\n' | grep -E '^slurmcluster-(none|gpu[1-4]|deadline)$' | head -1 || true)
if [[ -n "$tier_grp" ]]; then
    pass "Tier group: $tier_grp"
else
    fail "No tier group assigned — admin must sync your account"
fi

# ─── Storage ──────────────────────────────────────────────────
sec "2. Disk quota and storage paths"
if [[ -d "$HOME" && "$(stat -c '%U' "$HOME")" == "$(whoami)" ]]; then
    pass "$HOME exists and is owned by you"
else
    fail "$HOME issue"
fi

test_file="$HOME/.slurmcluster-smoketest-$$"
if echo "test" > "$test_file" 2>/dev/null; then
    rm -f "$test_file"
    pass "Can write to $HOME"
else
    fail "Cannot write to $HOME — quota exceeded or perms wrong"
fi

[[ -d "/storage/nas/$(whoami)" ]] \
    && pass "/storage/nas/$(whoami) exists" \
    || warn "/storage/nas/$(whoami) missing — admin will create on next sync"

# ─── Conda ────────────────────────────────────────────────────
sec "3. Conda / Python environment"
if [[ -x /tools/miniconda3/bin/conda ]]; then
    pass "Shared conda: $(/tools/miniconda3/bin/conda --version)"
else
    fail "/tools/miniconda3/bin/conda missing"
fi

if command -v conda >/dev/null 2>&1; then
    pass "conda is on your PATH"
else
    warn "conda not on PATH — add to ~/.bashrc: source /tools/miniconda3/etc/profile.d/conda.sh"
fi

# ─── SLURM ────────────────────────────────────────────────────
sec "4. SLURM client tools"
for cmd in sbatch srun squeue scancel sinfo sacct scontrol; do
    command -v "$cmd" >/dev/null && pass "$cmd available" || fail "$cmd not in PATH"
done

if sinfo -h -o '%T' >/dev/null 2>&1; then
    state=$(sinfo -h -o '%T' | head -1)
    pass "Cluster reachable (node state: $state)"
else
    fail "sinfo failed — slurmctld may be down"
fi

sec "5. SLURM accounting (sacctmgr)"
assoc=$(sacctmgr -nP show user "$(whoami)" withassoc \
    format=user,account,defaultqos 2>/dev/null | head -1)
if [[ -n "$assoc" ]]; then
    pass "$assoc"
else
    fail "No sacctmgr association — you can't submit jobs"
fi

# ─── Smoke job ────────────────────────────────────────────────
sec "6. Optional: submit a real GPU test job"
if [[ "$FULL" -ne 1 ]]; then
    echo "  Skipped (re-run with --full to submit a 1-GPU job)"
else
    work_dir="$HOME/.slurmcluster-smoketest"
    mkdir -p "$work_dir" && cd "$work_dir"
    cat > smoketest.sh <<'JOBEOF'
#!/bin/bash
#SBATCH --partition=gpu
#SBATCH --gres=gpu:1
#SBATCH --cpus-per-task=2
#SBATCH --mem=4G
#SBATCH --time=00:02:00
#SBATCH --job-name=smoketest
#SBATCH --output=smoketest-%j.out
echo "Job $SLURM_JOB_ID on $(hostname)"
nvidia-smi --query-gpu=index,name,uuid --format=csv,noheader
echo "Done at $(date)"
JOBEOF
    echo "  Submitting smoketest.sh ..."
    jobid=$(sbatch --parsable smoketest.sh 2>/dev/null) || jobid=""
    if [[ -n "$jobid" ]]; then
        pass "Submitted job $jobid"
        for _ in $(seq 1 30); do
            state=$(squeue -h -j "$jobid" -o %T 2>/dev/null || true)
            [[ -z "$state" ]] && break
            sleep 2
        done
        sleep 2
        final=$(sacct -j "$jobid" -n -X -o State 2>/dev/null | head -1 | xargs)
        if [[ "$final" == "COMPLETED" ]]; then
            pass "Job $jobid completed successfully"
            [[ -f "smoketest-$jobid.out" ]] && sed 's/^/      /' "smoketest-$jobid.out"
        else
            fail "Job $jobid ended with: '$final'"
        fi
    else
        fail "sbatch rejected the job"
    fi
fi

# ─── Summary ──────────────────────────────────────────────────
echo
echo "${BOLD}═══════════════════════════════════════════════════════════════${RESET}"
total=$((pass_count + fail_count + warn_count))
if [[ $fail_count -eq 0 ]]; then
    echo "${GREEN}${BOLD}  ✓ Smoke test passed.${RESET}"
    echo "    $pass_count ok, $warn_count warning(s), 0 fatal — out of $total checks"
    exit 0
else
    echo "${RED}${BOLD}  ✗ Smoke test FAILED.${RESET}"
    echo "    $pass_count ok, $warn_count warning(s), ${RED}$fail_count fatal${RESET} — out of $total checks"
    exit 1
fi
