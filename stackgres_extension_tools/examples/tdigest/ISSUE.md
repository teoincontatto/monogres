Add tdigest to the extensions built by StackGres Containers: Aggregate for an on-line accumulation of rank-based statistics such as quantiles and trimmed means.

Version: 1.4.7 (latest only)
PostgreSQL: 16 and later
Licence: PostgreSQL
Needs: nothing (no shared_preload_libraries)
Dependencies or patches: none

### How
monogres: a catalog entry under build/catalog/extensions/tdigest/ and its line in index.json (teoincontatto/monogres `<commit>`, branch buildbarn-containers).
stackgres-cloud: the monogres submodule bump (`<commit>`, branch buildbarn-containers).

### Tested
Run `<run id>`: PostgreSQL 16.x, 17.x and 18.x, on amd64 and arm64. Each image built and passed its two tests (smoke: CREATE EXTENSION; shared libraries present).

Not covered yet: the extension's own regression suite, the other 16.x / 17.x / 18.x minors, Babelfish.

### Deployment
Offered in #<deploy issue> (label containers deploy).

Part of #276.
