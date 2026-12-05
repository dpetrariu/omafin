# Omafin — build the backend and install the plugin for development.
CARGO ?= cargo
BIN := bin/omafin

.PHONY: build install link test test-rust test-backend test-downloads test-ui test-fetch test-install test-launcher lint clean

build:
	$(CARGO) build --release --locked

# The plugin runs bin/omafin from its own folder. A build made here is not
# one of the releases pinned in backend.sha256, so its checksum is noted beside
# it: the plugin runs a backend only if it is a pinned one or matches that note.
# Both are made beside their names and renamed into place, the old note going
# first: stopped anywhere, what is left is a backend with its own note or one
# with none (which the plugin does not run), never one with another's note.
install: build
	mkdir -p bin
	install -m 755 target/release/omafin bin/.backend.new
	sha256sum < bin/.backend.new | cut -d' ' -f1 > bin/.built-here.new
	grep -qx '[0-9a-f]\{64\}' bin/.built-here.new
	rm -f bin/.built-here
	mv -fT bin/.backend.new $(BIN)
	mv -fT bin/.built-here.new bin/.built-here

# Point Omarchy at this checkout and enable the plugin (bar widget, service, window).
link: install
	./scripts/link-plugin.sh

test: test-rust test-backend test-downloads test-ui test-fetch test-install test-launcher lint

test-rust:
	$(CARGO) test --locked

# The real backend against tests/mock_jellyfin.py: sign-in, library, marks,
# playback negotiation, the media proxy, reports and the mpv handoff.
test-backend:
	$(CARGO) build --locked
	python3 tests/backend_e2e.py target/debug/omafin

# Downloads against the mock: whole files, dropped connections, restarts,
# files changed on the server, pause/cancel, deleted files, trash, seasons.
test-downloads:
	$(CARGO) build --locked
	python3 tests/downloads_e2e.py target/debug/omafin

# Drives the real window off-screen (QT_QPA_PLATFORM=offscreen) against the
# seeded mock. Set OMAFIN_UI_SHOTS=/some/dir to keep the screenshots.
test-ui:
	$(CARGO) build --locked
	python3 tests/ui_e2e.py target/debug/omafin

# A plugin without a backend downloads and verifies one from a local stand-in release.
test-fetch:
	$(CARGO) build --locked
	python3 tests/fetch_e2e.py target/debug/omafin

# install.sh as the README runs it, against a local stand-in for GitHub: no
# build and no sudo unless asked. Also checks the README's install lines.
test-install:
	$(CARGO) build --locked
	python3 tests/install_e2e.py target/debug/omafin

# The launcher entry: written once, and never over a file that is not ours.
test-launcher:
	python3 tests/launcher_e2e.py

lint:
	@for f in $$(find ui -name '*.qml'); do /usr/lib/qt6/bin/qmllint -I /usr/lib/qt6/qml $$f >/dev/null 2>&1 || true; done
	@node --version >/dev/null 2>&1 && node tests/ui_logic.js || echo "node not found; skipping UI logic tests"

clean:
	rm -rf target bin
