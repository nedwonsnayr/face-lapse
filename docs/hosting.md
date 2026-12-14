# Hosting Face Lapse

Face Lapse runs on an Oracle Cloud Always Free VM. You reach it at `https://facelapse.<your-domain>.com` through Cloudflare, which asks for an email code before anything loads. Photos are backed up every night, encrypted, to Backblaze B2.

```
phone / laptop ──HTTPS──▶ Cloudflare Access (email code)
                              │
                     Cloudflare Tunnel (outbound from the VM; no open ports)
                              │
          Oracle VM ─ docker compose: cloudflared ──▶ app:8000 (FastAPI + SPA)
                                                       └── ./data  ──nightly restic──▶ Backblaze B2
```

**Cost:** about $11/yr for the domain. Everything else stays within free tiers: Oracle Always Free, Cloudflare Zero Trust Free (up to 50 users), and B2's first 10 GB.

---

## 1. One-time account setup (about 45 minutes, in your browser)

### Oracle Cloud (the server)
1. Sign up at <https://signup.cloud.oracle.com>.
   - A card is needed for identity verification. Always Free resources aren't charged.
   - **Home region:** pick one close to you. It **can't be changed later**. A1 (ARM) capacity is easier to get in less popular regions, such as US West (San Jose) or US Midwest (Chicago) rather than Ashburn.
2. *(Recommended)* Billing → **Upgrade to Pay As You Go**. You still pay $0 within Always Free limits. It stops Oracle from reclaiming idle "free" VMs and makes A1 capacity much easier to get.
   - Then go to Billing → Budgets → create a **$1 budget alert**, so any accidental spend emails you.
3. Compute → Instances → **Create instance**:
   - **Image:** Canonical Ubuntu 24.04.
   - **Shape:** Ampere → `VM.Standard.A1.Flex`, **4 OCPU / 24 GB**.
   - **Networking:** create a new VCN with a public subnet and assign a public IPv4 address.
   - **SSH keys:** paste `~/.ssh/id_ed25519.pub`. If you don't have one, run `ssh-keygen -t ed25519`.
   - **Boot volume:** 100 GB. Always Free allows 200 GB in total.
   - If you see **"Out of capacity"**, try another availability domain or retry later. This is common, and Pay As You Go helps.
4. Note the **public IP**. The login user is `ubuntu`.

### Cloudflare (domain, tunnel, login)
1. Sign up at <https://dash.cloudflare.com>. Go to Domain Registration → **Register domain** → pick a `.com` (about $10.44–11.15/yr, sold at cost).
2. Main dashboard → **Networking → Tunnels** → **Create Tunnel**. (Tunnels moved here in February 2026; the older Zero Trust → Networks → Connectors path still works.)
   - Name it `face-lapse`. When asked for the OS, pick **Docker**.
   - Copy the **token**: the long string after `--token` in the install command. → `TUNNEL_TOKEN`
   - Add a **published application** route:
     - **Hostname:** subdomain `facelapse`, domain `ryanmsnowden.com`
     - **Service URL:** `http://app:8000`
   - Cloudflare creates the DNS record for you.
3. Open **Zero Trust** (it may be labelled **Cloudflare One**) and choose the **Free** plan. It asks for a card but doesn't charge it.
4. Zero Trust → **Access controls → Applications** → **Add an application** → *Self-hosted*:
   - **Add public hostname:** subdomain `facelapse`, domain `ryanmsnowden.com`.
   - **Policy:** Action *Allow*, Include → *Emails* → your email address.
   - **Login method:** One-time PIN (the default).
   - After saving, open the app and copy the **Application Audience (AUD) tag**. → `CF_ACCESS_AUD`
5. Zero Trust → Settings → note your **team domain**, e.g. `yourteam.cloudflareaccess.com`. → `CF_ACCESS_TEAM_DOMAIN`

### Backblaze B2 (backups)
1. Sign up at <https://www.backblaze.com/sign-up/cloud-storage>. Buckets → **Create a bucket**: private, with a unique name such as `face-lapse-<random>`.
2. Application Keys → **Add a New Application Key**, restricted to that bucket with Read and Write access.
   - `keyID` → `B2_ACCOUNT_ID`
   - `applicationKey` → `B2_ACCOUNT_KEY`
3. Make a long random **restic password** (`openssl rand -base64 32`) and **save it in your password manager**. Without it the backups can't be decrypted, and nobody can recover it. → `RESTIC_PASSWORD`

### healthchecks.io (backup alerts, optional but recommended)
Create a free check with period **1 day** and grace **2 hours**, then copy its ping URL. → `HEALTHCHECK_URL`

Optionally create a second check, `face-lapse-storage`, the same way (period **1 day**, grace **2 hours**), and copy its ping URL. → `STORAGE_HEALTHCHECK_URL`. See [Storage limits](#storage-limits).

---

## 2. First deploy (from the laptop)

```bash
export FACE_LAPSE_HOST=ubuntu@<server-ip>
```

```bash
./scripts/deploy.sh   # first run copies code; the build fails without .env, which is expected
```

```bash
ssh $FACE_LAPSE_HOST 'bash ~/face-lapse/scripts/server-setup.sh'
```

Create the secrets file **on the server**. It never goes in git.

```bash
ssh $FACE_LAPSE_HOST 'cp ~/face-lapse/.env.example ~/face-lapse/.env && chmod 600 ~/face-lapse/.env && nano ~/face-lapse/.env'
```

Copy the photos. Stop the local app first so the DB isn't mid-write. About 4.3 GB, and it resumes if interrupted.

```bash
rsync -avP --exclude videos data/ $FACE_LAPSE_HOST:face-lapse/data/
```

```bash
ssh $FACE_LAPSE_HOST 'sudo chown -R 1000:1000 ~/face-lapse/data'
```

```bash
./scripts/deploy.sh
```

On startup the app rewrites the image paths stored in the DB to the server's `/data` (migration 004). Then run the first backup by hand and confirm it:

```bash
ssh $FACE_LAPSE_HOST 'sudo ~/face-lapse/scripts/backup.sh && set -a && . ~/face-lapse/.env && restic snapshots'
```

Open `https://facelapse.<your-domain>.com`, enter the emailed code, and you should see your library. **Keep the laptop's `data/` folder** until you've confirmed the site and a backup. After that it's a free second copy.

---

## 3. Automatic deploys from GitHub (optional, after the first deploy)

`.github/workflows/deploy.yml` deploys every push to `main`. You can also run it by hand from the Actions tab (*Deploy → Run workflow*) for any branch or commit. Until the secrets below exist, it skips with a notice.

The workflow's SSH key is locked on the server to one command, `scripts/remote-deploy.sh`. That script only accepts `deploy <commit sha>` for a commit that exists on GitHub. A leaked key can't open a shell or read your photos; it can only redeploy code already in the repo.

1. Make a dedicated deploy key on the laptop:
   ```bash
   ssh-keygen -t ed25519 -N '' -C gh-deploy -f ~/.ssh/face-lapse-deploy
   ```
2. Install it on the server, pinned to the deploy script:
   ```bash
   ssh $FACE_LAPSE_HOST "echo 'command=\"/home/ubuntu/face-lapse/scripts/remote-deploy.sh\",restrict $(cat ~/.ssh/face-lapse-deploy.pub)' >> ~/.ssh/authorized_keys"
   ```
3. Check it. The key should deploy and can't do anything else:
   ```bash
   ssh -i ~/.ssh/face-lapse-deploy $FACE_LAPSE_HOST "deploy $(git rev-parse origin/main)"
   ```
   ```bash
   ssh -i ~/.ssh/face-lapse-deploy $FACE_LAPSE_HOST "ls"   # expect: usage: deploy <40-char commit sha>
   ```
4. Add the secrets to the `production` environment (GitHub → Settings → Environments → New environment `production`). Then, from the laptop:
   ```bash
   gh secret set DEPLOY_HOST --env production --body "$FACE_LAPSE_HOST"
   ```
   ```bash
   gh secret set DEPLOY_SSH_KEY --env production < ~/.ssh/face-lapse-deploy
   ```
   ```bash
   ssh-keyscan -t ed25519 <server-ip> | gh secret set DEPLOY_KNOWN_HOSTS --env production
   ```
5. *(Optional)* Under the environment, set **Deployment branches** to `main` only.

`./scripts/deploy.sh` still works for deploying uncommitted changes. The next GitHub deploy resets the server to the exact commit.

---

## 4. Day to day

| Task | Command |
|---|---|
| Deploy code changes | push to `main`, or `./scripts/deploy.sh` for local changes |
| Logs | `ssh $FACE_LAPSE_HOST 'cd face-lapse && docker compose logs -f --tail 100'` |
| Restart | `ssh $FACE_LAPSE_HOST 'cd face-lapse && docker compose restart'` |
| Roll back | `git checkout <good-commit> && ./scripts/deploy.sh` |
| Backup log | `ssh $FACE_LAPSE_HOST 'tail -20 /var/log/face-lapse-backup.log'` |

Upload limit: Cloudflare caps a single request at 100 MB. The app sends uploads in chunks of 80 MB or less, so this only matters for a single file over 100 MB.

---

## 5. Restore from backup (new server, or after data loss)

1. Set up a new VM: run section 1's Oracle steps, then section 2 up to and including writing `.env`.
2. Restore the backup into the data folder:
   ```bash
   ssh $FACE_LAPSE_HOST 'cd ~/face-lapse && set -a && . ./.env && set +a && restic snapshots && sudo -E restic restore latest --target /tmp/restore'
   ```
3. Move it into place. Restic restores full paths, so look under `/tmp/restore/home/ubuntu/face-lapse/data`:
   ```bash
   ssh $FACE_LAPSE_HOST 'R=/tmp/restore/home/ubuntu/face-lapse/data; sudo rsync -a $R/ ~/face-lapse/data/ && sudo cp $R/.backup/face_lapse.db ~/face-lapse/data/face_lapse.db && sudo chown -R 1000:1000 ~/face-lapse/data'
   ```
4. `./scripts/deploy.sh`. Paths are fixed up automatically, and videos can be regenerated from the app.

---

## 6. Troubleshooting

- **Cloudflare error 1033 / "tunnel not found":** the `cloudflared` container is down or `TUNNEL_TOKEN` is wrong. Check `docker compose logs cloudflared`.
- **Error 502:** the tunnel is up but the app isn't. Check `docker compose ps` and `docker compose logs app`.
- **403 "Invalid Cloudflare Access token":** `CF_ACCESS_AUD` or `CF_ACCESS_TEAM_DOMAIN` in `.env` doesn't match the Access application.
- **Slow Download Video:** generation runs as a background job. The UI shows preparing-photo counts, then encoding. Check app logs for `Export rendered`, `Export encoding finished`, and `Video ready` durations. Identical requests reuse a running/completed export while retained in the process-local 20-job registry; restart or eviction requires regeneration. A different export while one runs returns a retry message. Keep one application worker; the job registry is not shared across processes. Exported MP4s are deleted after `VIDEO_RETENTION_DAYS` days (see [Storage limits](#storage-limits)); an old download link then answers "This video has expired. Download it again to regenerate."
- **healthchecks.io email "backup is down":** check `/var/log/face-lapse-backup.log` and test the B2 keys with `restic snapshots`.
- **Oracle reclaimed or stopped the VM:** start it from the console. If it's gone, follow section 4.
- **Rotate the tunnel token:** Zero Trust → Tunnels → face-lapse → *Refresh token*, update `.env`, then `docker compose up -d`.

## Storage limits

Two limits matter: Backblaze B2's free 10 GB (the backups) and the VM's 100 GB boot disk. The nightly backup measures both, the app shows them in **Archive health**, and an optional healthchecks.io check emails you before either is reached. Background and numbers: `.10x/specs/2026-11-26-storage-limits-plan.md`.

### What the nightly backup records

After a successful run, `scripts/backup.sh` calls `scripts/backup-status.py … measure` and adds these keys to `data/backup-status.json`. Existing keys are unchanged, and the file is still written atomically and holds no credentials. The numbers survive later `running`/`failed` updates, so `measured_at` says how old they are. A number that could not be measured is `null` (never a stale value) and the error goes to the backup log. A failed measurement never fails the backup.

| Key | Meaning | How it's measured |
|---|---|---|
| `repo_bytes` | What B2 stores (de-duplicated, encrypted packs). The number to compare with the 10 GB free tier | `restic stats --mode raw-data --json`, `total_size`. Reads the index only |
| `backup_set_bytes` | Size of the files in the latest snapshot (originals, aligned frames, DB copy) | `restic stats latest --json`, restore-size `total_size`. Reads the snapshot's tree metadata, which restic caches on the server |
| `disk_used_pct` | Share of the disk holding `data/` that is used. Matches the `Use%` column of `df`, but with one decimal | Python `shutil.disk_usage`: used / (used + available) |
| `disk_free_bytes` | Bytes available to the app on that disk | Same call |
| `videos_bytes` | Size of `data/videos` (exported MP4s, not backed up) | Sum of file sizes, symlinks not followed |
| `measured_at` | When the numbers were taken, ISO 8601 UTC | |

Compare by hand with `restic stats --mode raw-data` and `df -h ~/face-lapse/data`.

### Storage alert

Set `STORAGE_HEALTHCHECK_URL` in the server `.env` to the ping URL of the `face-lapse-storage` check. After measuring, the backup pings it while storage is fine and pings `<URL>/fail` (an email) when either limit is reached:

| Variable | Default | Alerts when |
|---|---|---|
| `STORAGE_ALERT_REPO_BYTES` | `8000000000` (80% of the free tier) | `repo_bytes` is at or above it |
| `STORAGE_ALERT_DISK_PCT` | `80` | `disk_used_pct` is at or above it |

- With `STORAGE_HEALTHCHECK_URL` unset, nothing is pinged. A failed ping is logged and never fails the backup.
- If either number could not be measured and neither limit is reached, nothing is pinged, so a broken measurement ends in healthchecks.io's missed-ping email instead of a false all-clear.
- The app container reads the same two threshold variables from `.env` (restart it with `docker compose up -d` after changing them), so Archive health warns at the same point as the email.
- To test: set `STORAGE_ALERT_REPO_BYTES=1` in `.env`, run `sudo ~/face-lapse/scripts/backup.sh`, and expect the email. Remove the line and run it again to clear the alert.

### Archive health

**Archive → Archive health → Check archive now** shows `Backups: 4.2 of 10 GB free tier`, `Server disk: 19% used` and `Exported videos: 0.8 GB`. A line turns into a warning at the alert thresholds above. It shows *unknown* until a backup run has recorded the numbers (status files from older versions lack them). Check it before importing another person's archive: each ~1,000-photo archive needs about 3.9 GB in B2 and 4.2 GB on disk.

### Exported video retention

Exported MP4s (`data/videos/*.mp4`) are never backed up and are regenerated on demand, so the app deletes them after `VIDEO_RETENTION_DAYS` days (default `7`, by file modification time; `0` keeps them forever). The sweep runs when the app starts and then every hour, logs `Deleted N expired exported video(s)`, and only touches regular `.mp4` files directly inside `data/videos` (symlinks and other files are left alone). It skips a sweep while a video export is running. Downloading a deleted video returns "This video has expired. Download it again to regenerate."; exporting again creates a new file. Restart the app after changing the variable.

### Docker build cache

Docker keeps old build layers, and a new base image or a change to `backend/requirements.txt` adds about 2 GB of them. After each build, both deploy scripts run `scripts/docker-cleanup.sh`, which removes replaced images and trims the build cache to 4 GB, oldest-used layers first. One full build is about 2.7 GB, so the current layers stay cached. A failed cleanup prints a warning and doesn't fail the deploy. Check the size with `docker system df`.

## Archive experience rollout (migration 009)

Migration 009 adds nullable `images.deleted_at` and a `(profile_id, deleted_at)` index; it does not move or rewrite photos. Trash is retained indefinitely and included in nightly backups. Only the explicit permanent-delete action removes original/aligned files. Copying between people uses independent UUID-named files, increasing disk usage accordingly.

The existing root cron invokes the checked-out `scripts/backup.sh`. It now records `data/backup-status.json` atomically via `scripts/backup-status.py` (Python 3, already installed on the host). The file contains only attempt/success times, state and the storage byte counts described under [Storage limits](#storage-limits), is readable by the app container, and never contains credentials. Success is recorded only after backup, retention and the integrity check all complete. A failure preserves the previous success timestamp. An interrupted run remains an unfinished attempt; the UI reports this without claiming completion. The UI reports unknown until the first recorded attempt and overdue after 36 hours without success. Existing healthchecks.io alerts remain in place.

Roll forward for application issues where possible. Old code ignores `deleted_at` and would show trashed photos again; it also uses hard deletion. Do not drop the column or restore an older database over new uploads as an application rollback. Keep a pre-deploy database backup and the current originals/aligned files. Rollback of frontend-only issues should retain the new backend lifecycle semantics.

Verify after merging: active photos/timelapse load; Trash and Restore preserve a test photo; date/sample export count matches preview; new backups update Archive health. Inspect logs for pool timeouts or copy/backup errors. Run fixture-based checks without mutating the owner's real photos.

### Photo dates

New photos use EXIF metadata, then a date in the filename, otherwise their upload time in the uploading device's timezone (UTC for older API clients). An **Upload date** label means the capture date is unknown. Click a date in the library's grid or list to set the actual calendar date, or choose **Use upload date** to reset the fallback in your current device timezone. Date changes update preview and exported captions; they do not change photo files. Explicit manual ordering still takes priority over chronological sorting.

Migration010 adds provenance without rewriting old dates. The editor identifies those as having an unrecorded source; some may have been estimated by older versions. Do not mass-correct old dates without reviewing them. The migration is additive and older code can ignore its column. Exact-file duplicate detection is unchanged: resized or re-saved versions may still upload as separate photos.
