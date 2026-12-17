# Immich PostgreSQL major upgrade (reminder)

**Status (2026-12-17):** `immich-database` stays on PostgreSQL **18.7**
(`ghcr.io/cloudnative-pg/postgresql:18.7-system-trixie`) with the PG18
`vchord` image
(`ghcr.io/tensorchord/vchord-scratch:pg18-v1.1.1`).

## Why it is pinned

- Immich is the only CNPG cluster with extensions (`vector`, `vchord`,
  `earthdistance`, `cube`), and it preloads `vchord.so`.
- On 2026-12-14 the Renovate PG19 base-image bump (`636d7fb`) left the
  PG18-only vchord image and paths in place. `pg_upgrade` passed its checks
  but the PG19 target postmaster failed to load `vchord.so`; the cluster was
  down until the image was reverted in `f1812da`.
- Upstream `supervc-stack/VectorChord` (formerly `tensorchord`) has no PG19
  release yet (issue #464 open). The PGSTY fork publishes a PG19-capable CNPG
  image, `ghcr.io/pgsty/cnpg/vchord:1.5.0-19`, with the CNPG image-volume
  layout (`/lib` + `/share`) and an SQL update chain from 1.1.1 through
  1.5.0. It is a third-party fork, so adopting it is a deliberate migration
  decision.
- PostgreSQL has no LTS designation: each major gets 5 years of community
  support from release. PG19 (released 2026-11-19) is supported longer
  (~Nov 2031) than PG18 (~Nov 2030), so migration is expected eventually.
  There is no fixed PG18 EOL date in the near term; upstream Immich or
  VectorChord may change their support floor sooner.

## Reminder and CI guard

`scripts/check-immich-pg-guard.sh` (`just validate-immich-pg-guard`, run by
`just validate` and the CI validate job) fails when:

1. the Postgres major in `cnpg.imageName` differs from the one in
   `cnpg.postgresql.extensions[vchord].image.reference`;
2. custom vchord paths name a different Postgres major;
3. Renovate would propose a Postgres major update for
   `apps/immich/values.yaml` (the packageRule must keep `enabled: false` for
   `matchUpdateTypes: ["major"]`).

PG18 minor/patch updates remain enabled. Every CI run prints a reminder
pointing to this document.

**Next review:** by **2027-06-17** (six months from the rollback), or sooner
if Immich release notes or VectorChord announce a PG18 support change.

## Migration checklist (when we decide to move to PG19)

1. **Pick the extension image.** Verify the PG19 image exists for
   `amd64` (node `aleph` is Debian 13 trixie), includes the needed `vchord`
   SQL update path, and still has `pgvector` available in the system operand
   image.
2. **Update in one change.** Bump `apps/immich/values.yaml` `cnpg.imageName`
   and `cnpg.postgresql.extensions[vchord].image.reference` together. For
   `ghcr.io/pgsty/cnpg/vchord:1.5.0-19`, omit the PG18 path overrides (CNPG
   defaults to `/lib` and `/share` inside the extension image) or set them to
   `/lib` and `/share`.
3. **Separate WAL archives before the upgrade.** An in-place major upgrade
   resets the system ID/timeline, and Barman WAL archives do not span majors.
   Change the plugin `serverName` or `ObjectStore` `destinationPath` (or
   otherwise preserve the old archive separately) before bumping; take a
   fresh base backup after recovery.
4. **Run the CNPG major upgrade.** ArgoCD syncs the commit; CNPG starts the
   offline `pg_upgrade` Job. Reverting `imageName` on failure auto-deletes
   the failed Job and restarts the original version without data loss.
5. **Post-upgrade extension + indexes.** `pg_upgrade` may emit
   `update_extensions.sql` in `PGDATA`; otherwise run
   `ALTER EXTENSION vchord UPDATE TO '1.5.0';` as superuser in each database
   that has it. Follow the release notes for any required
   `REINDEX INDEX CONCURRENTLY` on vchord indexes. Cluster mutations/psql
   require the user's admin kubeconfig.
6. **Verify and clean up.** Confirm `immich-database-1/2` Running, `rw`/`ro`
   endpoints populated, `immich-server` healthy, and a fresh backup
   completed. Update this document and the guard message if the extension
   image tag/layout changes. Keep the Renovate exception in place for future
   major bumps unless deliberately re-enabling them.
