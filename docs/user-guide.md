# User guide

How to browse the game files and change them with the desktop app. For installing mods and keeping them working, see [mods.md](mods.md) and [troubleshooting.md](troubleshooting.md).

- [The window](#the-window)
- [What the colours mean](#what-the-colours-mean)
- [Browsing](#browsing)
- [Editing archives](#editing-archives)
- [Files and folders outside archives](#files-and-folders-outside-archives)
- [Text and XML files](#text-and-xml-files)
- [Binary metadata and text tables](#binary-metadata-and-text-tables)
- [Textures](#textures)
- [3D models](#3d-models)
- [Audio](#audio)
- [Other files](#other-files)
- [Keyboard and mouse](#keyboard-and-mouse)
- [Hash generator](#hash-generator)
- [Favorites and recent locations](#favorites-and-recent-locations)
- [Appearance](#appearance)
- [Menus at a glance](#menus-at-a-glance)

## The window

![The game folder](../screenshots/game-folder.png)

The window cannot be made smaller than 720 × 420 (interface units, so the minimum grows with **Text and icon size**): below that the side tree (160), the file list (300) and the preview (240) would not all fit.

- **Menu bar**: File, Game, Tools, View and Help. The filter box sits in the middle. At the right end, **Install package…** is the one place for `.oiv` and `.oivs` packages and add-on packs (`dlc.rpf`), with **Prefix tweaks…** beside it (the game's Wine prefix, for ScriptHookVDotNet mods; see [mods.md](mods.md#scripthookvdotnet-mods-net-on-linux)). Neither has a menu entry. [Menus at a glance](#menus-at-a-glance) lists what each menu holds.
- **Location bar**: back, forward and up buttons, then the path as clickable parts. Inside the mods copy of an archive, the path shows **MODS**, and **Show original** at the right end shows the game's own archive instead (marked **ORIGINAL**; **Show mods copy** goes back). This lasts until you leave that archive.
- **Side tree**: the game folder. Click a name to open it (a row is a click target across the whole panel width), its arrow to expand it. **Expand all** and **Collapse all** are above it. **View → Side tree** hides it when you want the room for the file list.
- **File list**: the open folder or archive folder, with its toolbar (add, new folder, rename, extract, delete). Click a column header to sort by it, and again to reverse the order; the headers are buttons, reachable with **Tab** and activated with **Enter** or **Space**. Long names, types and sizes end in an ellipsis and show the full text on hover.
- **Preview panel**: opens on the right when you select a file: text, XML, textures, models or sounds, and any other file as hex. A file is read without blocking the window; one that takes long shows **Loading…** above the previous preview until it is ready.
- **Status bar**: what is running and the result of the last operation on the left. One operation runs at a time: starting another one, or switching game, is refused until it is done, and closing the window while one runs asks for a second close, since it would stop halfway. Work that only reads shows **✖ Cancel** beside it: **Expand all**, and a folder, archive or preview that takes long to read (the list or the preview says so meanwhile, and the place shown stays until it is ready). Operations that change files have none: each runs as one change to the game, and if it is stopped halfway (the app closed or killed, a crash) the next change to that game undoes it first ([Troubleshooting](troubleshooting.md#one-change-at-a-time-and-interrupted-changes)). On the right: how many items the folder holds and what is selected (with its size), the files of the mods folder made for Legacy on the Enhanced edition (until they are converted; click the count to see them), and the edition (the game folder on hover).

Paleto Modkit finds the games installed in your Steam libraries. **Game → Choose the game folder…** picks any other install (the folder holding `GTA5.exe` or `GTA5_Enhanced.exe`). Both editions are supported; the status bar says which one is open.

## What the colours mean

| Cue | Meaning |
| :--- | :--- |
| **Orange name with ↪** | **Modded**: a game archive or file with a copy in the `mods/` folder, which the game loads instead. Opening the archive shows that copy (the path shows **MODS**), so you see what the game actually loads. |
| **Orange name** | Inside a mods copy: a file that differs from the game's, or is not in it; hover over it to see which. |
| **Plain name** | **Original**: an untouched game file. **Show original** in the location bar shows one archive's original; **View → Show original files (ignore mods folder)** shows the originals everywhere, ignoring the mods folder. |
| **Icon colour** | **File type**: folders, archives, textures, models, maps, audio, executables and text each have their own colour. **View → Coloured icons** turns them off. |

## Comparing with the original

Selecting a file of the mods folder (inside a mods copy of an archive, or a loose one) shows **⬌ Compare with original** in the preview's toolbar. It opens a window that compares the file with the game's own, read-only. The window has its own header with a close button (**✖**); **Esc** closes it too, unless a dialog is open or a text field has focus. It opens in the middle of the app window and moves by dragging its header.

| File | How it is compared |
| :--- | :--- |
| Text | Line by line, **Unified** or **Side by side**, with three unchanged lines around each change, and a `-` (removed) or `+` (added) beside the line number in both views; a difference only in line endings is said so |
| XML, and binary metadata shown as XML | The same, once the formatting is set aside (indentation, attribute order, the declaration): a file only formatted differently is reported as having the same content. Text inside an element counts. Names one side knows and the other shows as a hash are shared first |
| Anything else (`.ycd` too) | Sizes, SHA-256, and the stretches that differ; **Previous** and **Next** show each in the two files side by side, byte by byte |

A file the game has no original of (one the mods add, or an add-on pack's) is reported as added. Files over 256 MiB are compared by size and stored bytes only. The command line does the same: `paleto diff` ([cli.md](cli.md#archives)).

## Browsing

Double-click an archive (`.rpf`), or select it and press **Enter**, to open it like a folder. Archives inside archives open the same way, as deep as they go.

**Type to filter**: start typing anywhere and the list shows only the names that contain what you typed; the first match is selected, so **Enter** opens it. **Esc** clears the filter.

![Typing filters the list](../screenshots/4-type-to-search.png)

**File → Open archive…** opens an archive outside the game folder, for example one that came with a mod. You can also open `.rpf`, `.oiv` and `.oivs` files from your file manager.

## Editing archives

Inside an archive, the toolbar, the right-click menu and drag and drop:

- **Add files…** and **Add folder…**, or drop files and folders on the window: they are added to the open folder, replacing files with the same name. A folder keeps its structure.
- **New folder…** (Ctrl+Shift+N), **Rename…** (F2), **Delete** (Delete key).
- **Extract…**: copies the selection, folders included, to a folder you pick.

**Original game files are never modified.** The first change to an original archive copies it to the `mods/` folder (at the same place: `update/update.rpf` becomes `mods/update/update.rpf`) and changes the copy. On btrfs and XFS the copy is a reflink: instant, and taking no extra space until it differs. A copy in `mods/` that is only a link (symbolic or hard) is made a file of its own before it changes, so the change never reaches the file it pointed to. Archives you opened from outside the game folder are changed where they are. A save never writes into the archive it read: the changed archive is written next to it (on btrfs and XFS mostly as a reflink of the old one) and then takes its place, so a save that fails leaves the archive as it was. A symbolic link there is replaced by the new archive, not followed.

Names inside archives are stored in lower case, as the game expects. Scripts (`.ysc`) are stored encrypted, as the game reads them; Paleto Modkit can only write the AES encryption, so it adds scripts to AES-encrypted archives only and refuses them elsewhere.

On the Enhanced edition, files made for Legacy are noticed when you add them, and can be converted on the way; see [mods.md](mods.md#legacy-files-on-the-enhanced-edition).

## Files and folders outside archives

In the game folder itself, **New folder…**, **Rename…** and **Delete** work on the files on disk. Original game data (archives, `update/`, `x64/` and the game executables), the game's own `.dll` and `.txt` files and this tool's folders are never renamed, deleted or added to there, in any game folder you browse (not only the open one); its copy in `mods/` can be. A path through a link that leaves the game and mods folders (`mods/x64` leading to the originals, say) is refused too. Files go in one journaled change under the game's lock, so an interrupted deletion is undone by the next change; a rename never replaces what is at the new name. The `mods` folder itself (exactly that name: `MODS` and the like are refused) can be deleted or renamed too, like any folder (its files in one change, then the folder); a link, `mods` or any other you pick (even in a folder shown by its real place on another drive), is deleted or renamed itself, never what it points to. Deleting other files is permanent (there is no trash): the confirmation says so, and warns in red when the files are outside `mods/`, which Steam may have to download again (**Verify integrity of game files**). Adding and extracting only work inside archives.

On disk, a rename that only changes upper and lower case is allowed. A name already used in the folder, in any case, is not: the game does not tell them apart.

### Extracting and exporting into a game folder

**Extract…**, the exports of textures, sounds and models, the OIV package and the same commands of the [command line](cli.md) write wherever you pick. If that is inside a game folder (also one reached through a link, or by the real place of a linked `mods` folder), the files go through the same checks as every other change to a game: game data (`x64/`, `update/`, archives) only into `mods/`, never the programs, the game's own `.dll` and `.txt` files or this tool's folders, and nothing is written through a link. A refusal says why and writes nothing. The whole operation is one journaled change under the game's lock, undone if any file fails, so an interrupted extraction is cleaned up by the next change. Files are put in place one after the other: recoverable, but not atomic for a program reading the folder at that moment. Outside every game folder files are written where you pick, each made new and renamed over its name (a link or a hard link there is replaced, never written through) and a name or a link that leads into something that looks like a game is refused before anything is written below it. That is a folder holding (in any case) `GTA5.exe`, `GTA5_Enhanced.exe`, `PlayGTAV.exe`, `x64a.rpf`, `common.rpf` or `update.rpf`, or an `update` folder holding `update.rpf`, and anything below one. The checks and the lock above apply to a game that is in a Steam library, that the app has opened in this run, or whose executable is in the folder or a parent folder. Known limit: the real place of a `mods` folder linked to another drive, of a game that is none of these, is written like any other folder, without that game's lock and journal (a link in it into the originals is still refused).

## Text and XML files

Selecting a text file shows it in the preview panel, where you can edit it:

- syntax highlighting for XML (`.xml`, `.meta`) and configuration files (`.ini`, `.cfg`, `.dat`, `.ide`…);
- line numbers on the left, which stay in place while a long line scrolls sideways (by default lines do not wrap);
- **↩ Wrap** wraps long lines at the edge of the row, even inside a word, and a wrapped line keeps one number. The choice is remembered, and is also in **View → Wrap long lines in text previews**;
- **💾 Save** (Ctrl+S) writes it back into the archive (into its mods copy, for an original);
- **⚙ Format** re-indents messy XML and removes the blank lines between tags. Only whitespace changes;
- **🔍 Search** (Ctrl+F) finds text in the file, whatever its case: matches are highlighted, **Enter** goes to the next one, **Shift+Enter** to the previous one, **Esc** closes the search. It works on read-only files too.

On a narrow panel the buttons shrink to their icons (names on hover).

A text file in UTF-16 (with a byte order mark, as Windows Notepad saves it) or in Windows-1252 (the older Western European Windows encoding) is shown as text but cannot be edited, so it keeps its encoding. The line under the name says which one it is. Text that is neither UTF-8 nor UTF-16 is read as Windows-1252, so a file in another code page (Cyrillic, for one) shows wrong letters.

Leaving a file with unsaved changes asks whether to save them, discard them or stay.

## Binary metadata and text tables

`.ymap`, `.ytyp`, `.ymt` and `.pso` files (resource, PSO and RBF metadata) open as editable XML, in the same format as CodeWalker. Saving converts the XML back to the binary format.

![Binary metadata as XML](../screenshots/xml-editor.png)

Text tables (`.gxt2`) open as `0xHASH = text` lines, one per string, and are converted back the same way.

## Textures

Selecting a texture dictionary (`.ytd`) shows its textures, with their format, size and mipmaps. Textures in a format Paleto Modkit cannot read are left out, and the header says how many; such a dictionary cannot be changed. **Alpha** shows their transparency over a checkerboard. ↑/↓ move through the list, Home/End jump to the first or last texture. A cube map has a **Face** menu next to the mip one; exporting it as DDS keeps all its faces, as PNG only the first.

![Texture dictionary viewer](../screenshots/texture-viewer.png)

- **⬇ Export**: the selected texture or all of them, as DDS or PNG.
- **✏ Edit**:
  - **Replace with DDS or PNG…**: a DDS file is used as it is, with its own format and mipmaps; a PNG picture is compressed to the texture's format (BCn), with mipmaps generated when the size is a power of two.
  - **Replace from several files…** and **Replace from a folder…**: many mods ship a folder of DDS files named after the textures they replace (for example for `fxdecal.ytd`). Each file replaces the texture it is named after; files that match no texture can be added as new ones. Dropping the folder on an open dictionary does the same.
  - **Add texture…**, **Rename…**, **Remove**.

New textures from PNG pictures become BC1, or BC3 when they have transparency. The command line can pick another format; see [cli.md](cli.md#textures).

## 3D models

Selecting a model (`.ydr`, `.yft`, `.ydd`) shows it in 3D, with its textures: its own, the ones vehicles share (`vehshare.ytd`) and the parent dictionaries the game links them to, DLC packs and tuning parts included. Drag to turn it, scroll to zoom, and **Reset view** to start over. Vehicle parts and wheels are shown in place.

When a model names textures that none of those dictionaries holds, a warning above the view lists them and the surfaces that use them are drawn untextured. Some tuning parts are made so: the game has no better source for them either.

**⬇ Export as XML…** (models and collision: `.ydr`, `.ydd`, `.yft`, `.ybn`) asks for a folder and makes the model ready for CodeWalker, and for Blender with the Sollumz add-on:

| File | What it is |
| :--- | :--- |
| `name.ydr.xml` | The model as CodeWalker XML |
| `name/` | Its textures as DDS files: its own and those the viewer found in the dictionaries above, where CodeWalker and Sollumz look for them |
| `name.ydr.export.txt` | A note: where the model and each texture came from, the dictionaries searched, and the textures found nowhere (a dictionary that only a `.ytyp` names is not searched) |

The dialog that follows says what was written and what is missing, and opens the folder in the file manager, or opens the model in a program of your choice. **Open with** takes a command line, kept for next time: `{file}` stands for the `.xml` and `{dir}` for its folder (for example `kate {file}`); without them the program starts with no file. When Blender is installed and no program is set, **Use Blender** fills it in; import the `.xml` from inside Blender with Sollumz. In the Flatpak the folder opens through the desktop's portal, while starting a program needs the permission the prefix tweaks need too (`flatpak override --user --talk-name=org.freedesktop.Flatpak io.github.the_beper.PaletoModkit`); without it the dialog says so. Neither CodeWalker nor Blender is needed for the export.

[Sollumz](https://github.com/Sollumz/Sollumz) (Blender 4.0 or later) imports and exports the CodeWalker XML of `.ydr`, `.ydd`, `.yft`, `.ybn`, `.ytyp`, `.ycd` and, in part, `.ymap` files. Its documentation does not say whether it handles models of the Enhanced edition; it mentions Enhanced only for converting Legacy models with CodeWalker. The command line exports the same way: [cli.md](cli.md#models).

The same viewer shows collision (`.ybn`) and navigation meshes (`.ynv`) as plain surfaces, without textures. A clip dictionary (`.ycd`) shows a read-only summary: each clip's name or hash, kind, start, end and rate, and each animation's frames, duration and bone tracks.

![A model in the preview panel](../screenshots/archive-browser.png)

## Audio

Selecting an audio container (`.awc`) lists its sounds.

![Audio preview](../screenshots/audio-preview.png)

- **▶ Play** and **⏹ Stop**.
- **⬇ Export**: the selected sound or all of them, as WAV.
- **🔄 Replace…**: replaces the selected sound with a WAV or MP3 file, converted to the sound's format and rate. Radio songs are streams of several channels: a stereo file replaces both channels at once. On the Enhanced edition streams are MP3, one mono MP3 per channel.

## Other files

Any other binary file is shown read-only as hex: the offset, 16 bytes per row (8 while the panel is too narrow for 16), and the same bytes as text (`.` for those that are not printable). Only its first 8 MB are shown; the header says so for a larger file.

## Keyboard and mouse

| Keys | Action |
| :--- | :--- |
| Typing | Filter the open folder |
| ↑ / ↓ | Move the selection |
| Enter, double-click | Open a folder or archive, preview a file (with several selected, the one last clicked without Shift) |
| Backspace | Go up one level |
| Alt+← / Alt+→, mouse side buttons | Back / forward |
| Ctrl+click, Shift+click | Select several items |
| Ctrl+Shift+click | Add a range to the selection |
| Delete | Delete the selection |
| F2 | Rename the selected item |
| Ctrl+Shift+N | New folder |
| F5 | Read the folders again (the list also refreshes by itself after every change) |
| Ctrl+S | Save the file being edited |
| Ctrl+F | Search in the text being previewed |
| Esc | Clear the filter, close dialogs and the Compare window |
| Right click | Actions for the item |

**Help → Keyboard and mouse shortcuts** shows the same list in the app.

Dropping on the window:

- files and folders: added to the open archive folder;
- DDS or PNG files on an open texture dictionary: they replace the textures they are named after;
- an `.oiv` or `.oivs` package: opens the installer;
- a `dlc.rpf`, or a mod's folder holding one: installs it as an add-on pack (see [mods.md](mods.md#add-on-packs)).

## Hash generator

**Tools → Hash generator…** says what the names and their hashes look like, with or without a game chosen (see [the CLI's `hash` command](cli.md#hashes) for the same from a terminal):

- Write one name per line to hash it: each row shows the hash as hexadecimal, unsigned decimal and signed decimal (click one to copy). The mode picks how the game reads the name: lowercase (asset names and text labels), exact bytes (metadata names such as `CMapData`), or the 29-bit id of an audio stream.
- Write one value per line to resolve it: the names that hold the hash. The game gives no way back from a hash, so resolution is only a lookup in the built-in metadata names and the names you saved; an unknown value stays unknown, and the same hash may be held by several names.
- **Save these names** (from the paste box) and **Import a text file…** add names to the store of the app, one name per line; the CLI's `hash resolve` resolves against them too. The store is a plain-text file at `~/.local/share/paleto/names.txt`.

## Favorites and recent locations

**File → Favorites and recent locations…** keeps the places of the game you come back to: folders, `.rpf` archives and paths inside an archive (see [browsing](#browsing)). Every place is kept by its path *inside its game folder*, so an install that moved still resolves, and a place on a mods copy and on its original are one entry:

- **Add the shown place** keeps the place you are looking at, if it is of a game (the two lists open from this one window); **Forget** takes one out, and **Forget them all** empties the recents.
- The **recent locations** are kept by themselves as you visit them (newest first, 24 at most; places whose files are simply gone are taken out).
- A click reopens the place: the archive shows its mods copy when the game has one, or the original when it does not, like browsing does. The list says why an entry cannot open now (`the file is gone…`) or not yet (`cannot verify yet`, the path inside an archive of the encrypted kind, checked when the keys load); a favorite is kept even then, but nothing opens from it.

Favorites are saved with the other settings of the app and survive the restart (they are not tied to a chosen game: each pins its own game folder).

## Appearance

The **View** menu:
- **Theme**: light, dark, or the same as the desktop (followed live, also on Wayland; light when the desktop states no preference).
- **Text and icon size** (Small 0.9, Normal 1.0, Large 1.15 times the base size; everything scales) and **Density**: the row spacing and the minimum height of buttons and text fields, 20 (Compact), 24 (Normal) or 28 (Comfortable) interface units at the Normal text size.
- **Folders and files**: folders first, grouped by type, or mixed.
- **Side tree** shows or hides the tree of the game folder; **Coloured icons**; **Show all files in the side tree** (by default it shows folders and archives only); **Remember open folders** (the side tree opens as you left it); **Wrap long lines in text previews**, the same as the preview's **↩ Wrap** button.

## Menus at a glance

| Menu | Entries |
| :--- | :--- |
| **File** | Favorites and recent locations… · Open archive… · Export mods as an OIV package… · Quit |
| **Game** | The installed games (pick one) · Choose the game folder… |
| **Tools** | Hash generator… · Mods in game… · Snapshots of the mods folder… · Crash detection… · Script Hook V… |
| **View** | Theme · Text and icon size · Density · Folders and files (grouping) · Coloured icons · Side tree · Show all files in the side tree · Remember open folders · Wrap long lines in text previews · Show original files · Expand all / Collapse all folders · Refresh (F5) |
| **Help** | Getting started · Keyboard and mouse shortcuts · Online documentation · Report a problem · About |

What each one does: [mods.md](mods.md) for installing, converting and exporting; [troubleshooting.md](troubleshooting.md) for the Tools menu.
