# Google SDK source snapshots

These are the exact source revisions resolved for DriveCinema, with upstream licenses retained. See provenance.json for repositories, versions and revisions. No Google runtime source was changed. Package manifests use sibling local paths; upstream GoogleSignIn test targets and their unused OCMock dependency are omitted. This keeps Xcode Cloud from requiring installation permissions on Google / OpenID GitHub organizations.

To update, resolve and build the upstream graph in a separate checkout, then regenerate with Scripts/vendor_google_dependencies.py and review changes. The committed project consumes the local package at Vendor/Google/GoogleSignIn-iOS.
