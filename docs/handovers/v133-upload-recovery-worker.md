# v1.3.3 A10 Worker upload recovery

The implementation worker has completed local verification. The release
coordinator owns the next step of staging the three claimed paths and arranging
independent review of the resulting commit.

- Branch `codex/v133-upload-recovery-worker` in `/home/mmoptibuilds/Projects/notes-worktrees/v133-upload-recovery-worker`.
- Exact base `e9e1b4dc193d3bff364a4cb11012c957faeab470`. Unsigned code checkpoint `121f812ba3bc18b6918ac7ea4f013c85a3df0f84`. Coordinator verified ownership and staged the worker diff.
- Claimed paths are `server/sync/src/worker.ts`, `server/sync/test/server.test.ts`, and `docs/handovers/v133-upload-recovery-worker.md`.

## Setup-client contract

Send authenticated `POST /v1/library/recover-upload` with
`{libraryId, expectedSeq, previousUploaderDeviceId}`. Use the `libraryId`, `seq`,
and `uploaderDeviceId` from the same `GET /v1/library` response. Both IDs use
the v1 UUID validator. `expectedSeq` is a nonnegative JSON safe integer.

| Result | Meaning |
| --- | --- |
| `200 {libraryId, deviceId}` | The active requesting device owns this upload at the requested sequence. The success body is identical to init. |
| `400` with `error: "input"` | Malformed JSON or invalid request fields. |
| `401` with `error: "auth"` | Missing or invalid bearer token, or the requesting device is revoked or absent. |
| `409` with `error: "library"` | The predecessor is active, the library is missing or ready, or the requested ID, sequence, or uploader no longer matches. Refresh library and device state before trying again. |
| `413` with `error: "size"` | The request exceeds the existing Worker body limit. |

The database update checks the library ID, exact sequence, `uploading` state,
and current uploader together. The predecessor must be revoked or absent. The
update also checks and locks the active requester row against concurrent
revocation. It changes only `uploader_device_id`. The same library, sequence,
records, record revisions and clocks, complete and partial blobs, and cached
head are preserved. The client can resume with the existing push and blob
offset rules, then call `POST /v1/library/ready` as the new uploader. The existing
`init` endpoint still returns its `exists` conflict for an existing library.

For a lost response, resend the same body with credentials for the same device.
The read-only replay path requires that this device already own the same
uploading library at the exact sequence and that the submitted predecessor be
revoked or absent. The schema only stores the current uploader, so replay
confirms current ownership and cannot establish which predecessor was replaced.
A change to the sequence or a transition to `ready` ends replay eligibility.

## Verification

Linux x86_64, Node `v26.13.1`, npm `12.2.3`, locked dependencies, and the
synthetic PGlite fixture with the existing migrations. Worker commands ran from
`server/sync`.

| Command | Result |
| --- | --- |
| `npm ci --cache /tmp/notes-v133-upload-recovery-npm-cache` | Exit 0. npm reported the esbuild postinstall script was blocked. Both builds succeeded with the locked packages. |
| `npm test -- test/server.test.ts -t 'v1 upload recovery' --reporter=dot` with the regression on the base Worker | Exit 1. The active requester with an absent predecessor got 404 where 200 was expected. |
| Same focused command on the candidate | Exit 0. 8 passed and 34 outside the filter. |
| `npm run typecheck` | Exit 0. An earlier run reported TS2698 in the fixture snapshot spreads. Typing the PGlite query result resolved it. |
| `npm run build` | Exit 0. The route is present in the production and test bundles. The production bundle excludes `/v1/test/`. |
| `npm test` | Exit 0. All 42 tests passed with the bundles present. |
| `git diff --check` | Exit 0. |

Coverage includes invalid, missing, unregistered, and revoked credentials,
revocation between authentication and the conditional update, invalid input,
an active predecessor, mismatches without a reset, transfer after revocation
or absence, preserved records and blobs, a single winner among competing
recipients, exact-revision replay, and existing init, push, blob, and ready
behavior. Independent review of the resulting commit and setup-client
integration remain with the coordinator. All checks here were local.
