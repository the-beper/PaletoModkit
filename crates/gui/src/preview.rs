//! The preview panel: reading and parsing the previewed file, its views (text, textures,
//! model, audio, hex), and the panel's UI.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use eframe::egui::{self, RichText};
use paleto_core::shared_textures::SharedTextures;
use paleto_core::ArchivePath;
use paleto_formats::{MetaFile, TextureDictionary};
use paleto_rpf::Keys;

use crate::actions::Action;
use crate::app::{App, Info, Location, MAX_TEXT, Status};
use crate::menus::add_info;
use crate::audio::{AudioRequest, AudioView};
use crate::export::is_ytd;
use crate::find::{Codec, Find};
use crate::hex_view::{self, HexView};
use crate::highlight::{self, Syntax};
use crate::model::ModelView;
use crate::settings::Settings;
use crate::theme;
use crate::task::Cancel;
use crate::textures::{Request, TextureEdit, TextureView};

pub(crate) enum PreviewSource {
    Disk(PathBuf),
    Archive(ArchivePath),
}

pub(crate) struct Preview {
    pub(crate) source: PreviewSource,
    pub(crate) name: String,
    syntax: Syntax,
    info: String,
    /// Text content (edited in place) and the saved version.
    pub(crate) text: Option<(String, String)>,
    /// How the text is turned back into the file.
    pub(crate) codec: Codec,
    pub(crate) textures: Option<TextureView>,
    model: Option<ModelView>,
    /// What exporting the model needs, for models that can be exported.
    pub(crate) model_source: Option<Arc<ModelSource>>,
    pub(crate) audio: Option<AudioView>,
    /// Files with no other preview: their bytes.
    hex: Option<HexView>,
    /// The search bar of a text preview, while it is open.
    pub(crate) find: Option<Find>,
}

/// A previewed model's file and the texture dictionaries found for it, kept for exporting it.
pub(crate) struct ModelSource {
    pub(crate) data: Vec<u8>,
    pub(crate) dictionaries: Vec<TextureDictionary>,
    /// The file name of each of `dictionaries`, in the same order.
    pub(crate) names: Vec<String>,
}

/// What loading a preview needs, taken from the app when it is asked for:
/// the load runs on another thread.
pub(crate) struct PreviewRequest {
    pub(crate) name: String,
    pub(crate) location: Location,
    /// The names in the folder, where a model's textures are looked for.
    pub(crate) rows: Vec<String>,
    pub(crate) keys: Option<Arc<Keys>>,
    pub(crate) shared: Arc<SharedTextures>,
    /// The texture or sound to select once loaded (a reload after an edit).
    pub(crate) select: Option<String>,
    pub(crate) delay: std::time::Duration,
}

/// A preview read and parsed; its views are made on the UI thread.
pub(crate) struct Loaded {
    source: PreviewSource,
    name: String,
    info: String,
    content: Content,
    error: Option<String>,
    select: Option<String>,
}

enum Content {
    Text { text: String, codec: Codec, syntax: Syntax },
    Textures(TextureDictionary),
    Model(Vec<paleto_formats::drawable::Drawable>, Option<Arc<ModelSource>>),
    Audio(Vec<paleto_formats::awc::Sound>),
    /// The bytes, and the whole size when only the start was read.
    Hex(Vec<u8>, Option<u64>),
    Nothing,
}

impl App {
    pub fn preview(&mut self, name: &str, ctx: &egui::Context) {
        self.apply(Action::Preview(name.to_string()), ctx);
    }

    /// Opens what the user asked for on the command line: a package shows
    /// the installer, an archive or folder is browsed, other files are selected
    /// in their folder.
    /// Takes the requests of later launches (files to open, raising the window).
    #[cfg(target_os = "linux")]
    pub fn set_instance(&mut self, instance: crate::single_instance::Instance, ctx: &egui::Context) {
        instance.attach(ctx);
        self.instance = Some(instance);
    }

    /// Opens what later launches handed over, and brings the window forward.
    #[cfg(target_os = "linux")]
    pub(crate) fn take_requests(&mut self, ctx: &egui::Context) {
        while let Some(request) = self.instance.as_ref().and_then(|i| i.poll()) {
            for file in &request.files {
                self.open_path(file, ctx);
            }
            let raised = match (&self.activator, &request.token) {
                (Some(activator), Some(token)) => activator.activate(token).is_some(),
                _ => false,
            };
            if !raised {
                ctx.send_viewport_cmd(egui::ViewportCommand::Focus);
                ctx.send_viewport_cmd(egui::ViewportCommand::RequestUserAttention(egui::UserAttentionType::Informational));
            }
        }
    }

    pub fn open_path(&mut self, path: &Path, ctx: &egui::Context) {
        // Links kept: a game folder linking to other drives stays one folder.
        let path = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
        let ext = path.extension().map(|e| e.to_string_lossy().to_ascii_lowercase()).unwrap_or_default();
        if path.is_dir() {
            self.go(Location::Folder(path));
        } else if ext == "oiv" || ext == "oivs" {
            self.open_package(&path, ctx);
        } else if ext == "rpf" {
            self.open(ArchivePath::new(path));
        } else {
            self.apply(Action::Reveal(path), ctx);
        }
    }

    /// Replaces the text in the preview editor, as if typed.
    pub fn edit_preview(&mut self, text: &str) {
        if let Some((current, _)) = self.preview.as_mut().and_then(|p| p.text.as_mut()) {
            *current = text.to_string();
        }
    }

    /// Closes the preview panel.
    pub fn close_preview(&mut self, ctx: &egui::Context) {
        self.apply(Action::ClosePreview, ctx);
    }

    pub fn preview_text(&self) -> Option<&str> {
        self.preview.as_ref()?.text.as_ref().map(|(t, _)| t.as_str())
    }

    /// Re-indents the XML being edited, as the Format button does.
    pub fn format_preview(&mut self, ctx: &egui::Context) {
        self.apply(Action::FormatPreview, ctx);
    }

    /// Saves the edited preview, as Ctrl+S does.
    pub fn save_preview(&mut self, ctx: &egui::Context) {
        self.apply(Action::SavePreview, ctx);
    }


    /// Textures of the previewed dictionary, and the selected one.
    pub fn preview_textures(&self) -> Option<(Vec<String>, usize)> {
        let view = self.preview.as_ref()?.textures.as_ref()?;
        Some((view.dict.textures.iter().map(|t| t.name.clone()).collect(), view.selected))
    }

    pub fn edit_texture(&mut self, edit: TextureEdit, ctx: &egui::Context) {
        self.apply(Action::EditTexture(edit), ctx);
    }

    /// The details line of the preview panel.
    pub fn preview_info(&self) -> Option<&str> {
        self.preview.as_ref().map(|p| p.info.as_str())
    }

    /// Opens a help window (or closes it with `None`), as the menus do.
    pub fn show_info(&mut self, info: Option<Info>, ctx: &egui::Context) {
        self.apply(Action::ShowInfo(info), ctx);
    }

    pub fn previewing(&self) -> Option<&str> {
        self.preview.as_ref().map(|p| p.name.as_str())
    }

    /// Closes the preview, and drops a load that would open one.
    pub(crate) fn clear_preview(&mut self) {
        self.preview = None;
        self.preview_task = None;
    }

    /// Makes the views of a preview read in the background, and shows it.
    pub(crate) fn show_loaded(&mut self, loaded: Loaded) {
        let Loaded { source, name, mut info, content, error, select } = loaded;
        if let Some(e) = error {
            self.status = Status::Error(e);
        }
        let (mut text, mut textures, mut model, mut model_source, mut audio, mut hex) = (None, None, None, None, None, None);
        let (mut codec, mut syntax) = (Codec::Plain, Syntax::for_file(&name));
        match content {
            Content::Text { text: t, codec: c, syntax: s } => (text, codec, syntax) = (Some((t.clone(), t)), c, s),
            Content::Textures(dict) => {
                let mut view = TextureView::new(dict);
                add_info(&mut info, view.summary());
                if let Some(i) = select.as_ref().and_then(|s| view.dict.textures.iter().position(|t| t.name.eq_ignore_ascii_case(s))) {
                    view.select(i);
                }
                textures = Some(view);
            }
            Content::Model(drawables, source) => {
                let view = ModelView::new(drawables);
                add_info(&mut info, view.summary());
                model = Some(view);
                model_source = source;
            }
            Content::Audio(sounds) => {
                let mut view = AudioView::new(sounds);
                add_info(&mut info, view.summary());
                if let Some(id) = select.as_ref().and_then(|s| u32::from_str_radix(s, 16).ok()) {
                    view.select_id(id);
                }
                audio = Some(view);
            }
            Content::Hex(data, total) => {
                let view = HexView::new(data, total);
                add_info(&mut info, view.summary());
                hex = Some(view);
            }
            Content::Nothing => {}
        }
        self.preview = Some(Preview { source, name, syntax, info, text, codec, textures, model, model_source, audio, hex, find: None });
    }

    pub(crate) fn preview_dirty(&self) -> bool {
        self.preview.as_ref().and_then(|p| p.text.as_ref()).is_some_and(|(text, saved)| text != saved)
    }

    /// Whether `action` would close the preview and lose its edits.
    pub(crate) fn discards_preview(&self, action: &Action) -> bool {
        let Some(p) = &self.preview else { return false };
        let here = self.browser.as_ref().map(|b| self.original_of(&b.location));
        match action {
            Action::Quit | Action::ClosePreview | Action::SelectGame(_) | Action::PickGame => true,
            Action::Preview(name) | Action::Enter(name) => *name != p.name,
            Action::Go(location) => Some(self.original_of(location)) != here,
            Action::Reveal(path) => path.parent().map(|d| Location::Folder(d.to_path_buf())) != here,
            Action::Back => !self.back.is_empty(),
            Action::Forward => !self.forward.is_empty(),
            Action::Delete => self.confirm_delete.as_ref().is_some_and(|names| names.contains(&p.name)),
            Action::Rename { from, .. } => *from == p.name,
            // Files of the mods folder move or go: the preview is closed.
            Action::DeleteCopies(_)
            | Action::ToggleMod(..)
            | Action::HuntStart
            | Action::HuntAnswer(_)
            | Action::HuntStop
            | Action::HuntInside(_)
            | Action::RestoreSnapshot(..) => true,
            _ => false,
        }
    }

    pub(crate) fn preview_ui(&mut self, ui: &mut egui::Ui, actions: &mut Vec<Action>) {
        let busy = self.busy();
        let mods = self.game.as_ref().map(|g| g.mods_dir());
        let settings = &self.settings;
        let wrap = settings.wrap_text;
        let Some(p) = &mut self.preview else { return };
        let in_mods = mods.is_some_and(|mods| match &p.source {
            PreviewSource::Archive(path) => path.disk.starts_with(&mods),
            PreviewSource::Disk(path) => path.starts_with(&mods),
        });
        let editable = matches!(p.source, PreviewSource::Archive(_)) && !matches!(p.codec, Codec::Summary | Codec::Decoded(_));
        let dirty = p.text.as_ref().is_some_and(|(text, saved)| text != saved);
        let height = crate::widgets::bar_height(ui);
        let has_text = p.text.is_some();
        let can_format = editable && has_text && p.syntax == Syntax::Xml;
        // Labels while they fit with the name, else icons alone (names on hover).
        const SEARCH: &str = "🔍 Search";
        const WRAP: &str = "↩ Wrap";
        const FORMAT: &str = "⚙ Format";
        const SAVE: &str = "💾 Save";
        const COMPARE: &str = "⬌ Compare with original";
        let padding = 2.0 * ui.ctx().global_style().spacing.button_padding.x;
        let width_of = |ui: &egui::Ui, text: &str| egui::WidgetText::from(text).into_galley(ui, Some(egui::TextWrapMode::Extend), f32::INFINITY, egui::TextStyle::Button).size().x + padding;
        let shown: Vec<&str> = [(has_text, SEARCH), (can_format, FORMAT), (editable && has_text, SAVE), (in_mods, COMPARE)].into_iter().filter(|(on, _)| *on).map(|(_, t)| t).collect();
        let spacing = ui.spacing().item_spacing.x;
        let needed = height + shown.iter().map(|t| width_of(ui, t) + spacing).sum::<f32>() + spacing + 110.0;
        // Wrap gives up its name first, then the others theirs.
        let wrap_room = |label: bool| if !has_text { 0.0 } else if label { width_of(ui, WRAP) + spacing } else { height + spacing };
        let compact = needed + wrap_room(false) > ui.available_width();
        let wrap_compact = needed + wrap_room(true) > ui.available_width();
        let mut toggle_find = false;
        ui.horizontal(|ui| {
            ui.set_min_height(height);
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if crate::widgets::bar_button(ui, egui::Button::new("✖"), height).on_hover_text("Close the preview").clicked() {
                    actions.push(Action::ClosePreview);
                }
                let button = |label: &str| {
                    let text = if compact { label.split_once(' ').map_or(label, |(icon, _)| icon) } else { label };
                    egui::Button::new(text)
                };
                let min = if compact { height } else { 0.0 };
                if let Some((text, saved)) = &p.text
                    && editable
                {
                    let enabled = text != saved && !busy;
                    let response = ui.add_enabled_ui(enabled, |ui| crate::widgets::bar_button(ui, button(SAVE), min)).inner;
                    if response.on_hover_text("Save (Ctrl+S)").clicked() {
                        actions.push(Action::SavePreview);
                    }
                }
                if let Some((text, _)) = &p.text
                    && can_format
                {
                    let tidy = highlight::is_tidy(ui.ctx(), text);
                    let hint = "Format: indent the lines by the XML structure and drop blank lines between tags (only whitespace changes); save to keep it";
                    let enabled = !tidy && !busy;
                    let response = ui.add_enabled_ui(enabled, |ui| crate::widgets::bar_button(ui, button(FORMAT), min)).inner;
                    if response.on_hover_text(hint).on_disabled_hover_text(if tidy { "Already indented" } else { hint }).clicked() {
                        actions.push(Action::FormatPreview);
                    }
                }
                if has_text && crate::widgets::bar_button(ui, button(SEARCH).selected(p.find.is_some()), min).on_hover_text("Search in the file (Ctrl+F)").clicked() {
                    toggle_find = true;
                }
                if has_text && crate::widgets::bar_button(ui, egui::Button::new(if wrap_compact { "↩" } else { WRAP }).selected(wrap), if wrap_compact { height } else { 0.0 }).on_hover_text("Wrap long lines instead of scrolling them sideways (also in View)").clicked() {
                    actions.push(Action::Settings(Settings { wrap_text: !wrap, ..settings.clone() }));
                }
                if in_mods {
                    let response = ui.add_enabled_ui(!busy && !dirty, |ui| crate::widgets::bar_button(ui, button(COMPARE), min)).inner;
                    let waits = if dirty { "Save first: the comparison reads the saved file" } else { "Wait for the current operation to finish" };
                    if response.on_hover_text("Compare this file with the game's original (nothing is changed)").on_disabled_hover_text(waits).clicked() {
                        actions.push(Action::CompareWithOriginal);
                    }
                }
                // The name takes the room left, shortened if need be.
                ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
                    let title = RichText::new(if dirty { format!("{} *", p.name) } else { p.name.clone() }).strong();
                    let title = if dirty { title.color(theme::modded(ui.visuals().dark_mode)) } else { title };
                    ui.add(egui::Label::new(title).truncate()).on_hover_text(if dirty { format!("{} (unsaved changes)", p.name) } else { p.name.clone() });
                });
            });
        });
        if toggle_find {
            p.find = if p.find.is_some() { None } else { Some(Find::new()) };
        }
        // The search bar.
        let mut close_find = false;
        if let (Some(find), Some((text, _))) = (p.find.as_mut(), p.text.as_ref()) {
            find.refresh(text);
            ui.horizontal(|ui| {
                ui.set_min_height(height);
                let controls = 3.0 * (height + spacing) + 90.0;
                let field = ui.add(
                    crate::widgets::single_line(&mut find.query)
                        .hint_text("Find in file")
                        .desired_width((ui.available_width() - controls).max(80.0))
                        .min_size(egui::vec2(0.0, height))
                        .align(egui::Align2::LEFT_CENTER),
                );
                if find.focus {
                    field.request_focus();
                    find.focus = false;
                }
                if field.changed() {
                    find.current = 0;
                    find.jump = true;
                    find.refresh(text);
                }
                let (enter, shift, escape) = ui.input(|i| (i.key_pressed(egui::Key::Enter), i.modifiers.shift, i.key_pressed(egui::Key::Escape)));
                if field.lost_focus() && enter {
                    find.step(!shift);
                    field.request_focus();
                }
                // The field gives up the keyboard on Esc itself, in the same frame.
                if (field.has_focus() || field.lost_focus()) && escape {
                    close_find = true;
                }
                let count = if find.query.is_empty() {
                    String::new()
                } else if find.matches.is_empty() {
                    "No match".to_string()
                } else {
                    format!("{} of {}", find.current + 1, find.matches.len())
                };
                ui.label(RichText::new(count).weak());
                let some = !find.matches.is_empty();
                ui.add_enabled_ui(some, |ui| {
                    if crate::widgets::bar_button(ui, egui::Button::new("⏶"), height).on_hover_text("Previous match (Shift+Enter)").clicked() {
                        find.step(false);
                    }
                    if crate::widgets::bar_button(ui, egui::Button::new("⏷"), height).on_hover_text("Next match (Enter)").clicked() {
                        find.step(true);
                    }
                });
                if crate::widgets::bar_button(ui, egui::Button::new("✖"), height).on_hover_text("Close the search (Esc)").clicked() {
                    close_find = true;
                }
            });
        }
        if close_find {
            p.find = None;
        }
        if !p.info.is_empty() {
            let info = ui.label(RichText::new(&p.info).weak());
            if matches!(p.codec, Codec::Decoded(_)) {
                info.on_hover_text("Only UTF-8 files are edited: saving this one would change its encoding. Text that is neither UTF-8 nor UTF-16 is read as Windows-1252, which garbles other code pages such as Cyrillic");
            }
        }
        ui.separator();
        match &mut p.text {
            Some((text, _)) => {
                let syntax = p.syntax;
                let font = egui::TextStyle::Monospace.resolve(ui.style());
                let lines = text.bytes().filter(|b| *b == b'\n').count() + 1;
                let digit = ui.fonts_mut(|f| f.glyph_width(&font, '0'));
                // The line numbers sit in the editor's left margin: room for at least two digits, so the text does not move when a file being edited reaches its tenth line, plus a digit's width on each side of the rule.
                let gutter = digit * (lines.to_string().len().max(2) + 2) as f32;
                let margin = egui::Margin::from(ui.spacing().button_padding) + egui::Margin { left: gutter.ceil() as i8, ..egui::Margin::ZERO };
                // Bring the match into view: its line to the middle, and its column in sight.
                let mut scroll = None;
                if let Some(find) = p.find.as_mut().filter(|f| f.jump) {
                    find.jump = false;
                    if let Some(m) = find.matches.get(find.current) {
                        let (row, glyph) = ui.fonts_mut(|f| (f.row_height(&font), f.glyph_width(&font, 'M')));
                        let before = &text[..m.start];
                        let line = before.bytes().filter(|b| *b == b'\n').count();
                        // The end of the match and a few columns after it; egui draws a tab four spaces wide.
                        let start = before.rfind('\n').map_or(0, |i| i + 1);
                        let end = text[start..m.end].chars().map(|c| if c == '\t' { 4 } else { 1 }).sum::<usize>();
                        let y = (line as f32 * row - ui.available_height() / 2.0).max(0.0);
                        let x = if wrap { 0.0 } else { ((end as f32 + 4.0) * glyph + gutter - ui.available_width()).max(0.0) };
                        scroll = Some((x, y));
                    }
                }
                let marks = p.find.as_ref().filter(|f| !f.matches.is_empty());
                let mut layouter = |ui: &egui::Ui, buf: &dyn egui::TextBuffer, wrap_width: f32| {
                    let mut job = match marks {
                        Some(f) => highlight::layout_marked(ui, buf.as_str(), syntax, &f.matches, f.current),
                        None => highlight::layout(ui, buf.as_str(), syntax),
                    };
                    // Wrapped, a line breaks wherever its row is full, even inside a word: at a word boundary an indented XML line would break after its indent, leaving a row that looks blank. Unwrapped, a long line scrolls sideways.
                    (job.wrap.max_width, job.wrap.break_anywhere) = if wrap { (wrap_width, true) } else { (f32::INFINITY, false) };
                    ui.fonts_mut(|f| f.layout_job(job))
                };
                let mut area = egui::ScrollArea::both().auto_shrink(false);
                if let Some((x, y)) = scroll {
                    area = area.vertical_scroll_offset(y).horizontal_scroll_offset(x);
                }
                let edited = area
                    .show(ui, |ui| {
                        let output = egui::TextEdit::multiline(text).code_editor().interactive(editable).desired_width(f32::INFINITY).margin(margin).layouter(&mut layouter).show(ui);
                        line_numbers(ui, &output, &font, digit);
                        output.response.changed()
                    })
                    .inner;
                if edited && let Some(find) = &mut p.find {
                    find.stale = true;
                }
            }
            None => match &mut p.textures {
                Some(view) => match view.ui(ui, busy, editable) {
                    Some(Request::Export(export)) => actions.push(Action::ExportTextures(export, None)),
                    Some(Request::Replace(texture)) => actions.push(Action::PickTexture(Some(texture))),
                    Some(Request::Add) => actions.push(Action::PickTexture(None)),
                    Some(Request::ReplaceMany { folder }) => actions.push(Action::PickTextureBatch { folder }),
                    Some(Request::Rename(name)) => actions.push(Action::AskTexture(TextureEdit::Rename { from: name.clone(), to: name })),
                    Some(Request::Remove(name)) => actions.push(Action::AskTexture(TextureEdit::Remove(name))),
                    None => {}
                },
                None => {
                    if let Some(view) = &mut p.model {
                        if p.model_source.is_some() {
                            let button = ui.add_enabled(!busy, egui::Button::new("⬇ Export as XML…"));
                            if button.on_hover_text("Write CodeWalker XML (for Sollumz or CodeWalker) and the model's textures as DDS into a folder").clicked() {
                                actions.push(Action::ExportModel(None));
                            }
                        }
                        view.ui(ui);
                    } else if let Some(view) = &mut p.audio {
                        if let Some(request) = view.ui(ui, busy, editable) {
                            actions.push(match request {
                                AudioRequest::Replace(id) => Action::ReplaceSound(id, None),
                                request => Action::ExportSounds(request, None),
                            });
                        }
                    } else if let Some(view) = &p.hex {
                        view.ui(ui);
                    } else {
                        let ext = extension(&p.name);
                        let kind = if ext.is_empty() { "this file type".to_string() } else { format!(".{} files", ext.to_ascii_lowercase()) };
                        ui.vertical_centered(|ui| {
                            ui.add_space((ui.available_height() / 2.0 - 40.0).max(0.0));
                            ui.label(RichText::new("🚫").size(32.0).weak());
                            ui.label(RichText::new(format!("No preview for {kind}")).size(crate::widgets::section_size(ui)).strong());
                            ui.label(RichText::new("Extract the file to open it with another program.").weak());
                        });
                    }
                }
            },
        }
    }

}

/// Reads and parses a file for its preview (on a worker thread).
pub(crate) fn load_preview(req: PreviewRequest) -> Loaded {
    std::thread::sleep(req.delay);
    let name = &req.name;
    // Only what the file list does not say: its type and size are there.
    let mut info = String::new();
    // The size of a large file on disk of which only the start is read, for the hex view.
    let mut partial = None;
    let (source, data) = match &req.location {
        Location::Folder(dir) => {
            let path = dir.join(name);
            let data = match std::fs::metadata(&path) {
                Ok(m) if m.len() as usize <= MAX_TEXT || binary_preview(name) => std::fs::read(&path).map_err(|e| e.to_string()),
                Ok(m) => {
                    partial = Some(m.len());
                    read_start(&path, hex_view::MAX_HEX).map_err(|e| e.to_string())
                }
                Err(_) => Ok(Vec::new()),
            };
            add_info(&mut info, "read-only");
            (PreviewSource::Disk(path), data)
        }
        Location::Archive(a) => {
            let path = a.join(name);
            let data = path.read(req.keys.as_deref()).map_err(|e| e.to_string());
            (PreviewSource::Archive(path), data)
        }
    };
    let ext = extension(name).to_ascii_lowercase();
    let fail = |e: paleto_formats::Error| (Content::Nothing, Some(format!("{name}: {e}")));
    let text = |text: String, codec: Codec, syntax: Syntax| Content::Text { text, codec, syntax };
    let (content, error) = match data {
        // Only its start was read: nothing but the hex view can show that.
        Ok(data) if partial.is_some() => (Content::Hex(data, partial), None),
        Ok(data) if is_ytd(name) => TextureDictionary::parse(&data).map_or_else(fail, |dict| (Content::Textures(dict), None)),
        Ok(data) if matches!(ext.as_str(), "ydr" | "yft" | "ydd") => {
            let (names, dictionaries): (Vec<_>, Vec<_>) = sibling_textures(&req).into_iter().unzip();
            match paleto_formats::drawable::parse(&data, &ext, &dictionaries) {
                Ok(drawables) => (Content::Model(drawables, Some(Arc::new(ModelSource { data, dictionaries, names }))), None),
                Err(e) => fail(e),
            }
        }
        Ok(data) if ext == "ybn" => match paleto_formats::bounds::parse(&data) {
            Ok(drawables) => (Content::Model(drawables, Some(Arc::new(ModelSource { data, dictionaries: Vec::new(), names: Vec::new() }))), None),
            Err(e) => fail(e),
        },
        Ok(data) if ext == "ynv" => paleto_formats::navmesh::parse(&data).map_or_else(fail, |drawables| (Content::Model(drawables, None), None)),
        Ok(data) if ext == "ycd" => match paleto_formats::clips::to_text(&data) {
            Ok(summary) => {
                add_info(&mut info, "animation clips, a summary (read-only)");
                (text(summary, Codec::Summary, Syntax::Plain), None)
            }
            Err(e) => fail(e),
        },
        Ok(data) if ext == "awc" => {
            let key = req.keys.as_ref().and_then(|k| k.awc);
            paleto_formats::awc::parse(&data, key.as_ref()).map_or_else(fail, |sounds| (Content::Audio(sounds), None))
        }
        Ok(data) if ext == "gxt2" => match paleto_formats::gxt2::parse(&data) {
            Ok(entries) => {
                add_info(&mut info, format!("{} texts, shown as 0xHASH = text", entries.len()));
                (text(paleto_formats::gxt2::to_text(&entries), Codec::Gxt2, Syntax::for_file(name)), None)
            }
            Err(e) => fail(e),
        },
        Ok(data) if MetaFile::is_meta(&data) => match MetaFile::parse(&data) {
            Ok(meta) => {
                add_info(&mut info, format!("{}, shown as XML", meta.kind()));
                (text(meta.to_xml(), Codec::Meta(Arc::new(meta)), Syntax::Xml), None)
            }
            Err(e) => fail(e),
        },
        Ok(data) => match as_text(&data) {
            Some((t, None)) => (text(t, Codec::Plain, Syntax::for_file(name)), None),
            Some((t, Some(encoding))) => {
                // A file on disk is read-only already, and says so.
                if matches!(source, PreviewSource::Archive(_)) {
                    add_info(&mut info, "read-only");
                }
                add_info(&mut info, encoding);
                (text(t, Codec::Decoded(encoding), Syntax::for_file(name)), None)
            }
            None => (Content::Hex(data, None), None),
        },
        Err(e) => (Content::Nothing, Some(e)),
    };
    Loaded { source, name: req.name.clone(), info, content, error, select: req.select.clone() }
}

/// The texture dictionaries a model draws from: those of its name next to
/// it, then the ones its dictionary inherits from (up to vehshare.ytd).
/// Tuning parts (in "<vehicle>_mods.rpf") use their vehicle's. A dictionary
/// is `name.ytd`, `name+hi.ytd` (vehicles) or `name+hifr.ytd` (tuning parts).
/// Each comes with the name of its file.
fn sibling_textures(req: &PreviewRequest) -> Vec<(String, TextureDictionary)> {
    let model = req.name.as_str();
    let stem = model.rsplit_once('.').map_or(model, |(s, _)| s).to_ascii_lowercase();
    let read_here = |name: &str| match &req.location {
        Location::Folder(dir) => std::fs::read(dir.join(name)).ok(),
        Location::Archive(a) => a.join(name).read(req.keys.as_deref()).ok(),
    };
    let here = |name: &str| req.rows.iter().find(|r| r.eq_ignore_ascii_case(&format!("{name}.ytd"))).cloned();
    let mut names = vec![stem.clone(), format!("{stem}+hi"), format!("{stem}+hifr")];
    if let Location::Archive(a) = &req.location {
        let archive = a.inner.iter().rev().chain(a.disk.file_name().map(|n| n.to_str().unwrap_or_default().to_string()).iter()).find(|p| p.to_ascii_lowercase().ends_with("_mods.rpf")).cloned();
        if let Some(vehicle) = archive.map(|n| n.to_ascii_lowercase().trim_end_matches("_mods.rpf").to_string()) {
            names.extend([vehicle.clone(), format!("{vehicle}+hi")]);
        }
    }
    // The model's own dictionaries come from next to it; shared ones from
    // where the game loads them last (a DLC may patch them), else next to it.
    let own = names.len();
    for name in names.clone() {
        for parent in req.shared.parents_of(&name) {
            if !names.contains(&parent) {
                names.push(parent);
            }
        }
    }
    let shared = |name: &str| req.shared.place(name).and_then(|p| p.read(req.keys.as_deref()).ok()).map(|data| (data, format!("{name}.ytd")));
    let local = |name: &str| here(name).and_then(|file| Some((read_here(&file)?, file)));
    names
        .iter()
        .enumerate()
        .filter_map(|(i, name)| {
            let found = if i < own { local(name).or_else(|| shared(name)) } else { shared(name).or_else(|| local(name)) };
            let (data, file) = found?;
            Some((file, TextureDictionary::parse(&data).ok()?))
        })
        .collect()
}

/// Every folder under `root`; `None` once cancelled. `delay` slows each folder down, for tests.
pub(crate) fn subfolders(root: &Path, cancel: &Cancel, delay: std::time::Duration) -> Option<Vec<PathBuf>> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        if cancel.is_set() {
            return None;
        }
        std::thread::sleep(delay);
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() && !entry.file_name().to_string_lossy().starts_with('.') {
                out.push(path.clone());
                stack.push(path);
            }
        }
    }
    Some(out)
}

/// Draws the number of each line beside its first row, in the editor's left margin: a wrapped line has one number. The numbers end `gap` before a vertical rule, which is `gap` before the text. They stay in place when the text scrolls sideways, over a background that hides the text sliding under them.
fn line_numbers(ui: &egui::Ui, output: &egui::text_edit::TextEditOutput, font: &egui::FontId, gap: f32) {
    let (clip, visuals, painter) = (ui.clip_rect(), ui.visuals(), ui.painter());
    let frame = output.response.rect;
    let left = frame.left().max(clip.left());
    let margin = output.galley_pos.x - frame.left();
    let rule = left + margin - gap;
    // Inside the frame's outline, which is 1 point wide focused or not.
    let inside = frame.shrink(1.0).y_range();
    // Half a point of slack: at a fractional scale the frame can sit a fraction of a pixel left of the view without being scrolled.
    if frame.left() + 0.5 < clip.left() {
        painter.rect_filled(egui::Rect::from_x_y_ranges(left..=rule, inside), 0.0, visuals.text_edit_bg_color());
        // The frame's own left edge has scrolled away with the text.
        let stroke = if output.response.has_focus() { visuals.selection.stroke } else { ui.style().interact(&output.response.response).bg_stroke };
        painter.vline(left + stroke.width / 2.0, inside, stroke);
    }
    painter.vline(rule, inside, visuals.widgets.noninteractive.bg_stroke);
    let (mut line, mut starts) = (1, true);
    for row in &output.galley.rows {
        let rect = row.rect().translate(output.galley_pos.to_vec2());
        if starts && rect.bottom() >= clip.top() && rect.top() <= clip.bottom() {
            painter.text(egui::pos2(rule - gap, rect.top()), egui::Align2::RIGHT_TOP, line.to_string(), font.clone(), visuals.weak_text_color());
        }
        starts = row.ends_with_newline;
        line += usize::from(row.ends_with_newline);
    }
    // egui scrolls the caret into the view, but the numbers cover its left edge: when a key or an edit moves the caret, scroll it clear of them. The pointer puts it where the user is looking, as in egui.
    if let Some(range) = output.cursor_range.filter(|_| output.response.has_focus()) {
        let key = output.response.id.with("caret");
        // The caret after the last frame's pointer handling; `cursor_range` is this frame's before it, so the two differ only when a key moved it.
        let before = ui.data(|d| d.get_temp::<egui::text::CCursorRange>(key));
        if let Some(after) = output.state.cursor.char_range() {
            ui.data_mut(|d| d.insert_temp(key, after));
        }
        if before != Some(range) || output.response.changed() {
            let caret = output.galley.pos_from_cursor(range.primary).translate(output.galley_pos.to_vec2());
            ui.scroll_to_rect(caret.with_min_x(caret.min.x - margin), None);
        }
    }
}

/// Binary files with a preview of their own, read whatever their size.
fn binary_preview(name: &str) -> bool {
    matches!(extension(name).as_str(), "YTD" | "YDR" | "YFT" | "YDD" | "YBN" | "YNV" | "YCD" | "AWC" | "GXT2" | "YMT" | "YTYP" | "YMAP" | "PSO")
}

/// The text of a file and, when it is not UTF-8, the encoding it was read in: UTF-16 with a byte order mark (what Windows Notepad writes), or Windows-1252, assumed for other bytes that are not valid UTF-8. None for a file over MAX_TEXT, one with a NUL in its first 4096 bytes, or a decoded one with control characters.
fn as_text(data: &[u8]) -> Option<(String, Option<&'static str>)> {
    if data.len() > MAX_TEXT {
        return None;
    }
    let utf16 = |rest: &[u8], unit: fn([u8; 2]) -> u16| {
        let (pairs, odd) = rest.as_chunks::<2>();
        let units: Vec<u16> = pairs.iter().map(|pair| unit(*pair)).collect();
        let text = String::from_utf16(&units).ok().filter(|_| odd.is_empty())?;
        (!text.chars().any(control)).then_some((text, Some("UTF-16")))
    };
    match data {
        [0xFF, 0xFE, rest @ ..] => return utf16(rest, u16::from_le_bytes),
        [0xFE, 0xFF, rest @ ..] => return utf16(rest, u16::from_be_bytes),
        _ => {}
    }
    let data = data.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(data);
    if data.iter().take(4096).any(|&b| b == 0) {
        return None;
    }
    match std::str::from_utf8(data) {
        Ok(text) => Some((text.to_string(), None)),
        Err(_) => windows_1252(data).filter(|text| !text.chars().any(control)).map(|text| (text, Some("Windows-1252"))),
    }
}

/// A control character a text file does not contain: any below space except tab, line feed, form feed and carriage return.
fn control(c: char) -> bool {
    c < ' ' && !matches!(c, '\t' | '\n' | '\x0C' | '\r')
}

/// Decodes Windows-1252 bytes; None if one of the five bytes the code page leaves undefined is present.
fn windows_1252(data: &[u8]) -> Option<String> {
    // 0x80 to 0x9F: the characters Windows-1252 puts there, 0 for the undefined 0x81, 0x8D, 0x8F, 0x90 and 0x9D. Every other byte equals its Unicode code point.
    const HIGH: [u16; 32] = [
        0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0,
        0, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
    ];
    data.iter()
        .map(|&b| match b {
            0x80..=0x9F => char::from_u32(u32::from(HIGH[usize::from(b - 0x80)])).filter(|c| *c != '\0'),
            _ => Some(char::from(b)),
        })
        .collect()
}

/// The first `limit` bytes of a file.
fn read_start(path: &Path, limit: usize) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    let mut data = Vec::with_capacity(limit);
    std::fs::File::open(path)?.take(limit as u64).read_to_end(&mut data)?;
    Ok(data)
}

pub(crate) fn load_icon(ctx: &egui::Context, png: &[u8]) -> Option<egui::TextureHandle> {
    // A package's picture is small; a bigger one (or one that claims to be) is not decoded.
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(1024);
    limits.max_image_height = Some(1024);
    limits.max_alloc = Some(64 << 20);
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(png), image::ImageFormat::Png);
    reader.limits(limits);
    let img = reader.decode().ok()?.to_rgba8();
    let size = [img.width() as usize, img.height() as usize];
    let color = egui::ColorImage::from_rgba_unmultiplied(size, img.as_raw());
    Some(ctx.load_texture("package-icon", color, Default::default()))
}

/// A screenshot of a super package: decoded within bigger limits than an icon, then shrunk so that no side is over `max_side`
/// (the texture stays small).
pub(crate) fn load_picture(ctx: &egui::Context, name: &str, png: &[u8], max_side: u32) -> Option<egui::TextureHandle> {
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(4096);
    limits.max_image_height = Some(4096);
    limits.max_alloc = Some(192 << 20);
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(png), image::ImageFormat::Png);
    reader.limits(limits);
    let mut img = reader.decode().ok()?;
    if img.width() > max_side || img.height() > max_side {
        img = img.resize(max_side, max_side, image::imageops::FilterType::Triangle);
    }
    let img = img.to_rgba8();
    let size = [img.width() as usize, img.height() as usize];
    let color = egui::ColorImage::from_rgba_unmultiplied(size, img.as_raw());
    Some(ctx.load_texture(name, color, egui::TextureOptions::LINEAR))
}

pub(crate) fn extension(name: &str) -> String {
    name.rsplit_once('.').map(|(_, e)| e.to_ascii_uppercase()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_is_read_in_utf8_utf16_and_windows_1252() {
        assert_eq!(as_text(b"[a]\r\nk=v\n"), Some(("[a]\r\nk=v\n".to_string(), None)));
        assert_eq!(as_text("\u{FEFF}é".as_bytes()), Some(("é".to_string(), None)));
        let le: Vec<u8> = [0xFF, 0xFE].into_iter().chain("[Menü]\r\n".encode_utf16().flat_map(u16::to_le_bytes)).collect();
        assert_eq!(as_text(&le), Some(("[Menü]\r\n".to_string(), Some("UTF-16"))));
        let be: Vec<u8> = [0xFE, 0xFF].into_iter().chain("k=€".encode_utf16().flat_map(u16::to_be_bytes)).collect();
        assert_eq!(as_text(&be), Some(("k=€".to_string(), Some("UTF-16"))));
        assert_eq!(as_text(b"Idioma=Espa\xF1ol \x80 \x93ok\x94\r\n"), Some(("Idioma=Español € “ok”\r\n".to_string(), Some("Windows-1252"))));
        // The 27 characters of 0x80 to 0x9F, as Python's cp1252 codec decodes them.
        let high = b"\x80\x82\x83\x84\x85\x86\x87\x88\x89\x8A\x8B\x8C\x8E\x91\x92\x93\x94\x95\x96\x97\x98\x99\x9A\x9B\x9C\x9E\x9F";
        let expected = "\u{20AC}\u{201A}\u{0192}\u{201E}\u{2026}\u{2020}\u{2021}\u{02C6}\u{2030}\u{0160}\u{2039}\u{0152}\u{017D}\u{2018}\u{2019}\u{201C}\u{201D}\u{2022}\u{2013}\u{2014}\u{02DC}\u{2122}\u{0161}\u{203A}\u{0153}\u{017E}\u{0178}";
        assert_eq!(windows_1252(high).as_deref(), Some(expected));
    }

    #[test]
    fn bytes_that_are_not_text_stay_hex() {
        assert_eq!(as_text(b"abc\0def"), None, "a NUL");
        assert_eq!(as_text(b"\xE9\x01\x02"), None, "control bytes in what is not UTF-8");
        assert_eq!(as_text(b"caf\xE9 \x81"), None, "a byte Windows-1252 leaves undefined");
        assert_eq!(as_text(&[0xFF, 0xFE, b'a', 0, b'b']), None, "UTF-16 of an odd length");
        assert_eq!(as_text(&[0xFF, 0xFE, 0x00, 0xD8]), None, "an unpaired surrogate");
        assert_eq!(as_text(&[0xFF, 0xFE, 0x07, 0x00]), None, "a control character in UTF-16");
    }

    #[test]
    fn a_tuning_part_reads_its_hifr_dictionary() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("car_blower_a+hifr.ytd"), include_bytes!("../tests/data/probe.ytd")).unwrap();
        let req = PreviewRequest {
            name: "car_blower_a.yft".into(),
            location: Location::Folder(dir.path().to_path_buf()),
            rows: vec!["car_blower_a.yft".into(), "car_blower_a+hifr.ytd".into()],
            keys: None,
            shared: Arc::default(),
            select: None,
            delay: std::time::Duration::ZERO,
        };
        let found = sibling_textures(&req);
        assert!(found.iter().flat_map(|(_, d)| &d.textures).any(|t| t.name == "red_probe"));
        assert_eq!(found.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(), ["car_blower_a+hifr.ytd"]);
    }
}
