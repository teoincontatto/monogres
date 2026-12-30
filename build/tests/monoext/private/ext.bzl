"""
Unit tests for monoext/private/ext.bzl pure helpers:

- `_build_external(extensions, versions_deps, base_versions, hub_name)`:
  per-extension JSON entry assembly, including is_compatible filtering and the
  pre-qualification of `entry.deps.{ext_v}.{buildtime,runtime}` alias labels.
- `_build_contrib(extensions, versions_deps)`: per-contrib JSON entry assembly,
  including the `deps/<kind>` labels an entry carved into a layer of its own
  needs (empty for the contribs that ask nothing of the distro)
- `_read_contrib_deps(ctx, catalog_label, contrib_names, key)`: the
  hand-written tables of what the carved-out entries need, from the distro
  (`deps`) and beside them in their image (`test_ext`)
- `_declare_build_data(ext_name, build_data, declared)`: the repo holding the
  files an extension's build stages instead of downloading them itself
- `_synth_ext_test_meta(...)`: the discovered suites kept apart from the ones
  the catalog declares
- `_check_test_specs(...)`: a `test_ext.test` spec that matches no base version
- `_introspect_manifest(...)`: every version of an extension with introspects
"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")

# buildifier: disable=bzl-visibility
load("//monoext/private:ext.bzl", _Ext = "testing")

# buildifier: disable=bzl-visibility
load("//monoext/private/ext:schema.bzl", _ExtSchema = "schema")

# buildifier: disable=bzl-visibility
load("//monoext/private/pkgs:schema.bzl", _PkgsSchema = "schema")
load("//tests:suite.bzl", _test_suite = "test_suite")

# --- _build_external -------------------------------------------------------

def _build_external_basic_test_impl(ctx):
    """One ext × one version × two compatible PG versions."""
    env = unittest.begin(ctx)

    bt = _PkgsSchema.DepsInfo.new(
        packages = ["libssl-dev"],
        pkgs_labels = ["@pg_pkgs//deb/libssl-dev:libssl-dev"],
        sysroot_labels_by_arch = {
            "amd64": "@pgbuildtime-bt//debian/12/amd64:sysroot",
            "arm64": "@pgbuildtime-bt//debian/12/arm64:sysroot",
        },
    )
    versions_deps = {
        "citus": {
            "13.2.0": _PkgsSchema.VersionDeps.new(buildtime = bt),
        },
    }
    extensions = {
        "citus": _ExtSchema.ExtensionEntry.new(
            ext_versions = ["13.2.0"],
            is_contrib = False,
            metadata = {},  # no compatible_with → `*` → all PG versions compatible
            source_repo = "pg_ext_src--citus",
            lock = "@pg_ext_src--citus//:lock.json",
        ),
    }

    entries = _Ext._build_external(
        extensions,
        versions_deps,
        base_versions = ["17.0", "18.1"],
        base_flavor = "postgres",
        hub_name = "pg_ext",
    )

    asserts.equals(env, ["citus"], sorted(entries))

    entry_dict = json.decode(entries["citus"])

    # simulate the lock-merge so from_dict works
    entry_dict["lock"] = {}
    entry = _ExtSchema.ExtExternalEntry.from_dict(entry_dict)

    asserts.equals(env, "citus", entry.name)
    asserts.equals(env, "pg_ext_src--citus", entry.source_repo)
    asserts.equals(env, False, entry.is_contrib)
    asserts.equals(
        env,
        {"13.2.0": ["17.0", "18.1"]},
        entry.compatible_base_versions,
    )
    asserts.equals(
        env,
        ["libssl-dev"],
        entry.versions_deps["13.2.0"].buildtime.packages,
    )
    asserts.equals(env, None, entry.versions_deps["13.2.0"].runtime)

    # deps are pre-qualified with the hub name
    asserts.equals(
        env,
        "@pg_ext//citus/13.2.0/deps/buildtime:sysroot",
        entry.deps["13.2.0"].buildtime.sysroot,
    )
    asserts.equals(
        env,
        ["@pg_ext//citus/13.2.0/deps/buildtime/pkgs:libssl-dev"],
        entry.deps["13.2.0"].buildtime.packages,
    )
    asserts.equals(env, None, entry.deps["13.2.0"].runtime.sysroot)
    asserts.equals(env, [], entry.deps["13.2.0"].runtime.packages)

    # sources: one per ext_version (sorted)
    asserts.equals(env, 1, len(entry.sources))
    asserts.equals(env, "13.2.0", entry.sources[0].version)
    asserts.equals(env, "@pg_ext//citus/13.2.0:dir", entry.sources[0].dir)
    asserts.equals(env, "@pg_ext//citus/13.2.0:files", entry.sources[0].files)

    # targets: one per (ext_v × compatible base_v), artifact baked
    asserts.equals(env, 2, len(entry.targets))
    asserts.equals(env, "17.0", entry.targets[0].base_version.version)
    asserts.equals(env, "postgres~17.0", entry.targets[0].base_version.name)
    asserts.equals(
        env,
        "@pg_ext//citus/13.2.0/17.0:17.0",
        entry.targets[0].artifact,
    )
    asserts.equals(env, entry.sources[0], entry.targets[0].source)
    asserts.equals(
        env,
        "@pg_ext//citus/13.2.0/18.1:18.1",
        entry.targets[1].artifact,
    )

    return unittest.end(env)

build_external_basic_test = unittest.make(_build_external_basic_test_impl)

def _build_external_exec_properties_test_impl(ctx):
    """`exec_properties` come from the tag map, never from catalog metadata."""
    env = unittest.begin(ctx)

    def entry(name, metadata = {}):
        return _ExtSchema.ExtensionEntry.new(
            ext_versions = ["1.0.0"],
            is_contrib = False,
            metadata = metadata,
            source_repo = "pg_ext_src--" + name,
            lock = "@pg_ext_src--%s//:lock.json" % name,
        )

    entries = _Ext._build_external(
        {
            "big": entry("big"),
            "plain": entry("plain", {"exec_properties": {"size": "large"}}),
        },
        {},
        base_versions = ["18.1"],
        base_flavor = "postgres",
        hub_name = "pg_ext",
        exec_properties = {"absent": {"x": "y"}, "big": {"size": "large"}},
    )

    def decoded(name):
        d = json.decode(entries[name])
        d["lock"] = {}
        return _ExtSchema.ExtExternalEntry.from_dict(d)

    asserts.equals(env, {"size": "large"}, decoded("big").exec_properties)
    asserts.equals(env, {}, decoded("plain").exec_properties)
    asserts.equals(env, ["big", "plain"], sorted(entries))

    return unittest.end(env)

build_external_exec_properties_test = unittest.make(
    _build_external_exec_properties_test_impl,
)

def _build_external_compatible_with_filters_test_impl(ctx):
    """`compatible_with` metadata filters the PG versions listed per ext_version."""
    env = unittest.begin(ctx)

    extensions = {
        "myext": _ExtSchema.ExtensionEntry.new(
            ext_versions = ["1.0.0"],
            is_contrib = False,
            metadata = {"compatible_with": {"postgres": {"1.0.0": "<18"}}},
            source_repo = "pg_ext_src--myext",
            lock = "@pg_ext_src--myext//:lock.json",
        ),
    }

    entries = _Ext._build_external(
        extensions,
        versions_deps = {},
        base_versions = ["16.0", "17.0", "18.1"],
        base_flavor = "postgres",
        hub_name = "pg_ext",
    )

    entry_dict = json.decode(entries["myext"])
    entry_dict["lock"] = {}
    entry = _ExtSchema.ExtExternalEntry.from_dict(entry_dict)

    # 18.1 filtered out by <18
    asserts.equals(
        env,
        {"1.0.0": ["16.0", "17.0"]},
        entry.compatible_base_versions,
    )

    return unittest.end(env)

build_external_compatible_with_filters_test = unittest.make(
    _build_external_compatible_with_filters_test_impl,
)

def _build_external_no_deps_gives_empty_deps_test_impl(ctx):
    """If the ext has no deps, deps.{ext_v}.{kind} is empty (sysroot=None)."""
    env = unittest.begin(ctx)

    extensions = {
        "noset": _ExtSchema.ExtensionEntry.new(
            ext_versions = ["0.3.0"],
            is_contrib = False,
            metadata = {},
            source_repo = "pg_ext_src--noset",
            lock = "@pg_ext_src--noset//:lock.json",
        ),
    }

    entries = _Ext._build_external(
        extensions,
        versions_deps = {},
        base_versions = ["18.1"],
        base_flavor = "postgres",
        hub_name = "pg_ext",
    )

    entry_dict = json.decode(entries["noset"])
    entry_dict["lock"] = {}
    entry = _ExtSchema.ExtExternalEntry.from_dict(entry_dict)

    asserts.equals(env, {}, entry.versions_deps)
    asserts.equals(env, None, entry.deps["0.3.0"].buildtime.sysroot)
    asserts.equals(env, [], entry.deps["0.3.0"].buildtime.packages)
    asserts.equals(env, None, entry.deps["0.3.0"].runtime.sysroot)
    asserts.equals(env, [], entry.deps["0.3.0"].runtime.packages)

    return unittest.end(env)

build_external_no_deps_gives_empty_deps_test = unittest.make(
    _build_external_no_deps_gives_empty_deps_test_impl,
)

# --- _build_contrib --------------------------------------------------------

def _build_contrib_basic_test_impl(ctx):
    """Contrib entries have ext_versions as PG-version list + pre-baked targets."""
    env = unittest.begin(ctx)

    extensions = {
        "pgcrypto": _ExtSchema.ExtensionEntry.new(
            ext_versions = ["17.0", "18.1"],
            is_contrib = True,
            metadata = {"files": {"18.1": ["lib/pgcrypto.so"]}},
        ),
    }

    entries = _Ext._build_contrib(
        extensions,
        {},
        hub_name = "pg_ext",
        base_flavor = "postgres",
    )

    asserts.equals(env, ["pgcrypto"], sorted(entries))

    entry = _ExtSchema.ExtContribEntry.decode(entries["pgcrypto"])
    asserts.equals(env, "pgcrypto", entry.name)
    asserts.equals(env, ["17.0", "18.1"], entry.ext_versions)
    asserts.equals(
        env,
        {"files": {"18.1": ["lib/pgcrypto.so"]}},
        entry.metadata,
    )
    asserts.equals(env, True, entry.is_contrib)

    # targets baked: one per PG version with hub-qualified artifact labels
    asserts.equals(env, 2, len(entry.targets))
    asserts.equals(env, "17.0", entry.targets[0].base_version.version)
    asserts.equals(
        env,
        "@pg_ext//contrib/pgcrypto/17.0:tar",
        entry.targets[0].artifact,
    )
    asserts.equals(
        env,
        "@pg_ext//contrib/pgcrypto/18.1:tar",
        entry.targets[1].artifact,
    )

    # Most of contrib needs nothing Debian-side that PostgreSQL itself does not,
    # so no `deps/` package is rendered and nothing points at one.
    asserts.equals(env, [], entry.targets[0].deps.runtime.packages)
    asserts.equals(env, None, entry.targets[0].deps.runtime.sysroot_tar)

    return unittest.end(env)

build_contrib_basic_test = unittest.make(_build_contrib_basic_test_impl)

def _build_contrib_deps_test_impl(ctx):
    """A contrib carved into a layer carries its own distro deps.

    It cannot inherit them: the base image it composes onto stopped shipping the
    entry, and with it the interpreter the entry links.
    """
    env = unittest.begin(ctx)

    runtime = _PkgsSchema.DepsInfo.new(
        packages = ["libperl5.40"],
        pkgs_labels = ["@pg_pkgs//deb/libperl5.40:libperl5.40"],
        sysroot_labels_by_arch = {
            "amd64": "@pgbuildtime-perl//debian/13/amd64:sysroot",
        },
        sysroot_tar_labels_by_arch = {
            "amd64": "@pgbuildtime-perl//debian/13/amd64:sysroot.tar",
        },
    )

    extensions = {
        "plperl": _ExtSchema.ExtensionEntry.new(
            ext_versions = ["18.1"],
            is_contrib = True,
            metadata = {"files": {"18.1": ["lib/plperl.so"]}},
        ),
    }

    entries = _Ext._build_contrib(
        extensions,
        {"plperl": {"18.1": _PkgsSchema.VersionDeps.new(runtime = runtime)}},
        hub_name = "pg_ext",
        base_flavor = "postgres",
    )

    target = _ExtSchema.ExtContribEntry.decode(entries["plperl"]).targets[0]

    # Qualified against the contrib package, which is where `contrib.bzl`
    # renders the `deps/` tree -- the two read the same prefix.
    asserts.equals(
        env,
        ["@pg_ext//contrib/plperl/18.1/deps/runtime/pkgs:libperl5.40"],
        target.deps.runtime.packages,
    )
    asserts.equals(
        env,
        "@pg_ext//contrib/plperl/18.1/deps/runtime:sysroot_tar",
        target.deps.runtime.sysroot_tar,
    )

    # A contrib is compiled inside the base flavor's own build, so it has no
    # buildtime deps of its own however many runtime ones it declares.
    asserts.equals(env, [], target.deps.buildtime.packages)

    return unittest.end(env)

build_contrib_deps_test = unittest.make(_build_contrib_deps_test_impl)

# --- _read_contrib_deps ----------------------------------------------------

def _contrib_deps_ctx(payload):
    """A module-extension ctx + catalog label reading one `deps.json`."""
    return (
        struct(read = lambda _label: json.encode(payload)),
        struct(relative = lambda path: "//catalog/extensions%s" % path),
    )

_PLPERL_DEPS = {
    "runtime": {"debian": {"13": {"*": ["libperl5.40"]}}},
}

def _read_contrib_deps_test_impl(ctx):
    """The table is keyed by entry name and carries a `metadata.deps` block."""
    env = unittest.begin(ctx)

    ext_ctx, catalog = _contrib_deps_ctx(
        {"deps": {"plperl": _PLPERL_DEPS}, "version": 1},
    )

    asserts.equals(
        env,
        {"plperl": _PLPERL_DEPS},
        _Ext._read_contrib_deps(ext_ctx, catalog, ["hstore", "plperl"]),
    )

    return unittest.end(env)

read_contrib_deps_test = unittest.make(_read_contrib_deps_test_impl)

def _read_contrib_deps_test_ext_test_impl(ctx):
    """`key = "test_ext"` reads its own table, held to the same entry names."""
    env = unittest.begin(ctx)

    test_ext = {"requires": ["pg_plan_advice"]}
    ext_ctx, catalog = _contrib_deps_ctx({
        "deps": {"plperl": _PLPERL_DEPS},
        "test_ext": {"pg_stash_advice": test_ext},
        "version": 1,
    })
    names = ["pg_plan_advice", "pg_stash_advice", "plperl"]

    asserts.equals(
        env,
        {"pg_stash_advice": test_ext},
        _Ext._read_contrib_deps(ext_ctx, catalog, names, key = "test_ext"),
    )

    failures = []
    _Ext._read_contrib_deps(
        ext_ctx,
        catalog,
        ["plperl"],
        key = "test_ext",
        _fail = failures.append,
    )
    asserts.equals(env, 1, len(failures))

    return unittest.end(env)

read_contrib_deps_test_ext_test = unittest.make(
    _read_contrib_deps_test_ext_test_impl,
)

def _read_contrib_deps_unknown_test_impl(ctx):
    """A key naming no entry is a silent no-op otherwise: the layer ships broken."""
    env = unittest.begin(ctx)

    ext_ctx, catalog = _contrib_deps_ctx({"deps": {"plperl5": _PLPERL_DEPS}})

    failures = []
    _Ext._read_contrib_deps(
        ext_ctx,
        catalog,
        ["hstore", "plperl"],
        _fail = failures.append,
    )

    asserts.equals(env, 1, len(failures))
    asserts.true(
        env,
        "no contrib entry for" in failures[0],
        "unexpected failure message: %s" % failures,
    )

    return unittest.end(env)

read_contrib_deps_unknown_test = unittest.make(
    _read_contrib_deps_unknown_test_impl,
)

# --- _declare_build_data ---------------------------------------------------

_BUILD_DATA = {
    "env": {"LINDERA_CACHE": "."},
    "files": {
        "1.5.1/dict.tar.gz": {
            "sha256": "ed3cf9e3ec8a80647f0ec783dc09dad43b8ccad2e994f5eab6ff13a41d0916c8",
            "url": "https://lindera.dev/dict.tar.gz",
        },
    },
}

def _declare_build_data_test_impl(ctx):
    """The pinned files become one repo, and labels the build can stage."""
    env = unittest.begin(ctx)

    created, declared = [], {}

    out = _Ext._declare_build_data(
        "pg_search",
        _BUILD_DATA,
        declared,
        _build_data_repo = lambda **kwargs: created.append(kwargs),
    )

    asserts.equals(env, {
        "env": {"LINDERA_CACHE": "."},
        "files": {
            "1.5.1/dict.tar.gz": "@extdata--pg_search//:1.5.1/dict.tar.gz",
        },
    }, out)

    asserts.equals(env, 1, len(created))
    asserts.equals(env, "extdata--pg_search", created[0]["name"])
    asserts.equals(env, {
        "1.5.1/dict.tar.gz": "https://lindera.dev/dict.tar.gz",
    }, created[0]["urls"])

    return unittest.end(env)

declare_build_data_test = unittest.make(_declare_build_data_test_impl)

def _declare_build_data_none_test_impl(ctx):
    """An extension whose build downloads nothing declares no repo."""
    env = unittest.begin(ctx)

    created = []

    out = _Ext._declare_build_data(
        "pg_jsonschema",
        {},
        {},
        _build_data_repo = lambda **kwargs: created.append(kwargs),
    )

    asserts.equals(env, {}, out)
    asserts.equals(env, [], created)

    return unittest.end(env)

declare_build_data_none_test = unittest.make(
    _declare_build_data_none_test_impl,
)

def _declare_build_data_shared_test_impl(ctx):
    """Every flavor reads the same catalog, so the files are fetched once."""
    env = unittest.begin(ctx)

    created, declared = [], {}

    kwargs = dict(_build_data_repo = lambda **kw: created.append(kw))

    first = _Ext._declare_build_data("pg_search", _BUILD_DATA, declared, **kwargs)
    second = _Ext._declare_build_data("pg_search", _BUILD_DATA, declared, **kwargs)

    asserts.equals(env, 1, len(created))
    asserts.equals(env, first, second)

    return unittest.end(env)

declare_build_data_shared_test = unittest.make(
    _declare_build_data_shared_test_impl,
)

# --- _synth_ext_test_meta --------------------------------------------------

def _synth_ext_test_meta(metadata, introspects, ext_versions = ["3.7.1"]):
    """Run the helper over in-memory `{"<ext>~<ver>": introspect}` files."""
    files = {
        ":decoderbufs/introspect/%s.json" % name: json.encode(introspect)
        for name, introspect in introspects.items()
    }
    return _Ext._synth_ext_test_meta(
        struct(
            path = lambda label: struct(exists = label in files),
            read = lambda label: files[label],
            watch = lambda _label: None,
        ),
        struct(relative = lambda path: path),
        "decoderbufs",
        ext_versions,
        metadata,
        "postgres",
    )

def _synth_ext_test_meta_custom_test_impl(ctx):
    """Catalog suites pass through under their own spec, not the version's."""
    env = unittest.begin(ctx)

    custom = {">=16": {"regress": {"kind": "regress", "tests": ["load"]}}}
    metadata = {
        "compatible_with": {"postgres": {"3.7.1": ">=16, <19"}},
        "test_ext": {"smoke": {"extensions": []}, "test": custom},
    }

    # Nothing discovered, the case that used to lose the custom suite.
    test_ext, versions = _synth_ext_test_meta(metadata, {
        "decoderbufs~3.7.1": {"controls": ["decoderbufs"], "test_suites": []},
    })
    asserts.equals(env, ["3.7.1"], versions)
    asserts.equals(env, {"smoke": {"extensions": []}, "test": custom}, test_ext)

    # Discovered suites are keyed by the version's spec, beside the custom ones.
    test_ext, _ = _synth_ext_test_meta(metadata, {
        "decoderbufs~3.7.1": {"test_suites": [
            {"kind": "regress", "slug": "regress", "tests": ["found"]},
        ]},
    })
    asserts.equals(env, custom, test_ext["test"])
    asserts.equals(
        env,
        {">=16, <19": {"regress": {"kind": "regress", "tests": ["found"]}}},
        test_ext["discovered_test"],
    )

    # No introspect: the catalog block as it is.
    test_ext, versions = _synth_ext_test_meta(metadata, {})
    asserts.equals(env, [], versions)
    asserts.equals(env, metadata["test_ext"], test_ext)

    return unittest.end(env)

synth_ext_test_meta_custom_test = unittest.make(
    _synth_ext_test_meta_custom_test_impl,
)

def _synth_ext_test_meta_missing_test_impl(ctx):
    """One version's introspect asks for every other version's."""
    env = unittest.begin(ctx)

    def missing(having):
        test_ext, _ = _synth_ext_test_meta(
            {},
            {"decoderbufs~%s" % v: {"controls": ["decoderbufs"]} for v in having},
            ext_versions = ["3.6.0", "3.7.1"],
        )
        return test_ext.get("missing_introspect")

    asserts.equals(env, None, missing(["3.6.0", "3.7.1"]))
    asserts.equals(env, ["3.7.1"], missing(["3.6.0"]))
    asserts.equals(env, None, missing([]))

    return unittest.end(env)

synth_ext_test_meta_missing_test = unittest.make(
    _synth_ext_test_meta_missing_test_impl,
)

# --- _introspect_manifest --------------------------------------------------

def _introspect_manifest_test_impl(ctx):
    """A version with no file is regenerated too, unless none has one."""
    env = unittest.begin(ctx)

    def manifest(introspect_versions):
        return _Ext._introspect_manifest(
            {"tds_fdw": _ExtSchema.ExtensionEntry.new(
                ext_versions = ["2.0.5", "2.0.6"],
                is_contrib = False,
                metadata = {"compatible_with": {"postgres": {
                    "2.0.5": ">=16, <19",
                    "2.0.6": ">=19",
                }}},
                introspect_versions = introspect_versions,
            )},
            ["16.0", "18.0", "19.0"],
            "postgres",
        )

    asserts.equals(
        env,
        {"tds_fdw": {"2.0.5": "18.0", "2.0.6": "19.0"}},
        manifest(["2.0.5"]),
    )
    asserts.equals(env, {}, manifest([]))

    return unittest.end(env)

introspect_manifest_test = unittest.make(_introspect_manifest_test_impl)

# --- _check_test_specs -----------------------------------------------------

def _check_test_specs_test_impl(ctx):
    """A spec that matches no base version the extension is built for fails."""
    env = unittest.begin(ctx)

    def failures(specs, built_for):
        found = []
        _Ext._check_test_specs(
            "noset",
            {"test_ext": {"test": {spec: {} for spec in specs}}},
            "postgres",
            built_for,
            _fail = found.append,
        )
        return found

    asserts.equals(env, [], failures(["*", ">=16", ">=18"], ["16.0", "18.0"]))

    found = failures(["*", ">=19"], ["16.0", "18.0"])
    asserts.equals(env, 1, len(found))
    asserts.true(env, "noset" in found[0] and ">=19" in found[0])

    # Not built for this flavor: nothing is rendered, so nothing to check.
    asserts.equals(env, [], failures([">=19"], []))

    return unittest.end(env)

check_test_specs_test = unittest.make(_check_test_specs_test_impl)

TEST_SUITE_NAME = "ext_top"

TEST_SUITE_TESTS = dict(
    build_contrib_basic = build_contrib_basic_test,
    build_contrib_deps = build_contrib_deps_test,
    check_test_specs = check_test_specs_test,
    introspect_manifest = introspect_manifest_test,
    read_contrib_deps = read_contrib_deps_test,
    read_contrib_deps_test_ext = read_contrib_deps_test_ext_test,
    read_contrib_deps_unknown = read_contrib_deps_unknown_test,
    declare_build_data = declare_build_data_test,
    declare_build_data_none = declare_build_data_none_test,
    declare_build_data_shared = declare_build_data_shared_test,
    build_external_basic = build_external_basic_test,
    build_external_compatible_with_filters = build_external_compatible_with_filters_test,
    build_external_exec_properties = build_external_exec_properties_test,
    build_external_no_deps_gives_empty_deps = build_external_no_deps_gives_empty_deps_test,
    synth_ext_test_meta_custom = synth_ext_test_meta_custom_test,
    synth_ext_test_meta_missing = synth_ext_test_meta_missing_test,
)

test_suite = lambda: _test_suite(TEST_SUITE_NAME, TEST_SUITE_TESTS)
