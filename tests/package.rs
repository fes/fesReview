use fesreview::{
    model::{FrameTime, NoteState, Session},
    package::{export, Package},
};
use std::{fs, io::ErrorKind, path::Path};
use tempfile::tempdir;

fn review(root: &Path) -> Session {
    let movie = root.join("test.mov");
    fs::write(&movie, b"original").unwrap();
    let mut s = Session::open(&movie, root.join("working")).unwrap();
    s.begin_note(FrameTime {
        value: 2,
        timescale: 30,
        frame_index: 2,
    })
    .unwrap();
    let n = &mut s.review.notes[0];
    n.state = NoteState::Ready;
    n.transcript = "First".into();
    n.screenshot = Some("frames/test.png".into());
    fs::write(s.directory.join(&n.audio), b"sound").unwrap();
    fs::write(s.directory.join("frames/test.png"), b"frame").unwrap();
    s.save().unwrap();
    s
}

#[test]
fn package_roundtrip_keeps_working_edits_separate() {
    let root = tempdir().unwrap();
    let s = review(root.path());
    let path = root.path().join("revision.fesrev");
    let library = root.path().join("lib");
    export(&s, &path).unwrap();
    assert_eq!(
        export(&s, &path).unwrap_err().kind(),
        ErrorKind::AlreadyExists
    );
    let initial = fs::read(&path).unwrap();
    let wrong = root.path().join("wrong.mov");
    fs::write(&wrong, b"modified").unwrap();
    let pkg = Package::read(&path).unwrap();
    assert_eq!(pkg.movie(), Path::new("test.mov"));
    assert!(pkg.open(&wrong, &library).is_err());
    let open = || {
        Package::read(&path)
            .unwrap()
            .open(&s.review.source.path, &library)
            .unwrap()
    };
    let mut imported = open();
    let n = &mut imported.review.notes[0];
    assert_eq!(n.transcript, "First");
    assert_eq!(
        fs::read(imported.directory.join(&n.audio)).unwrap(),
        b"sound"
    );
    assert_eq!(
        fs::read(imported.directory.join("frames/test.png")).unwrap(),
        b"frame"
    );
    n.transcript = "Edited".into();
    imported.save().unwrap();
    drop(imported);
    assert_eq!(open().review.notes[0].transcript, "Edited");
    assert_eq!(s.review.notes[0].transcript, "First");
    assert_eq!(fs::read(&path).unwrap(), initial);
}

#[test]
fn reject_unsafe_or_missing_attachments_without_partial_export() {
    let root = tempdir().unwrap();
    let mut s = review(root.path());
    let path = root.path().join("bad.fesrev");
    for invalid in ["frames/../test.png", "frames/missing.png", "../escape.png"] {
        s.review.notes[0].screenshot = Some(invalid.into());
        assert!(export(&s, &path).is_err());
        assert!(!path.exists());
    }
    let mut writer = zip::ZipWriter::new(fs::File::create(&path).unwrap());
    writer
        .start_file("review.json", zip::write::SimpleFileOptions::default())
        .unwrap();
    serde_json::to_writer(&mut writer, &s.review).unwrap();
    writer.finish().unwrap();
    assert!(Package::read(&path).is_err());
    assert!(!root.path().join("escape.png").exists());
}
