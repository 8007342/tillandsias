# Configuration

`wrangler.jsonc` is the only deployment setting. `assets.directory` names the
folder that is uploaded (`./public`); `compatibility_date` pins the runtime
behaviour and only needs changing when a newer feature is wanted. There are no
environment variables and no secrets: the site is static.
