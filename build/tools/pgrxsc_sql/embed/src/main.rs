//! Write the `pgrx_embed` program that emits a pgrx 0.12 to 0.17 extension's
//! SQL.
//!
//! pgrx 0.12 to 0.17 keep no SQL entity graph in the cdylib as data: each entity
//! is a `#[no_mangle] extern "Rust" fn __pgrx_internals_*()` returning it, and
//! `cargo pgrx schema` collects them by compiling the crate's own
//! `pgrx_embed_<crate>` binary with `--cfg pgrx_embed`, which includes the
//! source named by `PGRX_EMBED`, and running it. This writes that source the
//! way cargo-pgrx does (`compute_codegen` in its `command/schema.rs`, the same
//! from 0.12.0 to 0.17.0): one call per `__pgrx_internals_*` symbol the library
//! exports, then `PgrxSql::build` and the SQL on stdout. The binary reads
//! `<ext.control>` when it runs, with `@CARGO_VERSION@` taken from
//! `CARGO_PKG_VERSION`.
//!
//! The extern blocks are `unsafe extern`, as cargo-pgrx 0.17 writes them: an
//! edition 2024 crate rejects a plain one, and every edition takes this one
//! from Rust 1.82 on.
//!
//!     pgrxsc-sql <lib.so> <ext.control> <lib_name> <versioned_so>
//!
//! `versioned_so` is `true` when the control file names no `module_pathname`,
//! which is what cargo-pgrx passes to `PgrxSql::build` as well.

use std::collections::BTreeSet;

use eyre::{eyre, Result};
use object::Object;

const USAGE: &str = "usage: pgrxsc-sql <lib.so> <ext.control> <lib_name> <versioned_so>";

const PREFIX: &str = "__pgrx_internals";

fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [so_path, control_path, lib_name, versioned_so] = args.as_slice() else {
        return Err(eyre!(USAGE));
    };
    let versioned_so: bool = versioned_so.parse().map_err(|_| eyre!(USAGE))?;

    let data = std::fs::read(so_path)?;
    let file = object::File::parse(&*data)?;

    // Sorted and deduplicated, so the program, and so the SQL, does not depend
    // on the order the linker laid the symbols out in.
    let symbols: BTreeSet<String> = file
        .exports()?
        .iter()
        .filter_map(|export| std::str::from_utf8(export.name()).ok())
        .filter(|name| name.starts_with(PREFIX))
        .map(str::to_owned)
        .collect();

    if symbols.is_empty() {
        return Err(eyre!("no {PREFIX}* symbols exported by {so_path}"));
    }

    eprintln!("found {} {PREFIX}* symbols in {so_path}", symbols.len());

    // `{:?}` quotes and escapes a string as a Rust literal.
    println!("fn main() {{");
    println!("    {lib_name}::__pgrx_marker();");
    println!("    let mut entities = Vec::new();");
    println!(
        "    let control_file = ::pgrx::pgrx_sql_entity_graph::ControlFile::try_from(\
         std::path::PathBuf::from({control_path:?})).expect(\".control file should properly formatted\");"
    );
    println!(
        "    entities.push(::pgrx::pgrx_sql_entity_graph::SqlGraphEntity::ExtensionRoot(control_file));"
    );

    for symbol in &symbols {
        println!(
            "    unsafe extern \"Rust\" {{ fn {symbol}() -> ::pgrx::pgrx_sql_entity_graph::SqlGraphEntity; }}"
        );
        println!("    entities.push(unsafe {{ {symbol}() }});");
    }

    println!(
        "    let pgrx_sql = ::pgrx::pgrx_sql_entity_graph::PgrxSql::build(\
         entities.into_iter(), {lib_name:?}.to_string(), {versioned_so}).expect(\"SQL generation error\");"
    );
    println!("    pgrx_sql.write(&mut std::io::stdout()).expect(\"Could not write SQL to stdout\");");
    println!("}}");

    Ok(())
}
