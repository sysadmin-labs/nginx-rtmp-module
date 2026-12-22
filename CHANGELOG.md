# Changelog

## Unreleased

### Fixed

- **A DASH publisher that came back wrote over the previous run.** DASH
  names a fragment by its timestamp, and a publisher that reconnects
  under the same name starts its timestamps from zero again, so the new
  run truncated and rewrote `test-0.m4v`, `test-1023.m4v` and on, in
  place, while the previous run's fragments were still on disk: the
  cleanup keeps them for two playlist lengths, and a client holding the
  previous manifest fetched the new run's frames under the old run's
  names. Measured with a 320x240 publisher killed after eight seconds and
  a 160x120 one right behind it: five fragments of the first run had their
  content replaced, inode unchanged. A new run now reads the manifest it
  finds and continues its timeline where the previous one ended, and
  `availabilityStartTime` moves back by as much, so no name is written
  twice. Without a manifest the timeline starts at zero, as before.
  `ci/stream.sh` checks that the second run takes no name the first one
  left on disk.

- CI: the sanitizer run of `t/` did not see UBSan. A running nginx writes
  UBSan's reports to stderr, which it has turned into its error log, and
  Test::Nginx wipes that log before every block, so the findings step read
  only the suite's output and the `log_path` directory, where nothing ever
  appeared. The step now has Test::Nginx collect every block's error log
  into `sanlog/`. That brought up one finding the run had passed over,
  eight times: nginx's own debug line for the query string hands a null
  pointer of length zero to `memcpy`. `ci/ubsan.suppress` names it, with
  its stack, which is nginx's alone.

- **`worker_shutdown_timeout` did not reach RTMP connections.** When the
  timeout runs out, nginx marks every connection of the old worker with
  `c->close` and calls its read handler, expecting it to close. The
  module's read handlers ignored the mark and went on reading, so after a
  reload the old worker stayed for as long as a single publisher or player
  was connected, and a player sitting on a stream keeps it there for ever.
  The RTMP session, handshake, PROXY protocol and HTTP callback handlers
  now close on it. Found by `ci/stream.sh`, which reloads nginx with a
  three second timeout under a publisher and a player: without the change
  the old worker still ran eight seconds later, with it the worker leaves
  after three and the publisher reconnects to the new one.

- **Every shared buffer was misaligned on 64-bit platforms.** The
  reference count in front of each shared output buffer took four bytes,
  which put the `ngx_chain_t` and `ngx_buf_t` behind it four bytes off
  their alignment, so every message sent and every frame handed to HLS,
  DASH or record was read through misaligned pointers. The slot is now
  padded to `NGX_ALIGNMENT`. The handshake read the peer version through a
  misaligned `uint32_t` as well and now reads it bytewise. Undefined
  behaviour that x86 forgives; UBSan reported 752 of them in one run of
  `ci/stream.sh`, and none since.

- CI: the Test::Nginx cache is now keyed by the Perl build, not just by
  the runner OS.  When the hosted image moved to Ubuntu 26.04 the cached
  `~/perl5` tree was restored against a new interpreter and every test
  file died before its first assertion with `loadable library and perl
  binaries are mismatched`, taking Build & Test, A/UBSan and Valgrind
  down together.

### Added

- `TEST_NGINX_RTMP_PORT` sets the port of the suite's rtmp listener,
  1935 unless given, so that two runs can share a machine.
- `ci/stream.sh`, the first test that sends a stream through the module.
  ffmpeg publishes a few seconds of synthetic H.264 and AAC, and ffprobe
  reads back the RTMP playback, the HLS fragments the playlist names, the
  DASH fragments the manifest names and the recording, holding codecs,
  timestamps, frame rate and length against what was asked for. It checks
  that old fragments are removed while the stream runs and everything after
  it ends, that a publisher dropped without a goodbye is taken back under
  the same name, that `rtmp_stat` lists the stream, and what a reload under
  a running stream does, which the README now describes. Build & Test runs
  it statically on every release and loaded, A/UBSan under both
  sanitizers, and Valgrind with the master, the workers and the cache
  manager under valgrind, none of which the suite's single process ever
  reaches.

## 1.3.1

First release from this repository, carrying on from upstream's v1.2.2. It
continues Roman Arutyunyan's module, whose history is intact here; his
repository has had no commit since December 2024.

This replaces 1.3.0, whose archive still carried the upstream test tree
the repository had already dropped: compiled Flash objects and a minified
JW Player, none of which the two-clause BSD notice in `LICENSE` covers.

### Fixed

- **An inherited `hls_path` or `dash_path` left the cleanup unregistered.**
  Both modules read `conf->path` to register their cleanup handler and
  merged the inherited value after that, so for an application inheriting
  the path from `rtmp{}` or `server{}` it was still empty and no cleanup
  was registered — while `hls_cleanup` and `dash_cleanup` are on by
  default. Fragments were then kept forever with nothing logged.
  Registering the path is also what makes nginx create the directory at
  startup, which is how the difference is visible from outside, and that
  is what `ci/hls.sh` asks for. The block in `t/00-directives.t` only
  sees that the warning below stays away, which is a weaker statement:
  moving the merge back below the cleanup but above the warning keeps
  that block green and brings the bug back, and `ci/hls.sh` is the gate
  that catches it.

- **Two configuration pools were never freed.** Both
  `ngx_rtmp_live_merge_app_conf` and `ngx_rtmp_core_merge_srv_conf` create
  a pool of their own with `ngx_create_pool`, hanging off no cycle, so
  nginx never knew about it and every reload left the previous one behind:
  4 KB per application and per server for the life of the process, with
  nothing failing and nothing logged. Both now hang a cleanup on
  `cf->pool`, which ties the pool to the cycle that created it. Found by
  the valgrind workflow, which reported them as definitely lost.

### Changed

- `hls on` or `dash on` without any path now logs a warning instead of
  writing nothing in silence. Deliberately a warning and not an error, so
  a configuration that starts today still starts.
- Sources moved to `src/`, with `hls/` and `dash/` below it.
- `config` uses the `auto/module` form only; the pre-1.9.11 branch it
  carried alongside could not build a loadable module.
- The README notes that `so_keepalive` is deprecated in the module's own
  command table, which it did not say.

- **The version this module reported was four releases behind.**
  `src/ngx_rtmp_version.h` said 1.1.4, a file upstream generated and then
  left behind. `ngx_rtmp_stat_module` puts the value into the statistics
  page as `<nginx_rtmp_version>` and `stat.xsl` renders it, so the stale
  number was published rather than merely wrong. `ci/version.sh` now
  holds it against `CHANGELOG.md` in the lint workflow.

### Changed

- `config` says why `USE_OPENSSL=YES` is not optional here: the RTMP
  handshake is HMAC-SHA256, so this module pulls OpenSSL into any build
  that carries it.

### Added

- Continuous integration against nginx 1.28, 1.30 and 1.31, statically and
  dynamically, with sanitizers, valgrind, CodeQL, a reload gate and a
  FreeBSD run.
- `t/00-directives.t` for what `rtmp{}` accepts, what `rtmp_stat` and
  `rtmp_control` answer, and the inherited-path case above.
- `ci/hls.sh`, which starts nginx with an inherited `hls_path` and a
  `dash_path` and asserts that nginx created both directories, so the
  cleanup registration has a gate of its own.
- `ci/version.sh`, run by the lint workflow.
