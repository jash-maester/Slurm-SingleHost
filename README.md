# slurmcluster — Single-Host SLURM with Tiered GPU Access

Ansible-driven SLURM scheduler for a **single-host GPU server**, with a
CSV-driven user model, tiered GPU access, per-user storage quotas, an
admin toolkit for routine operations, and a matching onboarding kit for
researchers.

Originally built and battle-tested on an NVIDIA DGX-1 (8× Tesla V100,
Ubuntu 24.04) but designed to be **hardware-agnostic** — point it at any
single-node Linux box with NVIDIA GPUs, edit the inventory and a handful
of variables in `group_vars/all.yml`, run one playbook, and you have a
working scheduler with friendly admin commands and a documented
onboarding flow for new users.

This is intended as a clean starting point for small research groups and
labs that want SLURM-based fair scheduling on a single shared GPU server
without standing up a full multi-node HPC cluster.

## Repository layout

```text
slurmcluster/
├── README.md                 ← this file
├── ansible/                  ← the Ansible playbook (THE deployment)
│   ├── site.yml              ←   main install
│   ├── verify.yml            ←   post-install health checks
│   ├── sync_users.yml        ←   CSV → system reconciler
│   ├── restore_user.yml      ←   restore an archived user
│   ├── update_config.yml     ←   rolling config update
│   ├── group_vars/all.yml    ←   cluster-wide variables
│   ├── inventories/hosts.ini ←   single-host local connection
│   ├── roles/                ←   8 Ansible roles, one per concern
│   ├── tools/                ←   bootstrap_users_csv.py, sync_users.py, validate_csv.py
│   └── users/                ←   users.csv.example + schema docs
├── admin-tools/              ← standalone scripts the playbook does NOT install
│   ├── slurmcluster-tier-change     ←   change a user's default tier
│   ├── slurmcluster-list-overquota  ←   find users over /home quota
│   ├── slurmcluster-gpu-watchdog    ←   kill unauthorized GPU processes
│   ├── slurmcluster-gpu-watchdog.service
│   └── slurmcluster-gpu-watchdog.timer
└── user-kit/                 ← what you give to researchers
    ├── README.md
    ├── INSTALL.md            ←   admin install steps for the kit
    ├── USER-GUIDE.md         ←   the document students should read first
    ├── examples/             ←   sbatch templates: single-gpu, ddp, sweep, jupyter, resumable
    ├── helpers/              ←   /usr/local/bin/{myjobs,myresources,job-watch}
    └── slurmcluster-user-smoketest.sh
```

## Hardware & software assumptions

The playbook targets a **single Linux host with one or more NVIDIA GPUs**.
The defaults match the reference deployment:

- **Reference hardware**: NVIDIA DGX-1, 8× Tesla V100-SXM2-32GB (NVLink hybrid cube-mesh), 2× Xeon E5-2698 v4 (80 logical CPUs), 500 GB RAM
- **OS**: Ubuntu 24.04 LTS (noble) — also works on DGX OS 6.x which uses the same base
- **NVIDIA driver**: any recent stable branch (reference used R580 LTSB)
- **SLURM**: ≥ 23.x (Ubuntu 24.04 ships 23.11)
- **/home filesystem**: ext4 with `usrquota,grpquota` mount options
- **NAS / shared storage**: any path you control — default is `/storage/nas`, configurable in `group_vars/all.yml`

To adapt for different hardware (different GPU model, different CPU
count, A100/H100 nodes, a single-GPU workstation, etc.) edit:

- **`group_vars/all.yml`** — `num_gpus`, `gpu_type`, `cpu_sockets`,
  `cores_per_socket`, `total_cpus`, `real_memory_mb`, and the
  `slurmcluster_tiers` list. Most adaptations need only this file.
- **`roles/slurm_config/templates/gres.conf.j2`** — CPU-to-GPU NUMA
  affinity. The default reflects DGX-1's NUMA layout (GPUs 0–3 on
  socket 0, GPUs 4–7 on socket 1). On different hardware, regenerate
  from `nvidia-smi topo -m` output.
- **`roles/gpu_isolation/tasks/main.yml`** — udev/pam paths. Generic
  by default; any DGX-OS-specific overrides are clearly marked in
  comments.

## The tier model

Each user has a default SLURM tier (mapped 1:1 to a sacctmgr account, QoS,
and Unix group). The tier caps per-job resource requests:

| Tier        | Max GPUs/job | Max CPUs/job | Concurrent jobs | Priority |
|-------------|-------------:|-------------:|----------------:|---------:|
| `none`      | 0            | 4            | 1               | 0        |
| `gpu1`      | 1            | 20           | 5               | 100      |
| `gpu2`      | 2            | 20           | 5               | 100      |
| `gpu3`      | 3            | 20           | 5               | 100      |
| `gpu4`      | 4            | 20           | 5               | 100      |
| `deadline`  | 8            | 40           | 5               | **1000** |

The `deadline` tier exists for publication crunches. Priority 1000 vs 100
means deadline jobs queue-jump ahead of standard jobs but do **not**
preempt running jobs.

Users can hold associations with multiple tiers at once. The default tier
applies when no `--account` flag is given; users can submit under a
specific tier explicitly: `sbatch --account=gpu1 ...`.

---

# Part 1 — Clean-server deployment

What follows is the canonical procedure to take a freshly-imaged DGX-1
from zero to a working SLURM cluster.

## 1.1 Pre-flight checks

```bash
# Confirm hardware
nvidia-smi --query-gpu=name,driver_version --format=csv,noheader
nvidia-smi nvlink --status | grep -c "25.781 GB/s"   # expect 48

# Confirm /home has quota enabled
findmnt -no OPTIONS /home | grep -q usrquota || \
    echo "ERROR: /home is missing usrquota — re-mount with usrquota,grpquota"

# Confirm /storage/nas is mounted
mountpoint -q /storage/nas || \
    echo "ERROR: /storage/nas not mounted — fix /etc/fstab and mount it"
```

If the NVIDIA driver isn't installed yet, install R580 LTSB and pin it:

```bash
sudo apt update
sudo apt install -y nvidia-driver-580-server
sudo apt-mark hold nvidia-driver-580-server nvidia-utils-580-server \
                   libnvidia-compute-580-server linux-image-6.17.0-1014-nvidia \
                   linux-nvidia-6.17
```

## 1.2 Install Ansible

```bash
sudo apt install -y ansible python3-pip python3-yaml
ansible --version    # confirm >= 2.14
```

## 1.3 Clone and deploy

```bash
git clone <this-repo> slurmcluster
cd slurmcluster/ansible

# Quick sanity check before doing anything
ansible-playbook -i inventories/hosts.ini site.yml --syntax-check

# Dry-run with diff (read-only, shows what would change)
sudo ansible-playbook -i inventories/hosts.ini site.yml --check --diff \
    2>&1 | tee site-dryrun.log

# Apply for real
sudo ansible-playbook -i inventories/hosts.ini site.yml \
    2>&1 | tee site-apply.log
```

The playbook runs 8 roles in order:

1. **`slurm_base`** — installs `slurm-wlm`, `slurmdbd`, `mariadb-server`, `munge`, `lua5.3`, `quota`, `acl`. Creates `slurm` + `slurm_admins` Unix groups.
2. **`storage_quotas`** — verifies `/home` has `usrquota`, applies 200 GB hard limit to every UID 1000–60000 user except root.
3. **`shared_miniconda`** — installs `/tools/miniconda3` root-owned; adds an activation hook to `/etc/skel/.profile` for new users.
4. **`slurmdbd_setup`** — enables MariaDB, generates a random `slurm` DB password, deploys `slurmdbd.conf`, starts slurmdbd, registers the cluster.
5. **`slurm_config`** — deploys `slurm.conf`, `gres.conf`, `cgroup.conf`, `job_submit.lua`. Starts slurmctld + slurmd. Waits for `gres/gpu` TRES to register with slurmdbd, then creates the 6 QoS + 6 tier accounts.
6. **`gpu_isolation`** — configures `pam_slurm_adopt` so SSH sessions without an allocation are rejected; udev rules for `/dev/nvidia*`.
7. **`user_policy`** — creates `slurmcluster_users` + 6 `slurmcluster-{tier}` groups, sets ulimits, deploys `/etc/profile.d/slurmcluster.sh` and the tier-aware MOTD.
8. **`admin_tools`** — drops `slurmcluster-status`, `slurmcluster-userinfo`, `slurmcluster-quota`, `slurmcluster-tier`, `slurmcluster-extend`, `slurmcluster-restore-user` to `/usr/local/sbin/`.

Total runtime: ~5–10 minutes on a fresh system.

## 1.4 Install the standalone admin tools

The Ansible role only ships the built-in admin scripts. The new ones
(`slurmcluster-tier-change`, `slurmcluster-list-overquota`, `slurmcluster-gpu-watchdog`) are
not in the role — install them manually:

```bash
cd ../admin-tools/

sudo install -o root -g slurm_admins -m 0750 slurmcluster-tier-change      /usr/local/sbin/
sudo install -o root -g slurm_admins -m 0750 slurmcluster-list-overquota   /usr/local/sbin/
sudo install -o root -g slurm_admins -m 0750 slurmcluster-gpu-watchdog     /usr/local/sbin/

# Watchdog systemd units
sudo install -o root -g root -m 0644 slurmcluster-gpu-watchdog.service /etc/systemd/system/
sudo install -o root -g root -m 0644 slurmcluster-gpu-watchdog.timer   /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now slurmcluster-gpu-watchdog.timer

# Confirm
sudo systemctl list-timers slurmcluster-gpu-watchdog.timer --no-pager
```

## 1.5 Bootstrap the user CSV

If migrating an existing system that already has Unix users, scan them
into a starter CSV:

```bash
sudo mkdir -p /etc/slurmcluster
sudo python3 tools/bootstrap_users_csv.py \
    --out /etc/slurmcluster/users.csv.discovered

# Review — fix tiers, mark grads as inactive, fill placeholders
sudo vim /etc/slurmcluster/users.csv.discovered

# Validate
sudo python3 tools/validate_csv.py --csv /etc/slurmcluster/users.csv.discovered

# Move into place
sudo mv /etc/slurmcluster/users.csv.discovered /etc/slurmcluster/users.csv
sudo chown root:root /etc/slurmcluster/users.csv
sudo chmod 0640 /etc/slurmcluster/users.csv
```

For a brand-new server (no existing users), skip the bootstrap and just
create the CSV from `users/users.csv.example`.

## 1.6 Verify

```bash
cd ../ansible/
sudo ansible-playbook -i inventories/hosts.ini verify.yml 2>&1 | tee verify.log

# Manual spot-checks
sinfo
sacctmgr show qos format=name,priority,maxtresperjob,maxjobspu
sacctmgr show account
systemctl status munge slurmdbd slurmctld slurmd mariadb --no-pager
ls -l /usr/local/sbin/slurmcluster-*
```

## 1.7 Sync users (creates Unix accounts, NAS dirs, sacctmgr associations)

```bash
sudo ansible-playbook -i inventories/hosts.ini sync_users.yml --check
sudo ansible-playbook -i inventories/hosts.ini sync_users.yml
```

## 1.8 Distribute the user kit

```bash
sudo mkdir -p /tools/slurmcluster-guide
sudo cp -r ../user-kit/USER-GUIDE.md ../user-kit/examples /tools/slurmcluster-guide/
sudo cp -r ../user-kit/helpers/* /usr/local/bin/
sudo chmod 0755 /usr/local/bin/{myjobs,myresources,job-watch}
sudo chmod -R a+rX /tools/slurmcluster-guide
```

## 1.9 Smoke test

```bash
# As any real user
sudo -u <username> bash -lc '
sbatch --partition=gpu --gres=gpu:1 --time=00:05:00 --wrap="nvidia-smi -L"
'
sleep 30
sudo cat /home/<username>/slurm-*.out
```

A single V100 listed in the output means the full pipeline works:
auth → scheduler → accounting → cgroup → GPU allocation.

---

# Part 2 — Day-to-day admin operations

The CSV at `/etc/slurmcluster/users.csv` is the single source of truth.
All user changes go through it; `sync_users.yml` reconciles the system
state to match.

## 2.1 Create a new user

```bash
# 1. Edit the CSV — append a row.
# Schema: username,full_name,email,ssh_pubkey,tier,status,expiry_date,uid,gid,created_date,notes
sudo vim /etc/slurmcluster/users.csv

# Examples (one with key, one without):
#   dana01,Dana Kim,dana@example.com,"ssh-ed25519 AAAA... dana@laptop",gpu1,active,,,,,
#   da24s019,FULL_NAME_PLACEHOLDER,EMAIL_PLACEHOLDER,,gpu1,active,,,,,key pasted manually

# 2. Validate
sudo python3 /usr/local/lib/slurmcluster-cluster/validate_csv.py \
    --csv /etc/slurmcluster/users.csv

# 3. Dry-run
cd ~/slurmcluster/ansible
sudo ansible-playbook -i inventories/hosts.ini sync_users.yml --check \
    -e "single_user=dana01"

# 4. Apply
sudo ansible-playbook -i inventories/hosts.ini sync_users.yml \
    -e "single_user=dana01"

# 5. If you left ssh_pubkey empty, paste it now:
sudo mkdir -p /home/dana01/.ssh
sudo tee /home/dana01/.ssh/authorized_keys > /dev/null <<'EOF'
ssh-ed25519 AAAA... dana01@laptop
EOF
sudo chown -R dana01:dana01 /home/dana01/.ssh
sudo chmod 700 /home/dana01/.ssh
sudo chmod 600 /home/dana01/.ssh/authorized_keys

# 6. Verify
sudo slurmcluster-userinfo dana01
```

What the playbook does for each `active` user not yet on the system:

- Creates the Unix account, home dir templated from `/etc/skel` (which
  has the shared miniconda hook for new users only)
- Adds them to `slurmcluster_users` + their tier group
- Creates the sacctmgr association with the right account + QoS
- Creates `/storage/nas/<username>` owned by them
- Applies the 200 GB `/home` quota
- Writes the SSH key from column 4 (if present) into `~/.ssh/authorized_keys`
- Writes back UID/GID/created_date into the CSV

## 2.2 Delete (deactivate) a user

The playbook never `userdel`s anyone outright — that would destroy data.
Instead, marking a user `inactive` triggers home archival and account
removal, but leaves their NAS data untouched.

```bash
# 1. Edit CSV: set status=inactive for the user
sudo vim /etc/slurmcluster/users.csv

# 2. Dry-run to confirm intent
cd ~/slurmcluster/ansible
sudo ansible-playbook -i inventories/hosts.ini sync_users.yml --check \
    -e "single_user=oldstudent"

# 3. Apply — archives /home/oldstudent → /storage/nas/_archive/
sudo ansible-playbook -i inventories/hosts.ini sync_users.yml \
    -e "single_user=oldstudent"
```

This:
- Tars `/home/oldstudent` → `/storage/nas/_archive/home_oldstudent_<date>.tar.gz`
- Runs `userdel -r` (removes the Unix account)
- **Leaves `/storage/nas/oldstudent/` intact** (admin manually purges later)
- Removes the SLURM account associations

To restore the user later:

```bash
sudo slurmcluster-restore-user oldstudent
# Then re-activate in CSV (status=active) and re-sync
```

## 2.3 Upgrade a user's tier (e.g., gpu1 → deadline)

Use `slurmcluster-tier-change` — it handles sacctmgr, Unix groups, AND the CSV
in one shot:

```bash
sudo slurmcluster-tier-change jash deadline

# Verify
sudo sacctmgr show user jash withassoc format=user,defaultaccount,account,defaultqos
```

Expected: jash's `DefaultAccount` is now `deadline`. The script intentionally
does NOT remove the old `gpu1` association — users accumulate tier access
over time, and per-QoS limits enforce caps regardless of which account a
job picks. To submit under a non-default tier explicitly: `sbatch --account=gpu1 ...`.

## 2.4 Downgrade a user's tier (e.g., deadline → gpu1)

Same script, different argument:

```bash
sudo slurmcluster-tier-change jash gpu1

# Verify
sudo sacctmgr show user jash withassoc format=user,defaultaccount,account,defaultqos
```

After a deadline crunch, this is the routine way to move users back.
The previous `deadline` association is retained but no longer the default,
so they keep submit-time access to it if they need it for follow-up work.

## 2.5 Change per-job limits for a tier

To raise/lower what a tier permits per job (e.g., bump gpu1 to allow up
to 2 GPUs per job, or shrink deadline's CPU cap):

```bash
# Modify the live QoS
sudo sacctmgr -i modify qos slurmcluster-gpu1 set \
    MaxTRESPerJob=cpu=20,gres/gpu=2

sudo sacctmgr -i modify qos slurmcluster-deadline set \
    MaxTRESPerJob=cpu=32,gres/gpu=8

# Verify
sudo sacctmgr show qos format=name,priority,maxtresperjob,maxjobspu
```

Then update `group_vars/all.yml` (the `slurmcluster_tiers` list) so the change
survives the next `site.yml` apply:

```bash
sudo vim ~/slurmcluster/ansible/group_vars/all.yml
# Update the slurmcluster_tiers entry; also re-deploy job_submit.lua so the
# friendly "you exceeded your tier" message matches the new caps:
sudo ansible-playbook -i inventories/hosts.ini site.yml --tags slurm_config
```

## 2.6 Change concurrent-job count or per-user caps

```bash
# Allow 10 concurrent jobs per gpu1 user (default is 5)
sudo sacctmgr -i modify qos slurmcluster-gpu1 set MaxJobsPerUser=10

# Or cap a user's total GPU usage across all their concurrent jobs
sudo sacctmgr -i modify qos slurmcluster-gpu1 set MaxTRESPerUser=cpu=40,gres/gpu=4

# Verify
sudo sacctmgr show qos format=name,maxjobspu,maxtrespu
```

Likewise, update `group_vars/all.yml` to keep Ansible source in sync.

## 2.7 Reorder pending jobs

```bash
# See the queue with priority scores
sprio -l

# Manually boost a job
sudo scontrol top <jobid>                           # to user's own queue top
sudo scontrol update JobId=<jobid> Priority=2000    # absolute priority boost

# Change a pending job's QoS or account
sudo scontrol update JobId=<jobid> QOS=slurmcluster-deadline
sudo scontrol update JobId=<jobid> Account=deadline

# Update a pending job's resource request (e.g., free a stuck job)
sudo scontrol update JobId=<jobid> MinMemoryNode=32768   # 32 GB
```

## 2.8 Quota management

```bash
# Find over-quota users
sudo slurmcluster-list-overquota
sudo slurmcluster-list-overquota --threshold 150       # warning threshold

# Per-user breakdown — what's eating their space
sudo slurmcluster-list-overquota --detail jash

# Manually adjust one user's quota (temporary higher cap)
sudo setquota -u jash 209715200 314572800 0 0 /home   # 200 GB soft / 300 GB hard

# Reset to default
sudo setquota -u jash 199229440 209715200 0 0 /home
```

## 2.9 Migrating a user's home to NAS

For users persistently over quota:

```bash
USER=cs22d010

# 1. Lock the account (prevents writes during the move)
sudo usermod -L $USER
sudo pkill -KILL -u $USER 2>/dev/null || true
sudo scancel -u $USER 2>/dev/null || true

# 2. Move data (use tmux — 1-3 hours over NFS)
tmux new -s migrate
sudo mkdir -p /storage/nas/$USER
sudo chown $USER:$USER /storage/nas/$USER

sudo rsync -aHAXvh --progress --remove-source-files \
    --exclude='.*' --exclude='miniconda3' --exclude='anaconda3' \
    --exclude='.cache' --exclude='__pycache__' --exclude='.vscode-server' \
    /home/$USER/ \
    /storage/nas/$USER/

# 3. Clean up empty source dirs
sudo find /home/$USER -depth -type d -empty -delete

# 4. Symlink major subdirs back so existing scripts keep working
for nas_subdir in /storage/nas/$USER/*/; do
    name=$(basename "$nas_subdir")
    target=/home/$USER/$name
    [[ -e "$target" ]] || sudo -u $USER ln -s "/storage/nas/$USER/$name" "$target"
done

# 5. Unlock
sudo usermod -U $USER
```

## 2.10 Reconfigure SLURM without a full restart

After tweaking `slurm.conf` (or any template) via Ansible, apply config
changes live:

```bash
# Re-apply the slurm_config role
cd ~/slurmcluster/ansible
sudo ansible-playbook -i inventories/hosts.ini site.yml --tags slurm_config

# Tell slurmctld to re-read its config without restarting (preserves running jobs)
sudo scontrol reconfigure

# Confirm
sudo scontrol show config | grep -E "SchedulerType|PriorityType|DefMemPerGPU"
```

## 2.11 Drain a node for maintenance

```bash
# Mark drained — running jobs continue, new jobs blocked
sudo scontrol update NodeName=cluster-node-1 State=DRAIN Reason="Maintenance $(date +%F)"

# Watch jobs drain naturally
watch squeue

# When all jobs are done, do your maintenance, then:
sudo scontrol update NodeName=cluster-node-1 State=RESUME
```

---

# Part 3 — Architectural notes

## 3.1 Idempotency: `sacctmgr` returns rc=1 for "already exists"

SLURM 23+ uses three different "already exists" messages depending on
the entity, all on stdout, all with rc=1:

| Entity | Message |
|--------|---------|
| Cluster | `<name> already exists. Not adding.` |
| QoS | `Nothing new added.` |
| Account | `Already existing account <name> on cluster <name>` |

The playbook's `failed_when` clauses check for all three. If a future
SLURM version adds a fourth wording, expect a re-run failure and add it
to the idempotency check list.

## 3.2 Why `ansible_shell_executable: /bin/bash` is set globally

Ubuntu's `/bin/sh` is `dash`. Several role tasks use `set -o pipefail`,
which dash rejects. Setting `ansible_shell_executable: /bin/bash` in
`group_vars/all.yml` forces bash for all `shell:` modules — one line, no
per-task fixup.

## 3.3 JWT auth plugin is intentionally commented out

`slurm.conf.j2` has the JWT lines commented. JWT is only needed for
`slurmrestd` (REST API), and the JWT plugin package isn't installed by
default on Ubuntu 24.04. Re-enable + install `slurm-wlm-rest` (or build
the JWT plugin) only when you set up the REST API.

## 3.4 The NO_VAL sentinel bug in job_submit.lua

SLURM fields default to `NO_VAL` (0xFFFFFFFE = 4,294,967,294) when unset,
not to nil. Multiplying them gives absurd numbers ("you requested
34,359,738,352 CPUs"). The plugin sanitizes with `safe_int(v, default)`
before any arithmetic — needs to be applied to any future check that
multiplies unset fields.

## 3.5 Multi-association tier model

`slurmcluster-tier-change` never removes old associations. Reasons:

- sacctmgr refuses to delete a user's `DefaultAccount` association
  (ordering complexity).
- Multi-association is the native SLURM model. Per-QoS limits enforce
  caps regardless of which account a job picks.
- Users can fall back to a previous tier with explicit `--account=<tier>`
  on submit.

This means a user who moves through `gpu1 → gpu2 → deadline → gpu1` ends
up with associations to all three accounts. The `DefaultAccount` reflects
their current tier; everything else is dormant but submit-able.

## 3.6 `DefMemPerGPU` prevents the 500 GB job problem

A job without an explicit `--mem` previously got assigned the node's
full RealMemory (500 GB), which blocked concurrent jobs. The partition's
`DefMemPerGPU=32768` gives unspecified jobs 32 GB per GPU instead —
sane for V100 workloads and never blocks more than its share.

## 3.7 GPU isolation strategy

We rely on **SLURM's cgroup device controller** to grant per-job GPU
access. The `gpu_isolation` role configures `pam_slurm_adopt` so SSH
sessions adopt their user's running job's cgroup (and inherit the GPU
allocation). Without an allocation, login shells have no GPU access.

The optional `slurmcluster-gpu-watchdog` (every 30s) catches users who bypass
SLURM entirely — for example, by directly opening `/dev/nvidia0` if the
file perms ever drift open. Processes using GPUs that are neither owned
by root/slurm_admins nor in a SLURM cgroup get killed.

---

# Part 4 — Troubleshooting common scenarios

| Symptom | First check | Likely fix |
|---------|-------------|------------|
| Job pending with `Resources` but `gpustat` shows free GPUs | `scontrol show job <id> \| grep ReqTRES` | Job requested whole node's RAM. Add `--mem=32G` to script |
| `sbatch` error: "...allows at most N CPUs; you requested 34359738352" | (it's the NO_VAL bug) | Update `job_submit.lua` to use `safe_int` |
| slurmctld won't start: parse error in slurm.conf | `journalctl -u slurmctld -n 50` | Find the line; usually an empty `PriorityWeightTRES=` or unsupported plugin |
| slurmctld won't start: `cannot find auth plugin for auth/jwt` | (JWT not installed) | Comment out `AuthAltTypes=auth/jwt` lines in slurm.conf, or install `slurm-wlm-rest` |
| Playbook fails on sacctmgr: "Already existing account..." | (idempotency hole) | Verify `failed_when` includes that phrasing |
| `sacctmgr -i delete user X Account=Y` → "you can not remove the default account" | (sacctmgr won't delete DefaultAccount) | Set DefaultAccount elsewhere first, then delete |
| User in CSV's new tier but `sacctmgr show user` shows old | (old reconciler bug, fixed) | Confirm `sync_users.py` has the patched `ensure_slurm_user` |
| User can SSH but `nvidia-smi` shows no GPU | (intentional — no allocation) | Use `srun --pty bash` or submit via `sbatch` |
| GPU process killed by watchdog | `journalctl -t slurmcluster-gpu-watchdog` | User ran CUDA outside SLURM. Tell them to use `sbatch`. |

---

# Part 5 — Backup & recovery

```bash
# Daily: SLURM accounting DB
sudo mysqldump --single-transaction --databases slurm_acct_db \
    | gzip > /storage/nas/_archive/slurm_acct_db-$(date +%Y%m%d).sql.gz

# Weekly: config snapshot
sudo tar -czf /storage/nas/_archive/slurmcluster-config-$(date +%Y%m%d).tar.gz \
    /etc/slurm/ /etc/slurmcluster/ /etc/munge/ \
    /etc/profile.d/slurmcluster.sh /etc/profile.d/zz-slurmcluster-banner.sh \
    /etc/systemd/system/slurmcluster-gpu-watchdog.{service,timer}
```

Adapt to your schedule via cron or a systemd timer.

---

# Contributing & License

Released as a public template under the MIT License. Feel free to fork,
adapt, and deploy on your own single-host GPU cluster. Pull requests
that generalize the playbook further (additional GPU types, alternative
NUMA layouts, support for non-Ubuntu distros) are welcome.

If you ship a deployment based on this template, a link back is
appreciated but not required.
