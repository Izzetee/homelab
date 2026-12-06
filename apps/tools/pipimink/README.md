# PiPiMink

LLM router with an embedded console, `pipimink.lan.chill-town.de` (LAN listener only), sign-in through the identity provider (OIDC).

- **Release pin.** The image is pinned as `tag@digest` of the release index (amd64 and arm64) in `deployment.yaml` and `migrate-job.yaml`; both
  carry the same pin. A new release is taken only after its signature (keyless cosign, identity of the release workflow at the tag) and both platforms are verified.
- **Migration hook.** The schema is changed only by the Job `pipimink-migrate` (`pipimink migrate`), an Argo CD `Sync` hook. Wave 0: database,
  ExternalSecrets, ConfigMaps, Services, policies; wave 1: the migration Job; wave 2: the Deployment. The service runs with
  `DATABASE_MIGRATE_ON_START=false` and refuses to start while the schema is behind. The Job runs on every sync and is idempotent.
- **Read-only configuration.** `CONFIG_READONLY=true`; the providers come from the ConfigMap `pipimink-providers` (`providers.json`). The
  ConfigMap has no name hash: after a change of `providers.json` bump the pod annotation `homelab.io/config-rev` in `deployment.yaml`.
- **Secrets.** All values come from the store by ExternalSecret (keys below `apps/pipimink/`); the database URL comes from the operator's
  Secret `pipimink-db-app`.
- **First sign-in.** The first user that signs in through OIDC becomes the console administrator, later users are regular users.
- **Restore order.** Stop the writers (replicas 0), restore the dump into `pipimink-db`, bring the replicas back; the migration hook brings the
  schema forward on the next sync.
- **Backups.** `pipimink-pg-dump` writes the dumps to the claim `pipimink-backup`; the shared restore check (`apps/_restore-check`) reads them.
