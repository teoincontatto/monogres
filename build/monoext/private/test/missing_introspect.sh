#!/bin/bash
# The failure of an extension version that has no committed test introspect while
# another version of the extension has one.
#
# The introspect is what names the version's upstream suites, so without it they
# are not rendered and the version looks tested by its smoke test alone.
set -eu
ext="${1:?extension name}"
version="${2:?extension version}"
echo "ERROR: ${ext} ${version} has no test introspect, so its upstream suites do not run." >&2
echo "       Create catalog/extensions/${ext}/introspect/${ext}~${version}.json with:" >&2
echo "         bazel run //catalog/extensions:update_ext_introspect~${ext}~${version}" >&2
exit 1
