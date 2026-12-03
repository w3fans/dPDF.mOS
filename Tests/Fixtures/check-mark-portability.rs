#![allow(dead_code)]

mod imaging;
mod marks;
mod storage;

use anyhow::{Context, Result, ensure};
use image::GenericImageView;
use std::{env, fs, path::Path};

fn main() -> Result<()> {
    let arguments: Vec<_> = env::args_os().skip(1).collect();
    ensure!(arguments.len() == 2, "Expected the library and original fixture paths");
    let library = Path::new(&arguments[0]);
    let fixture = fs::read(&arguments[1])?;
    let scan = marks::scan(library)?;
    ensure!(scan.warnings.is_empty(), "Upstream scan warnings: {:?}", scan.warnings);
    ensure!(scan.assets.len() == 2, "Expected the Studio asset and its replacement");
    let mut primary = None;
    for asset in scan.assets {
        let directory = library.join(&asset.id);
        let source = marks::read_image(&directory.join("original"))?;
        let cleaned = marks::read_image(&directory.join("cleaned.png"))?;
        let thumbnail = marks::read_image(&directory.join("thumbnail.png"))?;
        ensure!(cleaned.image.dimensions() == asset.pixels, "Saved pixels do not match metadata");
        ensure!(thumbnail.image.width() <= 160 && thumbnail.image.height() <= 100);
        let _ = marks::cleanup(&source.image, &asset.cleanup)?;
        if source.original == fixture {
            primary = Some((asset, source));
        }
    }

    let (asset, source) = primary.context("Studio did not retain the original fixture bytes")?;
    ensure!(asset.kind == marks::MarkKind::Stamp && asset.cleanup.crop.is_some());
    ensure!(asset.cleanup.deskew_degrees == 2.0 && asset.last_used_at.is_some());
    ensure!(asset.preferred_width_mm == 72.0 && asset.aspect_locked);
    let updated = marks::save_size(library, &asset.id, 48.0, 27.0, false)?;
    ensure!(updated.last_used_at == asset.last_used_at && updated.cleanup == asset.cleanup);
    let imported = marks::import_snapshot(
        library,
        &source,
        marks::ImportOptions {
            name: "Upstream round trip".into(),
            kind: asset.kind,
            notes: asset.notes,
            preferred_size: None,
            cleanup: asset.cleanup,
        },
    )?;
    println!("{}", serde_json::json!({"updated": updated, "imported": imported}));
    Ok(())
}
