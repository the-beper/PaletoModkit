//! Previews of clip dictionaries (.ycd, a read-only summary), collision (.ybn) and
//! navmeshes (.ynv, both in the 3D view), the Face menu of cube maps, text in UTF-16
//! and Windows-1252 (read-only), and the line numbers beside a text, wrapped or not.

use std::time::Duration;

use eframe::egui;
use egui::accesskit::Role;
use egui_kittest::Harness;
use egui_kittest::kittest::{By, NodeT, Queryable};
use paleto_core::ArchivePath;
use paleto_modkit::App;
use paleto_rpf::ArchiveEditor;

const SYS: u64 = 0x5000_0000;

fn settle(harness: &mut Harness<'_, App>) {
    for _ in 0..300 {
        harness.step();
        if harness.state().idle() {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    harness.run_steps(3);
}

/// A game folder whose update.rpf holds `files` in data/.
fn game_with(files: &[(&str, Vec<u8>)]) -> (tempfile::TempDir, std::path::PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("game");
    std::fs::create_dir_all(root.join("update")).unwrap();
    std::fs::write(root.join("GTA5.exe"), b"").unwrap();
    let mut ed = ArchiveEditor::new("update.rpf");
    for (name, data) in files {
        ed.add_file(&format!("data/{name}"), data.clone()).unwrap();
    }
    ed.save(&root.join("update/update.rpf")).unwrap();
    (dir, root)
}

fn open(root: &std::path::Path, file: &str) -> Harness<'static, App> {
    let mut harness = Harness::builder().with_size([1200.0, 700.0]).build_eframe(|cc| App::new(cc));
    let ctx = harness.ctx.clone();
    harness.state_mut().select_game_folder(root, &ctx);
    settle(&mut harness);
    harness.state_mut().open(ArchivePath::new(root.join("update/update.rpf")).join("data"));
    settle(&mut harness);
    harness.state_mut().preview(file, &ctx);
    settle(&mut harness);
    harness
}

/// A resource of `system` (at most 0xFFFF bytes, its size given by `pages`),
/// stored in one uncompressed deflate block.
fn rsc(version: u32, pages: u32, system: &[u8]) -> Vec<u8> {
    let mut data = Vec::new();
    for w in [0x3743_5352, version, ((version >> 4) << 28) | pages, (version & 0xF) << 28] {
        data.extend(u32::to_le_bytes(w));
    }
    let len = u16::try_from(system.len()).unwrap();
    data.push(0x01); // a final, stored deflate block
    data.extend(len.to_le_bytes());
    data.extend((!len).to_le_bytes());
    data.extend(system);
    data
}

fn floats(values: &[f32]) -> Vec<u8> {
    values.iter().flat_map(|v| v.to_le_bytes()).collect()
}

/// Two clips (one animation, one group) sharing one animation, as in the formats tests.
fn clip_dictionary() -> Vec<u8> {
    let mut system = vec![0u8; 0x400];
    let mut put = |at: usize, bytes: &[u8]| system[at..at + bytes.len()].copy_from_slice(bytes);
    let ptr = |at: u64| (SYS + at).to_le_bytes();
    put(0x18, &ptr(0x100));
    put(0x28, &ptr(0x140));
    put(0x30, &[2, 0, 2, 0]);
    put(0x100 + 0x18, &ptr(0x160));
    put(0x100 + 0x20, &[2, 0, 1, 0]);
    put(0x160, &ptr(0x1A0));
    put(0x1A0, &0x1234u32.to_le_bytes());
    put(0x1A8, &ptr(0x200));
    put(0x140, &ptr(0x1C0));
    put(0x148, &ptr(0x1E0));
    put(0x1C0, &0xAAAAu32.to_le_bytes());
    put(0x1C8, &ptr(0x260));
    put(0x1E0, &0xBBBBu32.to_le_bytes());
    put(0x1E8, &ptr(0x300));
    put(0x214, &31u16.to_le_bytes());
    put(0x216, &32u16.to_le_bytes());
    put(0x218, &1.0f32.to_le_bytes());
    put(0x248, &1u16.to_le_bytes());
    put(0x250, &ptr(0x2E0));
    put(0x258, &3u16.to_le_bytes());
    put(0x2E0, &[0, 0, 0, 0, 0, 0, 1, 1, 7, 0, 1, 1]);
    put(0x260 + 0x10, &1u32.to_le_bytes());
    put(0x260 + 0x18, &ptr(0x3C0));
    put(0x260 + 0x50, &ptr(0x200));
    put(0x260 + 0x5C, &0.5f32.to_le_bytes());
    put(0x260 + 0x60, &2.0f32.to_le_bytes());
    put(0x3C0, b"pack:/a.clip\0");
    put(0x300 + 0x10, &2u32.to_le_bytes());
    put(0x300 + 0x50, &ptr(0x380));
    put(0x300 + 0x58, &[1, 0, 1, 0]);
    put(0x380, &0.25f32.to_le_bytes());
    put(0x384, &1.0f32.to_le_bytes());
    put(0x388, &1.0f32.to_le_bytes());
    put(0x390, &ptr(0x200));
    rsc(46, 1 << 26, &system)
}

/// A composite of a box moved 10 along X and a one-triangle geometry: 13 triangles.
fn collision() -> Vec<u8> {
    let mut system = vec![0u8; 0x400];
    let mut put = |at: usize, bytes: &[u8]| system[at..at + bytes.len()].copy_from_slice(bytes);
    put(0x10, &[10]);
    put(0x70, &(SYS + 0x220).to_le_bytes());
    put(0x78, &(SYS + 0x240).to_le_bytes());
    put(0xA0, &2u16.to_le_bytes());
    put(0x220, &(SYS + 0xC0).to_le_bytes());
    put(0x228, &(SYS + 0x140).to_le_bytes());
    put(0x240, &floats(&[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 10.0, 0.0, 0.0, 1.0]));
    put(0x280, &floats(&[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0]));
    put(0xC0 + 0x10, &[3]);
    put(0xC0 + 0x20, &floats(&[1.0, 2.0, 3.0]));
    put(0xC0 + 0x30, &floats(&[-1.0, -2.0, -3.0]));
    put(0x140 + 0x10, &[4]);
    put(0x140 + 0x88, &(SYS + 0x2E0).to_le_bytes());
    put(0x140 + 0x90, &floats(&[1.0, 1.0, 1.0]));
    put(0x140 + 0xB0, &(SYS + 0x2C0).to_le_bytes());
    put(0x140 + 0xD0, &3u32.to_le_bytes());
    put(0x140 + 0xD4, &1u32.to_le_bytes());
    let shorts: Vec<u8> = [0i16, 0, 0, 4, 0, 0, 0, 4, 0].iter().flat_map(|v| v.to_le_bytes()).collect();
    put(0x2C0, &shorts);
    put(0x2E4, &[0, 0, 1, 0, 2, 0]);
    rsc(43, (1 << 27) | 1, &system)
}

/// A quad and a triangle sharing an edge: 5 vertices, 3 triangles.
fn navmesh() -> Vec<u8> {
    let mut system = vec![0u8; 0x1000];
    let mut put = |at: usize, bytes: &[u8]| system[at..at + bytes.len()].copy_from_slice(bytes);
    put(0x70, &(SYS + 0x200).to_le_bytes());
    put(0x80, &(SYS + 0x280).to_le_bytes());
    put(0x118, &(SYS + 0x300).to_le_bytes());
    put(0x120, &(SYS + 0x380).to_le_bytes());
    put(0x380, &floats(&[100.0, 200.0, 10.0, 0.0, 250.0, 350.0, 30.0]));
    // Lists of one part each: vertices at 0x400, indices at 0x480, polygons at 0x500.
    for (at, total, data) in [(0x200, 5u32, 0x400u64), (0x280, 7, 0x480), (0x300, 2, 0x500)] {
        put(at + 8, &total.to_le_bytes());
        put(at + 0x10, &(SYS + at as u64 + 0x40).to_le_bytes());
        put(at + 0x20, &1u32.to_le_bytes());
        put(at + 0x40, &(SYS + data).to_le_bytes());
        put(at + 0x48, &total.to_le_bytes());
    }
    let max = u16::MAX;
    for (k, v) in [[0, 0, 0], [max, 0, 0], [max, max, max], [0, max, max], [max, max / 2, max]].iter().enumerate() {
        for (i, c) in v.iter().enumerate() {
            put(0x400 + k * 6 + i * 2, &c.to_le_bytes());
        }
    }
    for (k, i) in [0u16, 1, 2, 3, 1, 4, 2].into_iter().enumerate() {
        put(0x480 + k * 2, &i.to_le_bytes());
    }
    put(0x502, &(4u16 << 5).to_le_bytes());
    put(0x530 + 2, &(3u16 << 5).to_le_bytes());
    put(0x530 + 4, &4u16.to_le_bytes());
    rsc(2, 1 << 24, &system)
}

#[test]
fn text_in_utf16_or_windows_1252_is_shown_and_never_saved() {
    let utf16: Vec<u8> = [0xFF, 0xFE].into_iter().chain("[Menu]\r\nTitle=Trainer Ü\r\n".encode_utf16().flat_map(u16::to_le_bytes)).collect();
    let (_dir, root) = game_with(&[("menu.ini", utf16), ("es.ini", b"[Opciones]\r\nIdioma=Espa\xF1ol\r\n".to_vec())]);
    for (file, text, encoding) in [("menu.ini", "[Menu]\r\nTitle=Trainer Ü\r\n", "UTF-16"), ("es.ini", "[Opciones]\r\nIdioma=Español\r\n", "Windows-1252")] {
        let mut harness = open(&root, file);
        assert_eq!(harness.state().preview_text(), Some(text), "{file}");
        let info = harness.state().preview_info().unwrap_or_default().to_string();
        assert!(info.contains("read-only") && info.contains(encoding) && !info.contains("hex"), "{file}: {info:?}");
        assert!(harness.query_by_label_contains("💾").is_none(), "{file} offers Save");
        assert!(harness.get_by_role(Role::MultilineTextInput).accesskit_node().is_read_only(), "{file} can be typed into");
        // Changed behind the editor's back, it is still not saved: a save would write it back in another encoding.
        let ctx = harness.ctx.clone();
        harness.state_mut().edit_preview("[changed]");
        harness.state_mut().save_preview(&ctx);
        settle(&mut harness);
        assert!(harness.state().status_error().is_some_and(|e| e.contains("not saved")), "{file}: {:?}", harness.state().status_error());
        assert!(!root.join("mods/update/update.rpf").exists(), "{file} made a mods copy");
    }
}

/// Every text and rectangle painted, in paint order.
fn painted(harness: &Harness<'_, App>) -> Vec<egui::Shape> {
    fn flatten(shape: &egui::Shape, out: &mut Vec<egui::Shape>) {
        match shape {
            egui::Shape::Vec(shapes) => shapes.iter().for_each(|shape| flatten(shape, out)),
            egui::Shape::Text(_) | egui::Shape::Rect(_) => out.push(shape.clone()),
            _ => {}
        }
    }
    let mut out = Vec::new();
    harness.output().shapes.iter().for_each(|clipped| flatten(&clipped.shape, &mut out));
    out
}

/// The line numbers painted in `editor`, top to bottom, with where each one is.
fn line_numbers(shapes: &[egui::Shape], editor: egui::Rect) -> Vec<(String, egui::Pos2)> {
    let mut out: Vec<(String, egui::Pos2)> = shapes.iter().filter_map(|s| match s {
        egui::Shape::Text(t) if t.galley.text().parse::<usize>().is_ok() && editor.contains(t.pos) => Some((t.galley.text().to_string(), t.pos)),
        _ => None,
    }).collect();
    out.sort_by(|a, b| a.1.y.total_cmp(&b.1.y));
    out
}

/// Where the editor's text is in the paint order, and how it is laid out.
fn editor_text(shapes: &[egui::Shape], text: &str) -> (usize, std::sync::Arc<egui::Galley>) {
    shapes.iter().enumerate().find_map(|(i, s)| match s {
        egui::Shape::Text(t) if t.galley.text() == text => Some((i, t.galley.clone())),
        _ => None,
    }).expect("the editor's text is painted")
}

/// The narrow rectangles in the editor's background colour painted over its text, within its height: what hides the text that scrolls under the line numbers.
fn covers(harness: &Harness<'_, App>, editor: egui::Rect, text: &str) -> Vec<egui::Rect> {
    let shapes = painted(harness);
    let (text_at, _) = editor_text(&shapes, text);
    let fill = harness.ctx.global_style().visuals.text_edit_bg_color();
    shapes[text_at..].iter().filter_map(|s| match s {
        egui::Shape::Rect(r) if r.fill == fill && r.rect.width() < 100.0 && r.rect.y_range().intersects(editor.y_range()) => Some(r.rect),
        _ => None,
    }).collect()
}

/// A text whose second line is long, and indented with no space after the indent: wrapped at a word boundary, it would break right after its tabs.
const LONG: &str = "[a]\n\t\tPath=folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\folder\\end\nLast=1";

#[test]
fn each_line_is_one_row_beside_its_number_which_stays_when_the_text_scrolls_sideways() {
    let (_dir, root) = game_with(&[("long.ini", LONG.as_bytes().to_vec())]);
    let mut harness = open(&root, "long.ini");
    let editor = harness.get_by_role(Role::MultilineTextInput).rect();
    let numbers = line_numbers(&painted(&harness), editor);
    let texts: Vec<&str> = numbers.iter().map(|(t, _)| t.as_str()).collect();
    assert_eq!(texts, ["1", "2", "3"], "{numbers:?}");
    let (first, second) = (numbers[1].1.y - numbers[0].1.y, numbers[2].1.y - numbers[1].1.y);
    assert!((first - second).abs() < 0.5, "the long line wraps: rows {first} and {second} apart, {numbers:?}");
    assert!(covers(&harness, editor, LONG).is_empty(), "the text is not scrolled, yet something covers it");

    // Finding the end of the long line scrolls the text sideways, under the numbers.
    harness.key_press_modifiers(egui::Modifiers::COMMAND, egui::Key::F);
    settle(&mut harness);
    harness.event(egui::Event::Text("end".into()));
    settle(&mut harness);
    let scrolled = harness.get_by_role(Role::MultilineTextInput).rect();
    assert!(scrolled.left() < editor.left() - 100.0, "the text did not scroll sideways: {editor:?} then {scrolled:?}");
    let after = line_numbers(&painted(&harness), scrolled);
    assert_eq!(after.len(), numbers.len(), "{after:?}");
    // The search bar above moves them down a row, not sideways.
    for ((line, at), (_, was)) in after.iter().zip(&numbers) {
        assert!((at.x - was.x).abs() < 0.01, "line {line} moved sideways from {was:?} to {at:?}");
    }
    let covers = covers(&harness, scrolled, LONG);
    assert!(covers.iter().any(|c| c.x_range().contains(after[0].1.x)), "nothing hides the text under the numbers: {covers:?}");
}

#[test]
fn the_caret_does_not_hide_under_the_line_numbers() {
    let (_dir, root) = game_with(&[("long.ini", LONG.as_bytes().to_vec())]);
    let mut harness = open(&root, "long.ini");
    let editor = harness.get_by_role(Role::MultilineTextInput).rect();
    let numbers = line_numbers(&painted(&harness), editor);
    // Into the long line, to its end (the text scrolls sideways), then back to its start.
    let at = egui::pos2(editor.left() + 200.0, numbers[1].1.y + 5.0);
    harness.drag_at(at);
    harness.drop_at(at);
    settle(&mut harness);
    harness.key_press(egui::Key::End);
    settle(&mut harness);
    let end = harness.get_by_role(Role::MultilineTextInput).rect();
    assert!(end.left() < editor.left() - 100.0, "End did not scroll to the end of the line: {editor:?} then {end:?}");
    harness.key_press(egui::Key::Home);
    settle(&mut harness);
    // The start of the line is right of the numbers only with the text scrolled all the way back.
    let home = harness.get_by_role(Role::MultilineTextInput).rect();
    assert!((home.left() - editor.left()).abs() < 0.5, "after Home the caret is under the numbers: the text starts at {home:?}, unscrolled at {editor:?}");
}

#[test]
fn the_pointer_and_the_wheel_leave_the_view_where_they_put_it() {
    let (_dir, root) = game_with(&[("long.ini", LONG.as_bytes().to_vec())]);
    let mut harness = open(&root, "long.ini");
    let editor = harness.get_by_role(Role::MultilineTextInput).rect();
    let numbers = line_numbers(&painted(&harness), editor);
    let at = egui::pos2(editor.left() + 200.0, numbers[1].1.y + 5.0);
    let click = |harness: &mut Harness<'_, App>| {
        harness.drag_at(at);
        harness.drop_at(at);
    };
    click(&mut harness);
    settle(&mut harness);
    // A triple click selects the long line, which ends far right of the view: the view stays.
    for _ in 0..3 {
        click(&mut harness);
        harness.step();
    }
    settle(&mut harness);
    let selected = harness.get_by_role(Role::MultilineTextInput).rect();
    assert!((selected.left() - editor.left()).abs() < 0.5, "a triple click scrolled the view: {editor:?} then {selected:?}");
    // A drag held past the right edge of the view selects up to there, and no further each frame.
    let view = harness.ctx.content_rect();
    harness.drag_at(at);
    harness.step();
    harness.hover_at(egui::pos2(view.right() - 2.0, at.y));
    harness.run_steps(20);
    harness.drop_at(egui::pos2(view.right() - 2.0, at.y));
    settle(&mut harness);
    let dragged = harness.get_by_role(Role::MultilineTextInput).rect();
    assert!((dragged.left() - editor.left()).abs() < 0.5, "a drag to the edge kept scrolling the view: {editor:?} then {dragged:?}");
    // The wheel scrolls sideways with the editor focused, and the caret does not pull the view back.
    harness.hover_at(at);
    harness.event(egui::Event::MouseWheel { unit: egui::MouseWheelUnit::Point, delta: egui::vec2(-300.0, 0.0), phase: egui::TouchPhase::Move, source: egui::MouseWheelSource::Unknown, modifiers: egui::Modifiers::NONE });
    settle(&mut harness);
    let wheeled = harness.get_by_role(Role::MultilineTextInput).rect();
    assert!(wheeled.left() < editor.left() - 100.0, "the wheel did not scroll sideways: {editor:?} then {wheeled:?}");
    harness.run_steps(10);
    let later = harness.get_by_role(Role::MultilineTextInput).rect();
    assert!((later.left() - wheeled.left()).abs() < 0.5, "the view moved back after the wheel: {wheeled:?} then {later:?}");
}

#[test]
fn typing_before_a_match_while_searching_shifts_it() {
    let (_dir, root) = game_with(&[("a.ini", b"ab\n".to_vec())]);
    let mut harness = open(&root, "a.ini");
    harness.key_press_modifiers(egui::Modifiers::COMMAND, egui::Key::F);
    settle(&mut harness);
    harness.event(egui::Event::Text("b".into()));
    settle(&mut harness);
    harness.get_by_label("1 of 1");
    // Into the editor, at the start of the text; then a letter of two bytes before the match. egui lays the edited text out in the same frame, before the search finds the match again.
    let editor = harness.get_by_role(Role::MultilineTextInput).rect();
    let at = egui::pos2(editor.right() - 20.0, editor.top() + 10.0);
    harness.drag_at(at);
    harness.drop_at(at);
    settle(&mut harness);
    harness.key_press_modifiers(egui::Modifiers::COMMAND, egui::Key::Home);
    settle(&mut harness);
    harness.event(egui::Event::Text("é".into()));
    settle(&mut harness);
    assert_eq!(harness.state().preview_text(), Some("éab\n"));
    harness.get_by_label("1 of 1");
}

#[test]
fn wrap_breaks_long_lines_where_the_row_is_full_and_keeps_one_number_each() {
    let (_dir, root) = game_with(&[("long.ini", LONG.as_bytes().to_vec())]);
    let mut harness = open(&root, "long.ini");
    assert!(!harness.state().settings().wrap_text, "wrapping is on by default");
    harness.get_by_label_contains("↩").click();
    settle(&mut harness);
    assert!(harness.state().settings().wrap_text, "the Wrap button did not turn wrapping on");
    let editor = harness.get_by_role(Role::MultilineTextInput).rect();
    let shapes = painted(&harness);
    let numbers = line_numbers(&shapes, editor);
    let texts: Vec<&str> = numbers.iter().map(|(t, _)| t.as_str()).collect();
    assert_eq!(texts, ["1", "2", "3"], "{numbers:?}");
    let row = numbers[1].1.y - numbers[0].1.y;
    assert!(numbers[2].1.y - numbers[1].1.y > 1.5 * row, "line 2 does not wrap: {numbers:?}");
    // The first row of line 2 holds its text, not its indent alone.
    let (_, galley) = editor_text(&shapes, LONG);
    assert!(galley.rows[1].text().trim().len() > 10, "line 2 broke after its indent: {:?}", galley.rows[1].text());
    harness.get_by_label_contains("↩").click();
    settle(&mut harness);
    assert!(!harness.state().settings().wrap_text, "the Wrap button did not turn wrapping off");
}

#[test]
fn clip_dictionary_is_a_read_only_summary() {
    let (_dir, root) = game_with(&[("moves.ycd", clip_dictionary())]);
    let mut harness = open(&root, "moves.ycd");
    let text = harness.state().preview_text().unwrap().to_string();
    assert!(text.starts_with("2 clips, 1 animation\n"), "{text}");
    assert!(text.contains("clip 0x0000AAAA (pack:/a.clip): animation clip"), "{text}");
    assert!(harness.state().preview_info().is_some_and(|i| i.contains("read-only")), "{:?}", harness.state().preview_info());

    // No Save button, and the text cannot be typed into.
    assert!(harness.query_by_label_contains("💾").is_none());
    {
        let editor = harness.get_by_role(Role::MultilineTextInput);
        assert!(editor.accesskit_node().is_read_only());
        editor.click();
    }
    harness.run_steps(2);
    harness.event(egui::Event::Text("typed".into()));
    harness.run_steps(2);
    assert_eq!(harness.state().preview_text(), Some(text.as_str()));

    // Even changed behind the editor's back, a summary is never saved.
    let ctx = harness.ctx.clone();
    harness.state_mut().edit_preview("something else");
    harness.state_mut().save_preview(&ctx);
    settle(&mut harness);
    assert!(harness.state().status_error().is_some_and(|e| e.contains("not saved")), "{:?}", harness.state().status_error());
    assert!(!root.join("mods/update/update.rpf").exists());
}

#[test]
fn collision_and_navmeshes_show_in_the_3d_view() {
    for (file, data, summary) in [("probe.ybn", collision(), "39 vertices · 13 triangles"), ("probe.ynv", navmesh(), "5 vertices · 3 triangles")] {
        let (_dir, root) = game_with(&[(file, data)]);
        let harness = open(&root, file);
        assert!(!harness.state().status_error().is_some_and(|e| !e.starts_with("keys:")), "{file}: {:?}", harness.state().status_error());
        harness.get_by_label_contains(summary);
        assert!(harness.state().preview_info().is_some_and(|i| i.contains("triangles")), "{file}: {:?}", harness.state().preview_info());
        // Collision exports as CodeWalker XML; navmeshes do not.
        assert_eq!(harness.query_by_label_contains("Export as XML").is_some(), file.ends_with(".ybn"), "{file}");
    }
}

/// A DDS cube map of 4x4 A8R8G8B8 faces, one level, face `i` filled with the grey `10 * (i + 1)`.
fn cube_dds() -> Vec<u8> {
    let mut dds = vec![0u8; 128];
    let mut put = |at: usize, v: u32| dds[at..at + 4].copy_from_slice(&v.to_le_bytes());
    for (at, v) in [(0, u32::from_le_bytes(*b"DDS ")), (4, 124), (8, 0x1007), (12, 4), (16, 4), (76, 32), (80, 0x41), (88, 32), (92, 0xFF_0000), (96, 0xFF00), (100, 0xFF), (104, 0xFF00_0000), (108, 0x1008), (112, 0x200 | 0xFC00)] {
        put(at, v);
    }
    for face in 0..6u8 {
        dds.extend(std::iter::repeat_n([10 * (face + 1); 4], 16).flatten());
    }
    dds
}

/// The face the Face menu shows, if there is one.
fn face(harness: &Harness<'_, App>) -> Option<String> {
    harness.query_all_by_role(Role::ComboBox).find_map(|n| n.accesskit_node().value().filter(|v| v.starts_with("Face")))
}

#[test]
fn cube_maps_have_a_face_menu() {
    // red_probe becomes a cube map; blue_probe stays flat.
    let ytd = paleto_formats::replace_textures(include_bytes!("data/probe.ytd"), &[("red_probe", &cube_dds())]).unwrap();
    let (_dir, root) = game_with(&[("sky.ytd", ytd)]);
    let mut harness = open(&root, "sky.ytd");
    assert_eq!(harness.state().preview_textures(), Some((vec!["red_probe".to_string(), "blue_probe".to_string()], 0)));
    assert_eq!(face(&harness).as_deref(), Some("Face +X"));

    harness.query(By::new().role(Role::ComboBox).value("Face +X")).unwrap().click();
    harness.run_steps(3);
    harness.get_by_label("Face −Y").click();
    harness.run_steps(3);
    assert_eq!(face(&harness).as_deref(), Some("Face −Y"));
    assert!(!harness.state().status_error().is_some_and(|e| !e.starts_with("keys:")), "{:?}", harness.state().status_error());

    // A flat texture has no Face menu; back on the cube map, it starts at the first face.
    harness.get_by_label_contains("blue_probe").click();
    harness.run_steps(3);
    assert_eq!(face(&harness), None);
    harness.get_by_label_contains("red_probe").click();
    harness.run_steps(3);
    assert_eq!(face(&harness).as_deref(), Some("Face +X"));
}
