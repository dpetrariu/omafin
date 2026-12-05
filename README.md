# Omafin

Your [Jellyfin](https://jellyfin.org) films and shows in a native Omarchy window. Omafin follows the active Omarchy theme, is keyboard-first, and lives in the shell like [Omamail](https://github.com/huacnlee/omamail) and [Omamich](https://github.com/dpetrariu/omamich): a service that keeps running, a bar icon, and a window you summon. Its layout and flow follow [Fladder](https://github.com/DonutWare/Fladder), the Jellyfin client most often praised for a simple, good-looking UI.

![Omafin's home: Sintel in progress as the banner, then Continue watching and Next up](docs/images/home.webp)

| | |
|---|---|
| ![A film's page: Spring, with Play, watched, favourite, download and mpv](docs/images/film.webp) | ![A show's page: Caminandes, with its episodes](docs/images/show.webp) |
| ![The Movies library as a grid of posters](docs/images/library.webp) | |

<sub>The library in these screenshots is the Blender Foundation's open movies (CC BY), served by Omafin's test server; see [the picture credits](docs/images/CREDITS.md).</sub>

## What it does

- **Home** opens on what you are watching: a banner for the film or episode in progress (h and l step through them), then **Continue watching**, **Next up**, and **Recently added** in each library. It refreshes every two minutes while open, and after you watch something.
- **Libraries** as they are on your server, each a grid you can sort (name, date added, release date, rating, runtime, last watched, random) and filter (not watched, in progress, watched, favourites, genre). The same grid serves collections, favourites, genres and a person's films.
- **Details pages**: the backdrop with the title's logo, year, rating, runtime and when it would end, genres, the story, and one row of actions — **Play** (or **Resume S1 · E3**, with how far you got drawn into the button), play from the start, watched, favourite, play in mpv, the trailer, more. Pick the version (when Jellyfin groups several files of one film, such as a 1080p and a 4K HDR copy), the audio and the subtitle track before you start; Play, mpv and the download all use the version you picked. A show plays the episode that comes next for you, and lists its episodes season by season, then seasons, cast and similar titles.
- **Search** across films, shows, episodes, collections and people.
- **The player**, in the window: keyboard-first (Space, J/L, arrows, F, M, Esc, as on most players), seeks that add up, **Skip intro / recap / credits** from Jellyfin's media segments (or skip them on their own), **Up next** with a countdown as the credits start, chapter marks and trickplay thumbnails on the timeline, audio, subtitle, quality and speed pickers, and an "Ends at" clock. Text subtitles are drawn by the window. Every video plays from its original file: Omafin never asks the server to transcode unless you allow it (Settings → Playback → "Let the server convert videos"), so a modest server is never loaded down. Picture subtitles (PGS, DVD), which the window cannot draw, then open in mpv. With converting allowed, the server can burn them in instead, lower the quality to fit a slow link, or fix a file the window cannot play.
- **mpv** in one key (m on any title, Shift+M while playing): for 4K HDR, Dolby Vision, TrueHD and picture subtitles straight from the file. Omafin drives mpv over its control socket and reports progress for it, so resume points and watched marks still reach Jellyfin. Settings can make mpv the player for everything. **Pop out** (o while playing, or *Play popped out* on any card) carries on in mpv in a small window pinned above everything, shaped like the film (no black bars), in the top-right corner where Omarchy puts picture-in-picture.
- **Downloads**: the ⬇ button beside Play (or `Shift+D`) downloads the original file into `~/Videos/Omafin` (Movies/ and Shows/Series/Season NN/), with its pictures, cast, text subtitles and details saved beside it in `.omafin` folders. Those folders, and `~/Videos/Omafin` when Omafin creates it, are open only to you (a folder you pick in Settings keeps its own permissions), and your watch history is never saved there. The button fills as a ring with the percentage, the status bar shows speed and time left, and it turns into a bin when done; deleting asks first and moves the files to the desktop trash. Files of your own are never replaced or trashed: a title whose folder or file name is already taken gets a name of its own, and deleting a download leaves anything you added to its folder. A show's page offers *Download Season N*. **Downloaded** (below Favourites) lists them like any library, and a downloaded title always plays from its file, with its subtitles, chapters and skip markers. With the server out of reach, Home points there, and downloaded films, shows and episodes still open with their details, pictures and cast; where you stopped is kept and sent to Jellyfin when it is back (unless you watched it elsewhere since). Downloads survive everything: a dropped connection, sleep, closing the window or restarting resume where they stopped; a file changed on the server is fetched again; space is checked before starting; a folder deleted in the file manager simply leaves Downloaded (a deleted video alone shows as removed, to download again), and downloads on an unplugged drive wait for it rather than being forgotten. Nothing is ever transcoded for a download.
- **Watched, favourite and Continue watching** marks from any card (w, f, or the menu), each with Undo — undoing "watched" puts back where you were.
- **Your place everywhere**: playback is reported to Jellyfin as you watch, so you can stop here and resume on the TV.
- **Back and Forward** through the pages you visited (Alt+Left/Right, mouse buttons), a phone-width layout with tabs at the bottom, and a focus mode (F11) for the player.

## Install

You need [Omarchy](https://omarchy.org) 4 or later and a Jellyfin server (10.9 or newer; tested against 12.2). mpv is optional (`sudo pacman -S mpv`).

<!-- install:begin -->
These lines install Omafin 0.1.10. They download the installer from one exact commit, check it against its checksum, and run it only if it matches:

```bash
curl -fsSL -o omafin-install.sh https://raw.githubusercontent.com/dpetrariu/omafin/c74bf0e0620a267509274db81f70c5a1152e5d71/install.sh
echo "a238b324e758102cce55c5eefb095783f23a55dc1f5ce0a08ffbd2b2cc40c8fa  omafin-install.sh" | sha256sum --check \
  && OMAFIN_COMMIT=c74bf0e0620a267509274db81f70c5a1152e5d71 bash omafin-install.sh
```

Prefer to look first? Clone that same commit and run the installer from the checkout, which then installs from that folder:

```bash
git clone https://github.com/dpetrariu/omafin.git
cd omafin
git checkout --detach c74bf0e0620a267509274db81f70c5a1152e5d71
./install.sh
```
<!-- install:end -->

The installer checks out that commit into `~/.local/share/omafin-plugin`, downloads the backend built for your machine (x86_64 or ARM), adds the plugin to Omarchy with its bar icon, and restarts the shell. The backend is used only if it matches the checksums committed in this repository, both the archive's and the binary's inside it; if none can be installed, the installer stops and says so. An update puts the whole new version together in a folder of its own and swaps it in only once it is complete, so one that stops, for whatever reason, leaves the version you had exactly as it was. The plugin's folder is the installer's own and the old one is removed whole on an update, so keep nothing of yours in it; one the installer can see is not as it left it (edited or added files, commits of your own) is not replaced: the installer says so and stops. Nothing is compiled and no package is installed unless you run it with `--build`, which builds the backend from source and installs a C compiler and Rust if they are missing (pacman then asks for your password). The one case apart: `./install.sh` run inside a checkout whose backend you built there yourself builds it again, with the tools already on the computer and without installing any.

With Omarchy's plugin manager instead, `omarchy plugin add https://github.com/dpetrariu/omafin.git --enable` works too: the first time the shell loads the plugin, Omafin downloads its backend by itself (at most 64 MiB and five minutes; anything larger or slower is dropped before it is checked).

On every start Omafin compares its backend with the committed checksum before running it. A backend that does not match, whether an older version or a file from somewhere else, is not run; the pinned build is downloaded in its place. (The one exception is a backend you built on this computer, with `install.sh --build` or `make install`: that is noted as your own build and runs as it is.) The check has to succeed to count: if the checksums cannot be read or compared, nothing is run.

Either way Omafin adds its entry to the app launcher, and its icon, when the shell starts: `omafin.desktop` and `omafin.svg` under `~/.local/share`. If files of your own already have those names, or you edited the ones Omafin put there, they are left as they are: Omafin updates and removes only files it wrote that have not changed since. After `omarchy plugin remove`, delete the two by hand; `scripts/uninstall.sh` does it for you.

### First start

Click the film icon in the bar and enter your Jellyfin address (for example `http://192.168.1.10:8096`). If the server has **Quick Connect** on, Omafin shows a six-digit code: in Jellyfin on your phone or in a browser, open your profile → **Quick Connect** and enter it. Otherwise, sign in with your user name and password. The session is kept in your keyring (on a computer without one, in a file only you can read under `~/.config/omafin`); your password is not stored.

To open Omafin from the keyboard, add a binding to `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + SHIFT + J", "Omafin", "omarchy shell shell toggle dpetrariu.omafin '{}'")
```

### Update and uninstall

To update, run the install lines again, taken from the newest README: each release has its own, naming its commit. If you installed with `omarchy plugin add`, use `omarchy plugin update dpetrariu.omafin`; the new backend is downloaded the next time the shell loads the plugin. To remove it:

```bash
~/.local/share/omafin-plugin/scripts/uninstall.sh          # keeps your settings
~/.local/share/omafin-plugin/scripts/uninstall.sh --purge  # also removes settings, cache and the saved session
```

Nothing on the server is touched either way.

## Keys

Press `?` in the window for the full sheet. Browsing: `h j k l` move, `enter` open, `p` play, `Shift+P` from the start, `m` play in mpv, `w` watched, `f` favourite, `.` more, `/` or `Ctrl+K` search, `Alt+1…0` sidebar sections, `Ctrl+,` settings. Playing: `Space`/`k` pause, `←`/`j` back 10 s, `→`/`l` forward 30 s, `↑ ↓` volume, `m` mute, `s` skip intro or credits, `t` subtitles, `a` audio, `Shift+N` next episode, `PgUp`/`PgDn` chapters, `f` full window, `Shift+M` continue in mpv, `o` pop out, `Esc` close.

Scripts and keybindings can move around (never mark, play or change anything) over IPC: `omarchy-shell shell call dpetrariu.omafin navigate next`, `… navigate go:Movies`, `… navigate search:dune`.

## Development

```bash
make test        # Rust unit tests, the backend against a mock Jellyfin, the window off-screen, the release download, UI logic
make install     # rebuild bin/omafin
./install.sh     # link this checkout into Omarchy (first time), then: omarchy restart shell after UI edits
```

The README's screenshots are taken off-screen against the mock server, serving the Blender open movies with their real pictures from Wikimedia Commons (licences checked, credits written):

```bash
python3 tools/showcase/fetch.py ~/.cache/omafin-showcase
python3 tools/showcase/screenshots.py target/debug/omafin ~/.cache/omafin-showcase docs/images
```

See `CLAUDE.md` for the working agreements and `docs/ARCHITECTURE.md` for how the pieces fit.

## Credits and licence

Omafin's layout and flow follow [Fladder](https://github.com/DonutWare/Fladder) (GPL-3.0), and its structure and interface principles follow [Omamail](https://github.com/huacnlee/omamail) (MIT). Omafin is licensed under the GNU General Public License v3.0 or later.

The icon (`ui/assets/icon.svg`, its launcher version on a tile in `setup/omafin-app.svg`, and the mark in `ui/lib/Mark.js`) combines the `movie-open-outline` glyph from [Material Design Icons](https://pictogrammers.com/library/mdi/) (Apache-2.0) with the [Jellyfin logo](https://github.com/jellyfin/jellyfin-ux) (CC BY-SA 4.0, by the Jellyfin contributors); as an adaptation of the logo, the icon is shared under CC BY-SA 4.0. Not affiliated with Jellyfin.
