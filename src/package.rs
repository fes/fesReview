use crate::model::{Review, Session};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    fs::{self, File},
    io::{self, Read, Seek, Write},
    path::{Path, PathBuf},
};
use uuid::Uuid;
use zip::{write::SimpleFileOptions, ZipArchive, ZipWriter};

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "Invalid or incomplete fesReview package.",
    )
}

fn assets(review: &Review) -> io::Result<BTreeSet<&str>> {
    let mut result = BTreeSet::new();
    let mut ids = BTreeSet::new();
    if review.schema_version != 1
        || review.source.sha256.len() != 64
        || !review.source.sha256.bytes().all(|c| c.is_ascii_hexdigit())
        || review.source.size_bytes == 0
    {
        return Err(invalid());
    }
    for note in &review.notes {
        if !ids.insert(note.id)
            || note.anchor.timescale <= 0
            || note.anchor.value < 0
            || !(0.0..=8_640_000.0).contains(&note.timestamp_seconds)
        {
            return Err(invalid());
        }
        for (name, dir, ext) in [
            (
                (!note.audio.is_empty()).then_some(note.audio.as_str()),
                "audio",
                "wav",
            ),
            (note.screenshot.as_deref(), "frames", "png"),
            (note.original_screenshot.as_deref(), "frames", "png"),
        ] {
            if let Some(name) = name {
                let p = Path::new(name);
                if name.contains(['\0', '\\'])
                    || p.parent() != Some(Path::new(dir))
                    || p.extension().is_none_or(|s| s != ext)
                    || name.split('/').count() != 2
                {
                    return Err(invalid());
                }
                result.insert(name);
            }
        }
    }
    Ok(result)
}

pub struct Package {
    archive: ZipArchive<File>,
    prefix: String,
    review: Review,
}

impl Package {
    pub fn read(path: &Path) -> io::Result<Self> {
        let mut archive = ZipArchive::new(File::open(path)?)?;
        if archive.len() > 20000 {
            return Err(invalid());
        }
        let mut manifests = archive
            .file_names()
            .filter_map(|p| p.strip_suffix("review.json"));
        let prefix = manifests.next().ok_or_else(invalid)?.to_owned();
        if manifests.next().is_some()
            || !(prefix.is_empty()
                || (prefix.ends_with(".fesreview/") && prefix.matches('/').count() == 1))
        {
            return Err(invalid());
        }
        drop(manifests);
        let mut data = Vec::new();
        let mut file = archive.by_name(&format!("{prefix}review.json"))?;
        if !file.is_file() || file.size() > 32_000_000 {
            return Err(invalid());
        }
        (&mut file).take(32_000_001).read_to_end(&mut data)?;
        if file.size() != data.len() as u64 {
            return Err(invalid());
        }
        drop(file);
        let review: Review = serde_json::from_slice(&data).map_err(|_| invalid())?;
        assets(&review)?;
        let ext = review
            .source
            .path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        if !matches!(ext.as_str(), "mov" | "mp4" | "m4v") {
            return Err(invalid());
        }
        Ok(Self {
            archive,
            prefix,
            review,
        })
    }

    pub fn movie(&self) -> &Path {
        Path::new(
            self.review
                .source
                .path
                .file_name()
                .expect("validated movie extension"),
        )
    }

    pub fn open(self, video: &Path, library: &Path) -> io::Result<Session> {
        // Work on an independent, persistent copy. An adjacent working review
        // and any previously received revisions must remain untouched.
        if fs::metadata(video)?.len() != self.review.source.size_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Choose the original version of this movie. Its size differs from the review.",
            ));
        }
        let mut input = self.archive.into_inner();
        input.rewind()?;
        let mut hash = Sha256::new();
        io::copy(&mut input, &mut hash)?;
        let dir = library.join(format!("{:x}", hash.finalize()));
        if dir.is_dir() {
            if dir.is_symlink() || !dir.join("review.json").is_file() {
                return Err(invalid());
            }
            return Session::open(video, dir);
        }
        let mut archive = ZipArchive::new(input)?;
        let staging = library.join(Uuid::new_v4().to_string());
        fs::create_dir_all(library)?;
        fs::create_dir(&staging)?;
        let result = (|| {
            for part in ["audio", "frames"] {
                fs::create_dir(staging.join(part))?;
            }
            let mut budget = 2_147_483_648u64
                - archive
                    .by_name(&format!("{}review.json", self.prefix))?
                    .size();
            for name in assets(&self.review)? {
                let mut file = archive.by_name(&format!("{}{name}", self.prefix))?;
                let size = file.size();
                if !file.is_file() || file.is_symlink() || size > budget.min(512_000_000) {
                    return Err(invalid());
                }
                let mut dest = File::create_new(staging.join(name))?;
                if io::copy(&mut (&mut file).take(size + 1), &mut dest)? != size {
                    return Err(invalid());
                }
                budget -= size;
            }
            serde_json::to_writer(File::create_new(staging.join("review.json"))?, &self.review)?;
            let mut session = Session::open(video, staging.clone())?;
            fs::rename(&staging, &dir)?;
            session.directory = dir;
            Ok(session)
        })();
        if result.is_err() {
            let _ = fs::remove_dir_all(&staging);
        }
        result
    }
}

pub fn export(session: &Session, path: &Path) -> io::Result<()> {
    let mut review = session.review.clone();
    review.source.path = PathBuf::from(review.source.path.file_name().ok_or_else(invalid)?);
    let prefix = format!("{}.fesreview/", review.source.path.to_string_lossy());
    let files = assets(&review)?;
    let manifest = serde_json::to_vec_pretty(&review)?;
    if files.len() >= 20_000 || manifest.len() > 32_000_000 {
        return Err(invalid());
    }
    let mut budget = 2_147_483_648u64 - manifest.len() as u64;
    let output = File::create_new(path)?;
    let result = (|| {
        let mut zip = ZipWriter::new(output);
        let options =
            SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
        zip.start_file(format!("{prefix}review.json"), options)?;
        zip.write_all(&manifest)?;
        for name in files {
            let p = session.directory.join(name);
            if p.is_symlink() || p.parent().is_none_or(Path::is_symlink) || !p.is_file() {
                return Err(invalid());
            }
            zip.start_file(format!("{prefix}{name}"), options)?;
            let mut input = File::open(p)?;
            let size = input.metadata()?.len();
            if size > budget.min(512_000_000)
                || io::copy(&mut (&mut input).take(size + 1), &mut zip)? != size
            {
                return Err(invalid());
            }
            budget -= size;
        }
        zip.finish()?.sync_all()
    })();
    if result.is_err() {
        let _ = fs::remove_file(path);
    }
    result
}
