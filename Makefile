DESTDIR    ?= ~
SHELL       = /bin/bash
PYTHON      = python3.13

DOCKER_PSQL = postgres-debian13
DB_DUMP     = maya/data/vector-db.dump
DB_STAMP    = maya/data/vector-db.stamp
DB_INPUTS   = maya/data/literature/indexes/health_rag.build.json \
              maya/data/literature/indexes/health_rag_chunks.jsonl

PKG_NAME    = $(shell grep "^Package:" debian/control | awk '{print $$2}')
PKG_VER     = $(shell ian name|rev|cut -d"-" -f2|rev)
ARTIFACT    = $(PKG_NAME)-$(PKG_VER).mender

export PYTHONPATH=$(shell pwd)


all: help

help:
	@echo "Workflow to build the Debian package (with prebuilt vector DB):"
	@echo "  1. make setup-venv              # Create Python 3.13 venv (CPU-only torch)"
	@echo "  2. make run-postgresql          # Start PostgreSQL+pgvector in Docker (terminal 1)"
	@echo "  3. make vectorize-sources       # Build embeddings from PDFs into PostgreSQL (terminal 2)"
	@echo "  4. make create-postgresql-dump  # Export DB to $(DB_DUMP)"
	@echo "  5. make package                 # Build the .deb package (requires non-empty dump)"
	@echo "  6. make artifact                # (Optional) Wrap .deb into a Mender artifact"
	@echo ""
	@echo "Other targets:"
	@echo "  setup-venv-gpu                  # Create Python 3.13 venv with CUDA torch (for faster local indexing)"
	@echo "  load-postgresql-dump            # Restore $(DB_DUMP) into running Docker PostgreSQL"
	@echo "  run-supervisor                  # Run MAYA locally from venv"
	@echo "  clean                           # Remove generated artifacts and Python caches"

install:
	install -d $(DESTDIR)/etc
	install -m 640 .env.example $(DESTDIR)/etc/rgu-agent.env
	install -d -m 700 $(DESTDIR)/etc/rgu-agent
	install -m 600 deployment/mirror/session.json $(DESTDIR)/etc/rgu-agent/
	install -m 600 deployment/mirror/biomarkers.json $(DESTDIR)/etc/rgu-agent/
	install -m 600 deployment/mirror/exercise.json $(DESTDIR)/etc/rgu-agent/
	install -m 600 config/client-rgu.json.example $(DESTDIR)/etc/rgu-agent/client-rgu.json

TORCH_INDEX ?= https://download.pytorch.org/whl/cpu
CUDA_INDEX  ?= https://download.pytorch.org/whl/cu128

setup-venv:
	$(PYTHON) -m venv venv
	source venv/bin/activate && \
	pip install pip --upgrade && \
	pip install --index-url $(TORCH_INDEX) torch && \
	pip install . && \
	pip install -r requirements.txt

setup-venv-gpu:
	$(MAKE) setup-venv TORCH_INDEX=$(CUDA_INDEX)

run-postgresql:
	docker run -it --rm \
		--name $(DOCKER_PSQL) \
		-p 5432:5432 \
		-e POSTGRES_USER=postgres \
		-e POSTGRES_PASSWORD=postgres \
		-e POSTGRES_DB=maya \
		pgvector/pgvector:pg17

MAYA_DB_URI ?= postgresql://postgres:postgres@localhost:5432/maya?sslmode=disable

vectorize-sources:
	MAYA_DB_URI="$(MAYA_DB_URI)" venv/bin/python3 -m maya.cli.build_index

create-postgresql-dump:
	@docker exec $(DOCKER_PSQL) \
		pg_dump -U postgres -F c maya > $(DB_DUMP).tmp \
		&& mv $(DB_DUMP).tmp $(DB_DUMP) \
		&& sha256sum $(DB_INPUTS) > $(DB_STAMP) \
		|| (rm -f $(DB_DUMP).tmp; exit 1)

load-postgresql-dump:
	docker exec -i $(DOCKER_PSQL) dropdb -U postgres --if-exists maya
	docker exec -i $(DOCKER_PSQL) createdb -U postgres maya
	docker exec -i $(DOCKER_PSQL) \
		pg_restore -U postgres -d maya < $(DB_DUMP)

run-supervisor:
	venv/bin/python3 -W ignore -m maya.framework.supervisor.run_with_vad

package:
	@test -s $(DB_DUMP) || (echo "ERROR: $(DB_DUMP) is missing or empty. Run 'make run-postgresql', 'make vectorize-sources' and 'make create-postgresql-dump' first." >&2; exit 1)
	@if [ -f $(DB_STAMP) ]; then \
		sha256sum -c --status $(DB_STAMP) || echo "WARNING: literature index changed since $(DB_DUMP) was created. Consider rebuilding it." >&2; \
	else \
		echo "WARNING: $(DB_STAMP) not found; cannot verify whether $(DB_DUMP) matches current literature index." >&2; \
	fi
	ian build -cf

artifact: DEB ?= ../$(PKG_NAME)_*.deb
artifact:
	mender-artifact write module-image \
		-n "$(PKG_NAME)-$(PKG_VER)" \
		-o $(ARTIFACT) \
		-t x86_64 \
		--software-name $(PKG_NAME) \
		--software-version "$(PKG_VER)" \
		-T apt -f $(DEB)
	mender-artifact read $(ARTIFACT)

.PHONY: all help clean package artifact install setup-venv setup-venv-gpu run-postgresql vectorize-sources create-postgresql-dump load-postgresql-dump run-supervisor
clean:
	$(RM) -f *.mender
	find -name '*.pyc' -print -delete
	find -name __pycache__ -print -delete
