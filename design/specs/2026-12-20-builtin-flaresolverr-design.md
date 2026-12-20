# Built-in FlareSolverr

The existing FlareSolverr HTTP client, clearance cache and request gate remain
the common integration for external and built-in instances. The Docker image
bundles FlareSolverr v3.5.0 (source commit
`d8b22b9798e17fce7122d2c3f95651268b376dd1`), Python, Chromium, its matching
Alpine driver and Xvfb. The upstream license remains in `/opt/flaresolverr`.

The feature is opt-in. On Admin → Indexers → FlareSolverr, check **Enabled**
and **Use built-in FlareSolverr**, then save. YAML uses `flaresolverr.enabled`
and `flaresolverr.built_in`; environment uses `FLARESOLVERR_ENABLED=true` and
`FLARESOLVERR_BUILT_IN=true`. The existing env > database > YAML > default
precedence applies independently to each setting.

Built-in mode resolves the client endpoint to `http://127.0.0.1:8191`, with
`built_in_port` / `FLARESOLVERR_BUILT_IN_PORT` allowing another port. It keeps
the saved external URL for switching back. No new port needs publishing.
The **Test** action probes the selected endpoint; save before testing a newly
enabled built-in instance and allow time for its browser startup check.

A GenServer owns the launcher Port, follows config reloads, and retries
crashes/missing executables every five seconds without failing application
startup. Disabled or external mode starts no process. Native installs can
continue using external FlareSolverr; built-in mode needs the bundled launcher.
The launcher watches stdin, acts as a Linux subreaper, and stops/reaps the
browser tree on disable, shutdown, service failure or loss of the BEAM. Browser
profiles are temporary. Child environment is restricted; upstream browser logs
are discarded because they may contain credentials or private tracker URLs.

Chromium increases image size and memory use. The existing concurrency default
of one is retained. Missing binaries, port conflicts and startup failures appear
through the existing health check; process exits are logged without URLs.

Integrate as one sandbox squash commit named
`Merge feat/builtin-flaresolverr into sandbox`, retaining the feature branch
based on `origin/master` and all preceding sandbox integrations.

Validation: focused config, service lifecycle and LiveView tests, followed by
`./dev mix precommit`. Build `Dockerfile --target flaresolverr` to validate the
browser dependencies independently of the application release. Run
`test/docker/flaresolverr_launcher_test.py` with the image's virtualenv Python,
`FLARESOLVERR_LAUNCHER=/usr/local/bin/mydia-flaresolverr` and
`FLARESOLVERR_SMOKE=1`; prepare `/app/chromedriver` owned by UID/GID 1000 as the
final image does. The smoke test uses only local HTML and checks the real
browser as UID 1000, loopback binding and cleanup of detached descendants.
