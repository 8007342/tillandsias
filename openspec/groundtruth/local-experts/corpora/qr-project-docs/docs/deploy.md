# Deploying

Every push to `main` publishes the site. Other branches publish too, but to a
throwaway address of the form `<branch>.link-page.pages.dev`; that address is
posted as a comment on the pull request and disappears when the branch is
deleted, so a change can be clicked through before it is merged.

Nothing is built: the deployment uploads `public/` byte for byte.
