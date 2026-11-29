# Core Docker daemon configuration

`daemon.json` is the intended state for `/etc/docker/daemon.json` on Core. The
automated backup captures the installed copy under each stamp's
`host-config/`, so drift in either direction is recoverable and comparable.

Keep this file and the host-side edit in the same commit; the daemon must be
restartable from this repository alone.
