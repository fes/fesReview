//! Run via scripts/smoke-ios.sh to exercise the desktop reader on a real iOS export.
use fesreview::model::Session;
use std::{fs, path::PathBuf};

#[test]
#[ignore = "requires an export from the simulator"]
fn desktop_reads_ios_export() {
    let root = PathBuf::from(std::env::var_os("FESREVIEW_IOS_SMOKE").unwrap());
    let folder = root.join("unpacked/variable.mov.fesreview");
    assert!(folder.join("review.json").is_file());
    assert!(
        !fs::read_dir(folder.join("audio"))
            .into_iter()
            .flatten()
            .any(|entry| entry
                .unwrap()
                .path()
                .extension()
                .is_some_and(|ext| ext == "wav")),
        "Deleted voice notes must not leak into the export"
    );
    let session = Session::open(&root.join("variable.mov"), folder).unwrap();
    assert_eq!(session.review.notes.len(), 3);
    let adjacent = Session::open(
        &root.join("variable.mov"),
        root.join("variable.mov.fesreview"),
    )
    .unwrap();
    assert_eq!(adjacent.review.notes.len(), session.review.notes.len());
    for (direct, zipped) in adjacent.review.notes.iter().zip(&session.review.notes) {
        assert_eq!(direct.id, zipped.id);
        assert_eq!(direct.transcript, zipped.transcript);
        assert_eq!(direct.markup, zipped.markup);
        for (a, b) in [
            (&direct.screenshot, &zipped.screenshot),
            (&direct.original_screenshot, &zipped.original_screenshot),
        ] {
            assert_eq!(
                a.as_ref()
                    .map(|p| fs::read(adjacent.directory.join(p)).unwrap()),
                b.as_ref()
                    .map(|p| fs::read(session.directory.join(p)).unwrap())
            );
        }
    }
    // Also read the original archive directly, then round-trip through the Mac writer.
    let original = fesreview::package::Package::read(&root.join("review.zip")).unwrap();
    let from_zip = original
        .open(&root.join("variable.mov"), &root.join("imports"))
        .unwrap();
    let exported = root.join("from-mac.fesrev");
    fesreview::package::export(&from_zip, &exported).unwrap();
    let received = fesreview::package::Package::read(&exported)
        .unwrap()
        .open(&root.join("variable.mov"), &root.join("received"))
        .unwrap();
    assert_eq!(
        serde_json::to_value(&received.review).unwrap(),
        serde_json::to_value(&session.review).unwrap()
    );
    let fresh = &session.review.notes[2];
    assert_eq!(fresh.anchor.frame_index, 3);
    assert!(fresh.audio.is_empty() && fresh.transcript.is_empty());
    assert!(fresh.markup.is_some() && fresh.screenshot.is_some());
    let note = &session.review.notes[0];
    assert_eq!(note.anchor.frame_index, 2);
    assert!((note.anchor.seconds() - 0.3).abs() < 0.001);
    assert_eq!(note.transcript, "Check the cut here.");
    let png = fs::read(session.directory.join(note.screenshot.as_ref().unwrap())).unwrap();
    let clean = fs::read(
        session
            .directory
            .join(note.original_screenshot.as_ref().unwrap()),
    )
    .unwrap();
    assert_ne!(clean, png);
    let layer = note.markup.clone().unwrap();
    assert_eq!(layer[1]["text"], "Hold on this detail");
    let roundtrip = fs::read(session.directory.join("review.json")).unwrap();
    let saved: serde_json::Value = serde_json::from_slice(&roundtrip).unwrap();
    assert_eq!(saved["notes"][0]["markup"], layer);
    assert!(saved["notes"][1].get("markup").is_none());
    assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
}
