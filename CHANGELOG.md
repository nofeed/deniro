# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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

[Unreleased]: https://github.com/nofeed/deniro/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/nofeed/deniro/releases/tag/v0.1.0
