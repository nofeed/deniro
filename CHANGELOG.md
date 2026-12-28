# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.5.3] - 2026-12-28

### Fixed

- `:added_after` strings are exactly RFC 3339 `date-time`. Lower case `t` and `z` and the offset
  `-00:00`, which raised `ArgumentError`, are accepted. A leap second (`23:59:60Z`) still raises, as
  `DateTime` does not have it.
- **Behaviour change**: `:added_after` strings that were accepted before now raise `ArgumentError`:
  offsets such as `+00` and `+0000`, a space instead of `T`, a comma before the fraction, and a sign
  before the year. So does a string or `DateTime` whose year in UTC is before 0000 or after 9999.

### Changed

- CI installs devenv from the nixpkgs revision in `devenv.lock`, as the devenv of the newest
  nixpkgs does not build.
- `mix.lock` has stix 0.6.2, the newest, so local checks test the adapter with it, and mint 1.12.2,
  which fixes CVE-2026-155482. Applications have their own lock: run `mix deps.update mint` there.
- The README and the docs of `:api_root_elsewhere` say what to do when a server behind a proxy, such
  as OpenCTI, names its internal address: pass its API root URL to `Deniro.open/2`.

## [0.5.2] - 2026-12-23

### Added

- `Deniro.Decoder.Stix.with_raw/1`: decodes as `decode/1` does and keeps each object as sent next
  to its struct, as `%{object: struct, raw: map}`. Use it as
  `decoder: &Deniro.Decoder.Stix.with_raw/1`. The objects of a page take about 1.7 times the
  memory they take with `decode/1`.

### Changed

- `mix.lock` has stix 0.5.4, the newest, so local checks test the adapter with it.
- CI also runs every Monday at 06:00 UTC, and by hand, so a new stix release is tested even if
  deniro has not changed.

## [0.5.1] - 2026-12-22

### Fixed

- `Deniro.open/2` refuses a discovery `default` over 2,048 bytes as `:invalid_api_root`, before
  resolving it, instead of making it the client's `api_root`. Its `cause` has the first 200 bytes,
  without credentials. Behaviour change: such a `default` was accepted in 0.5.0.

### Changed

- The docs of `Deniro.open/2` and of `:no_default_api_root` say that its `api_roots` are not
  checked, and that the way to use one is to pass it to `Deniro.open/2`, which checks it.

## [0.5.0] - 2026-12-22

### Added

- `Deniro.open/2` and `Deniro.open!/2`: a client from a URL that is either the discovery URL of a
  server or an API root, such as one a user pastes. From discovery, the `default` API root is
  resolved against the URL and requested to check it; the client's `api_root` is an absolute URL.
  The credentials only go to the scheme, host and port of the URL given.
- The error reasons `:not_taxii_endpoint`, for a reply that is neither discovery nor an API root,
  `:no_default_api_root`, for discovery without a `default`, with its `api_roots` in `cause`, and
  `:api_root_elsewhere`, for a `default` on another scheme, host or port, and `:invalid_api_root`,
  for a `default` that cannot be used in itself: not a string, malformed, or with credentials, a
  query or a fragment. URLs in their `cause` have no credentials, even if the server sent some.

### Known limitations

- The timeout of `Deniro.await_status/3` is best effort: no wait passes it, but a request in
  progress is not stopped, so a slow server makes it end later. A hard bound may come later, if
  someone needs it.

## [0.4.1] - 2026-12-22

### Fixed

- Streams from a server that sends `more` without `next` no longer skip the objects added at
  the instant that ends a page and did not fit in it. They continue from `Deniro.cursor/1` of
  the page, so those objects come again. If the last date of a page is not later than that of
  the page before, the error is `:pagination_loop` with `cause: {:same_instant, date}`, rather
  than skip the rest of that instant: either the page is all one instant, or the server ignores
  `added_after`. This replaces the cause `:date_not_later`. **Behaviour change:** such a stream
  can repeat objects at page boundaries, and can fail with `:same_instant`, which a larger
  `:limit` gets past when the page is all one instant. With `limit: 1` it always fails if there
  is more than one page.
- A custom `:retry` function sees the retries made so far in the private `:req_retry_count` of
  the request it gets, 0 for the first failure. In 0.4.0 it was not set.
  **Behaviour change:** a `:retry` function that reads it gets a number instead of `nil`.

### Known limitations

- `Deniro.await_status/3` still does not stop a request in progress at its timeout, so a slow
  server makes it end later. It is planned for 0.5.

## [0.4.0] - 2026-12-21

### Changed

- **Breaking:** deniro makes the retries of a request itself, instead of `Req`, so that it can count
  their waits. It applies the same options of `Req` in `:req_options`: `:max_retries`,
  `:retry_delay`, `:retry` and `:retry_log_level`. Values that deniro cannot apply now raise
  `ArgumentError` when `Deniro.Client.new/1` is called: a `:retry` that is not a function of 2
  arguments or `false` (such as `:transient`), a `:retry_delay` that is not a non-negative integer
  or a function of 1 argument, a `:max_retries` that is not a non-negative integer, and a
  `:retry_log_level` that is not a level of `Logger` or `false`. A `:retry` function may return
  `{:delay, milliseconds}` with `:retry_delay` set, which `Req` refused. A custom `:retry` function
  no longer sees how many retries were made: the private `:req_retry_count` of `Req` in the request
  it gets stays 0. The log line of a retry names the status, or only the kind of exception.
- **Breaking:** `telemetry` 1.3 or later is required, for the `attempts` measurement.
- The cursor to save is `Deniro.cursor/1` of a page, after each page, instead of the last
  `date_added_last` once the stream ends. Objects added at the instant of the cursor come again
  when the stream resumes: deduplicate by `id` and version. A stream from a server that sends
  `more` without `next` can still skip objects within the stream itself, as before.
- The `cause` of `:request_too_large` for an object too large on its own also has its `index` in
  the list.
- A `Retry-After` with a sign, such as `+5`, is not valid, as RFC 9110 says. It was read as a
  number of seconds.

### Added

- `:page_interval`, for streams and as a default on the client: the least time from the start of
  one page request to the start of the next. Waits for retries do not count. Defaults to 0.
- `:max_retry_wait`, for streams and as a default on the client: the most time a stream waits for
  retries. When the next wait would pass it, the error is `:retry_wait_exhausted`, whose `cause`
  is `%{waited: ms, max: ms, error: last_error}`. Defaults to `:infinity`.
- `Deniro.cursor/1`: a microsecond before the `date_added_last` of a page.
- Telemetry: a `[:deniro, :request, :retry]` event before each retry, with the `delay` and the
  number of the `attempt` to come, and `attempts` in the measurements of `stop`.
- Property tests, with `stream_data`, of paging against a model server, resuming, filters,
  retries and waits, writing, decoding and error messages. `PROPERTY_RUNS` sets the runs of each.

### Known limitations

- A stream from a server that sends `more` without `next` skips objects added at the same instant
  as the last object of a page, without an error.
- `Deniro.await_status/3` does not stop a request in progress at its timeout, so a slow server
  makes it end later.

## [0.3.1] - 2026-12-21

### Fixed

- The message of `:request_too_large` for an object too large on its own said the limit was the
  API root's, also when it came from the `:max_content_length` option.
- Error messages replace bytes that are not valid UTF-8 with U+FFFD, so a C1 control sent as a
  single byte does not reach a log.
- Error messages keep 200 code points of the server's text, not 200 graphemes, which could be
  megabytes.
- Error messages cut the media type and the status that a server sent to 200 code points too.
- Error messages also replace the marks and controls of the direction of text (U+200E, U+200F,
  U+202A to U+202E, U+2066 to U+2069), which can reorder what a log line shows.
- `Deniro.await_status/3` does not make a retry whose wait would end after its timeout, whatever
  sets the wait. Before, only `Retry-After` was checked. A server that keeps failing now ends the
  wait at the timeout.
- `Deniro.add_objects/4` with no objects returns `{:ok, []}` without fetching the API root.
- `Deniro.add_objects/4` accepts 201 as well as 202, and `Deniro.delete_object/4` accepts 202 and
  204 as well as 200. These were `:http_error` before.
- An object that `JSON` cannot encode raises `ArgumentError` with its index in the list, instead
  of `Protocol.UndefinedError`.

### stix 0.4

deniro's decoding does not change, and `stix` 0.3 still works. With `stix` 0.4 or later,
`Deniro.Decoder.Stix` gives what `stix` gives:

- `extension-definition` objects decode to `Stix.V21.ExtensionDefinition` instead of
  `Stix.V21.Unsupported`.
- The extensions of files (`archive-ext`, `ntfs-ext`, `pdf-ext`, `raster-image-ext`,
  `windows-pebinary-ext`) are structs, such as `Stix.V21.File.PDFExt`, and are checked.
- An object with an extension under an `extension-definition--` key without a valid
  `extension_type` is rejected, so it goes to the envelope's `errors`.
- From 0.4.1, objects of the custom types in `config :stix, custom_types:` decode to their own
  structs, and `Stix.V21.decode/2` takes `:types` and `:extension_definitions`, as a function
  decoder. The README shows how.

## [0.3.0] - 2026-12-21

Reading does not change, except that error messages also clean C1 control characters and line
separators.

### Added

- `Deniro.add_objects/4` adds objects, maps or `stix` structs, to a collection. It splits them into
  envelopes of at most the API root's `max_content_length`, or the `:max_content_length` option,
  and returns a `Deniro.Status` for each.
- `Deniro.await_status/3` gets a status until it is complete, with a timeout (2 minutes), and waits
  that double from 1 second up to 30 seconds, with jitter.
- `Deniro.delete_object/4` deletes an object, or the versions that `match` selects.
- `!` variants of the three.
- Error reasons: `:not_writable`, for a collection whose `can_write` is false or a write refused
  with 403; `:request_too_large`, for 413 or an object larger than the limit on its own;
  `:unprocessable`, for 422; `:partial_write`, when an envelope fails after others were added; and
  `:timeout`, from `Deniro.await_status/3`.
- Telemetry metadata has the `method`.

### Changed

- A POST is retried only when the server cannot have processed it: 429, 503 with `Retry-After`, a
  refused connection, or an HTTP/2 request the server did not process. Other requests are retried
  as before.
- `Exception.message/1` of a `Deniro.Error` also replaces C1 control characters (U+0080 to U+009F)
  and the line separators U+2028 and U+2029 in the server's text.
- `stix` is allowed up to 1.x: `~> 0.3 or ~> 1.0`.

## [0.2.1] - 2026-12-21

No behaviour changes except two: error messages are shorter, and `Deniro.discover/1` checks its URL.

### Fixed

- `Exception.message/1` of a `Deniro.Error` shows the server's `title` and `description` with
  control characters as spaces, and cuts each at 200 characters, so a server cannot forge or
  flood log lines. The fields are kept as sent.
- `Deniro.discover/1` checks the URL as other requests do, so after a struct update of `:url`
  it does not send credentials over plain HTTP or with credentials in the URL. It raises
  `ArgumentError`.

### Added

- Docs: memory per page as a multiple of its size, and how to use a proxy and a private
  certificate authority.

## [0.2.0] - 2026-12-21

Nothing changes without a decoder.

### Added

- `Deniro.Decoder.Stix` decodes objects to the structs of `stix`, an optional dependency from
  0.3.0. An object that `stix` rejects is in the envelope's `errors` with its `Stix.Error`.

## [0.1.1] - 2026-12-20

**This patch release changes behaviour.** Code that worked with 0.1.0 can now fail, see Changed for
the details:

- API roots on another host than `:url` raise.
- Responses are limited to 128 MB.
- Credentials are validated.
- The types of fields and arguments are checked more strictly.
- Streams stop on pages that would never end.

### Fixed

- Credentials no longer appear in error messages, nor in `inspect/1` of the client's `request` or
  with `structs: false`. A raw mutual TLS `:key` still does, so prefer `:keyfile`.
- `Deniro.discover/1` requests `:url` itself if its path is a prefix and `/taxii2`, for servers
  that have discovery under a path, such as ThreatConnect.
- Streams stop with `:pagination_loop` if the server sends 10 pages in a row without objects, or a
  date that is not later than the last one. They could be endless.
- Streams take about as long as `get_objects/3` for the same page, and manifests are read in about
  half the time.

### Changed

These can now fail where 0.1.0 did not:

- An API root on another scheme, host or port than `:url` raises `ArgumentError`, because the
  credentials would go there. Build a client for that host.
  `Deniro.Client.new/1` checks this too, so a wrong `:api_root` fails before the first request.
- Credentials with control characters, such as a newline at the end, or with whitespace around them
  raise `ArgumentError`. So do header names that are not valid, and a Basic user with a colon.
- Responses over 128 MB are an error, `:response_too_large`. See `:max_body_size`.
- Resources with fields of the wrong type are an error, `:invalid_response`: `title`, `api_roots`
  and `default` of a discovery, `versions` of an API root or an object, `id`, `status` and the counts
  of a status, `id`, `title` and `media_types` of a collection, `id`, `version` and `media_type` of a
  manifest record, and `next` of a last page.
- These raise `ArgumentError`: identifiers that are not strings, a `:match` that is not a keyword
  list, an unknown atom as `:version`, a `:decoder` that is not a function or a decoder module, a
  decoder that returns something else than `{:ok, term}` or `{:error, reason}`, and a
  `:max_retry_after` that is not a non-negative integer.
- The new checks of streams, under Fixed.

Also, responses are never compressed, whatever `:req_options` says, and a negative `Retry-After` is
not valid, so the request is not retried.

### Added

- `Deniro.Client.put_api_root/2` sets the API root, with the same checks as a request.
- `:max_body_size`, and the `:response_too_large` reason of `Deniro.Error`.
- `:auth` takes a list, to combine mutual TLS with HTTP Basic, for example.
- Telemetry events have the `host` in their metadata.

## [0.1.0] - 2026-12-20

### Added

- The read side of TAXII 2.1: discovery, API roots, collections, objects, object versions,
  manifests and status, with every filter.
- Lazy streams of the pages of collections and manifests, which continue with `added_after` if the
  server sends no `next`, and stop if it repeats a page.
- HTTP Basic, bearer token, API key header and mutual TLS authentication. Credentials are never
  shown by `inspect/1`, plain HTTP is refused except on the local computer, and
  redirects are not followed.
- A `:decoder` option to turn objects into something other than maps, with an error for each object
  that cannot be decoded.
- Retries that respect `Retry-After`, up to a limit, and telemetry events.

[Unreleased]: https://github.com/nofeed/deniro/compare/v0.5.3...HEAD
[0.5.3]: https://github.com/nofeed/deniro/compare/v0.5.2...v0.5.3
[0.5.2]: https://github.com/nofeed/deniro/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/nofeed/deniro/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/nofeed/deniro/compare/v0.4.1...v0.5.0
[0.4.1]: https://github.com/nofeed/deniro/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/nofeed/deniro/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/nofeed/deniro/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/nofeed/deniro/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/nofeed/deniro/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/nofeed/deniro/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/nofeed/deniro/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/nofeed/deniro/releases/tag/v0.1.0
