# link-page

A one-page personal link hub, served as a static site.

## Layout

- `public/index.html` — the page: a name, an avatar and a list of links.
- `public/qr.js` — the share dialog.
- `wrangler.jsonc` — the static-site deployment config.

## The QR dialog

The "Share" button opens the QR dialog. The QR code it shows encodes the
page's canonical URL with a `?ref=qr` query parameter appended, so visits that
came from a scanned code can be told apart from typed or clicked ones. It
encodes nothing else: no tracking id, no user data, and no timestamp. The code
is drawn client-side at error-correction level M, so a phone can still read it
when the printed copy is slightly damaged.

## Deploy

Push to `main`; the deployment publishes `public/` as-is.
