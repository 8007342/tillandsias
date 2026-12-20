# Links

The list on the page is not written in the HTML. `public/links.json` holds an
array, one object per entry, and `public/index.html` renders it at load time.

Each object needs a `label` (the text shown) and an `href` (where it goes). An
optional `icon` names a file under `public/icons/`; without one the entry is
drawn as text only. Order in the array is the order on the page, so to put a
new entry first, put it first in the file.
