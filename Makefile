PYTHON ?= python
NPM ?= npm
WEB_DIR ?= web

# Version de l'artefact de release (#218) : le tag exact s'il existe, sinon le
# commit courant. Aucune archive ne fige « latest » : `VERSION` porte cette
# valeur. Surchargez avec `make release-archive RELEASE_VERSION=0.2.0`.
RELEASE_VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null | sed 's/^v//')

.PHONY: generate test web web-deps web-check web-test e2e release-archive release-verify install-e2e install-check

generate:
	$(PYTHON) protocol/proto/generate.py

test:
	$(PYTHON) -m pytest

# Dépendances du front : `npm ci` seulement quand `node_modules` manque, pour
# que `make web` reste rapide après une première installation.
web-deps:
	@cd $(WEB_DIR) && if [ ! -d node_modules ]; then $(NPM) ci; fi

# Build de la SPA servi par la Console (`web/dist`). Jamais committé.
web: web-deps
	cd $(WEB_DIR) && $(NPM) run build

web-check: web-deps
	cd $(WEB_DIR) && $(NPM) run typecheck

web-test: web-deps
	cd $(WEB_DIR) && $(NPM) test

# Parcours navigateur de bout en bout (#179) : le build réel de la SPA est servi
# par le serveur du seam partagé, avec un faux modèle et aucun secret réel. Le
# serveur tourne dans un répertoire temporaire, sur des ports éphémères, et un
# superviseur le relance à la même adresse après chaque sortie propre.
# Chromium : le système est utilisé s'il existe ; sinon, lancez une fois
# `cd web && npx playwright install chromium`.
e2e: generate web
	cd $(WEB_DIR) && ATHENA_E2E_PYTHON=$(PYTHON) $(NPM) run test:e2e

# Artefact de release autonome (#218). Le build est long (torch CPU, modèle) :
# il tourne sur tag ou à la demande, jamais à chaque PR. Voir
# `packaging/README.md`. `release-verify` vérifie une archive déjà construite
# dans un conteneur Debian propre.
release-archive:
	bash packaging/build-release.sh --version "$(RELEASE_VERSION)" --out dist

release-verify:
	bash packaging/verify-archive.sh --archive dist/athena-linux-x86_64.tar.gz

# Harnais d'installation en conteneur systemd jetable (#219). Il exige une
# archive de release réelle (`dist/…` ou `--archive`) et refuse de faire un
# faux succès si elle manque. Voir `e2e/install/README.md`.
install-e2e:
	python3 e2e/install/run.py

# Contrôles légers de l'installateur, sans Docker : syntaxe Bash, compilation
# du driver Python, tests statiques sourcés et shellcheck quand il est présent.
install-check:
	bash -n install.sh
	bash -n e2e/install/run-in-container.sh
	$(PYTHON) -m py_compile e2e/install/run.py
	$(PYTHON) -m pytest e2e/install/tests packaging/tests
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck install.sh e2e/install/run-in-container.sh; \
	else \
		echo "shellcheck absent : contrôle syntaxique seulement"; \
	fi
