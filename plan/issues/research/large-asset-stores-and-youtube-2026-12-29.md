# Where large produced files live: this host, a remote store, YouTube

- classification: research (three read-only agents, 2026-12-29), order 3119-xdrv
- status: input for the operator's decisions. Nothing here is implemented.
- **V** = page re-read by a second agent; **R** = one agent's reading, check before citing.
- builds on `openspec/changes/project-exchange-folder/`

## Ruling it serves (operator, 2026-12-29)

Pipelines stay in Git and reproducible. Large results are controlled by id only,
like build outputs. For now each host keeps its own. Video goes to fast local
storage first, then to a cloud.

## Two classes of file

- **Reproducible:** losing it costs render time. One checked copy is enough.
- **Irreplaceable:** approved finals, recordings, hand-made work. Two copies on
  separate devices, one away from this host, before it counts as saved.

Generative and GPU renders may not come out identical twice. So a hash names the
file, not the recipe, and approving a file should move it to the second class.

## What a store must promise

| Now, on each host | When there is a remote | When hosts pool storage |
|---|---|---|
| "Saved" survives a power cut and was read back | Resume a broken upload | Re-make a lost copy |
| Never overwrite; never show half a file | Two writers cannot both create one id | Agree while some hosts sleep |
| Re-check hashes on a schedule | Encrypt before a third party holds it | |
| Clean up only what no manifest names | Practise restoring, on a schedule | |
| Per-project access and a size limit | | |

## Remote and pooled stores

- **Nextcloud (R):** good enough as a first remote. It stores a client's checksum
  without checking it on a normal upload, and no per-folder app password was found.
  So: a separate account, and our own read-back. Not the only copy of finals.
- **Paid object storage (R):** Backblaze B2 about $7 per TB a month, Cloudflare R2
  about $18.50 with free downloads. Both state eleven nines.
- **Pooling (R):** Garage, Ceph and similar need a majority of nodes awake, which
  sleeping laptops break. MinIO's repository is archived. Copying immutable,
  hash-named files between hosts has no conflicts and tolerates sleep. Garage
  becomes sensible with three always-on nodes.

## YouTube

**It fits as a private review room and a publisher. It cannot hold masters.**

- **V** The owner can download their uploads only as 720p or 360p MP4. The file is
  re-encoded, so our hash never matches again. (Google Takeout also exports
  uploads; whether it returns originals is not confirmed.)
- **R** The developer policy forbids API clients to "download, import, backup, cache,
  or store copies" without written approval. (Section seen only in summary.)
- **R** A video's file cannot be replaced: every new cut is a new video and link.
- **R** The spam policy covers private videos too, including many near-identical
  automated uploads. Upload chosen cuts, not every render.
- **V** Since 2026-11-02 uploads from unverified API projects are no longer forced to
  private, and a missing privacy value means PUBLIC. We must always send `private`.
- **R** 100 uploads a day per API project; 256 GB a file; over 15 minutes needs a
  phone-verified channel.
- **R** YouTube may show ads even on channels that do not monetise.

### Credentials

- **V** The sign-in for devices without a browser does not offer `youtube.upload`.
  So: the browser sign-in returning to this computer.
- **V** One API project per client, and its credentials must not be embedded in open
  source. So each user makes their own Google Cloud project.
- **R** While that project is in "Testing", sign-ins expire after 7 days.
- Scopes: `youtube.upload` and `youtube.readonly`. **R** These cannot edit, publish
  an existing video or delete. `youtube.upload` CAN upload as public, so the
  host service must fix `private` itself. The token stays in Vault, never in a forge.

### Controls

| Who | May |
|---|---|
| Agent | Ask for one finished file to be uploaded: id, title, description |
| Host service | Upload as private, refuse a hash already sent, cap uploads per day, record hash to video id |
| Owner, in YouTube Studio | Publish, schedule, delete, audience and AI labels |

**V** The policy requires that users "must have actively consented" to what a client
does for them. Safest reading: the owner approves each upload in the tray.

## Recommended order

1. Exchange folder, then results by hash on this host.
2. One remote for irreplaceable files.
3. YouTube private upload: one command, one file, owner approval, no edit or delete.
4. Pooling between hosts, by copying hash-named files.

## Sources

- https://developers.google.com/youtube/v3/revision_history
- https://developers.google.com/youtube/v3/docs/videos/insert
- https://developers.google.com/youtube/terms/developer-policies
- https://developers.google.com/youtube/v3/guides/auth/devices
- https://developers.google.com/youtube/v3/determine_quota_cost
- https://developers.google.com/identity/protocols/oauth2
- https://support.google.com/youtube/answer/56100 (downloads), /55770 (replacing),
  /71673 (length), /2801973 (spam), /72851 (ads)
- https://docs.nextcloud.com/server/latest/developer_manual/client_apis/WebDAV/basic.html
- https://garagehq.deuxfleurs.fr/documentation/reference-manual/configuration/
- https://github.com/minio/minio
- https://developers.cloudflare.com/r2/pricing/
- https://www.backblaze.com/cloud-storage/pricing
