# juraticker

## Image updates

The CronJob `juraticker-presync-deploy` (`deploy/`) keeps `backend` and `frontend` on the newest successful `main` build of the app
repository. Every 3 minutes it takes both images of one build from that build's log, pinned `tag@digest`, writes a database dump, updates
the backend and then the frontend, and checks the public names. If a rollout or the check fails, both images go back to the last confirmed
pair, and that build is not started again.

- State: annotations of the Deployment `backend`. `deploy.homelab.io/good` is the last confirmed pair, `deploy.homelab.io/tried` the last
  build that was started, both as `<run>.<attempt>`.
- Result of a run: the termination message of each container of the job's pod (`state= id= sha= backend= frontend= guard= reason=`).
- No build is started inside the two daily UTC windows `HOLDS` of `deploy/deploy.py`; a waiting build goes live right after.
- Not live: rerun the build, or merge again. Normally the version before it still runs.
- `images:` in `kustomization.yaml` are start values: they count only when the Deployments are created. Refresh them from `good` with a
  later change in this directory, and right after a schema change that the previous version cannot run on.
- `DEPLOY_PIN` (`deploy/cronjob.yaml`): a non-empty value replaces the newest build with these images, once, before the first real update.
- Test: `python3 -I apps/tools/juraticker/deploy/selftest.py`.

## Limits

- A merge without a `ci.yml` run (`[skip ci]`, workflow renamed or disabled) looks live and raises no alert.
- A good build whose run was cut after its first patch is returned and then waits for a rerun of the build or the next merge. Until the
  next run of the job the unconfirmed version stays live.

## Pause

Argo CD, application `juraticker`, CronJob `juraticker-presync-deploy`, menu: **Suspend**, later **Resume**. Suspend does not stop a running
job. Before a database restore, a revert of the change that added the job, or a schema change that the previous version cannot run on:
suspend, then wait until no job of the CronJob is running.

## Rollback

Before the first real update: pause, wait until idle and the images from before the job run, then revert that change.

Afterwards, back to hand-made pins, without an outage:

1. Pause (or set `suspend: true` in `deploy/cronjob.yaml`) and wait until idle. If the start values do not start, first write down the
   images `plan` prints; a suspended job prints nothing.
2. Set `images:` to the pair in `good` (without one: to the images written down) and set both annotations to `off` in `backend.yaml`. The job
   refuses `off`.
3. Remove `ignoreDifferences` and `RespectIgnoreDifferences` from the Application.
4. Remove the component, its access rules and its alert. The live objects stay. With the owner's approval, delete the CronJob and revoke
   its token before the first pin that differs from `good`; do not resume the job before that. The rolling update and `preStop` stay.
