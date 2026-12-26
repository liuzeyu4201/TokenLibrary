package store

import "context"

// Keep the v1 baseline fingerprint unchanged, so existing libraries can open.
// Additive, transactional feature migrations are recorded independently.
func (s *Store) ensureFeatures(ctx context.Context) error {
	tx, err := s.Pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if _, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(847301592)`); err != nil {
		return err
	}
	if _, err = tx.Exec(ctx, `
		CREATE TABLE IF NOT EXISTS app_migrations(version TEXT PRIMARY KEY, applied_at TIMESTAMPTZ NOT NULL DEFAULT now());
		ALTER TABLE objects ADD COLUMN IF NOT EXISTS metadata JSONB NOT NULL DEFAULT '{}'::jsonb;
		ALTER TABLE sync_snapshot_items ADD COLUMN IF NOT EXISTS ordinal BIGINT;
		CREATE INDEX IF NOT EXISTS sync_snapshot_items_page ON sync_snapshot_items(snapshot_id,ordinal);
		INSERT INTO app_migrations(version) VALUES ('v2-library-sync') ON CONFLICT DO NOTHING;
	`); err != nil {
		return err
	}
	// Annotation identity belongs to a document. Recovery/import copies preserve
	// annotation IDs (also embedded in PDF /NM), so a global ID key rejects a
	// legitimate copy. Keep existing rows and frozen operation payloads intact.
	if _, err = tx.Exec(ctx, `
		DO $migration$
		DECLARE key_name text; key_columns text[];
		BEGIN
			SELECT c.conname, ARRAY(
				SELECT a.attname::text FROM unnest(c.conkey) WITH ORDINALITY k(attnum, position)
				JOIN pg_attribute a ON a.attrelid=c.conrelid AND a.attnum=k.attnum
				ORDER BY k.position
			) INTO key_name, key_columns
			FROM pg_constraint c WHERE c.conrelid='annotations'::regclass AND c.contype='p';
			IF key_columns = ARRAY['id']::text[] THEN
				EXECUTE format('ALTER TABLE annotations DROP CONSTRAINT %I', key_name);
				ALTER TABLE annotations ADD CONSTRAINT annotations_pkey PRIMARY KEY(document_id,id);
			ELSIF key_columns IS DISTINCT FROM ARRAY['document_id','id']::text[] THEN
				RAISE EXCEPTION 'unexpected annotations primary key: %', key_columns;
			END IF;
		END $migration$;
		INSERT INTO app_migrations(version) VALUES ('v3-document-annotation-identity') ON CONFLICT DO NOTHING;
	`); err != nil {
		return err
	}
	if _, err = tx.Exec(ctx, `
		CREATE INDEX IF NOT EXISTS blob_refs_owner_kind_id ON blob_refs(owner_kind, owner_id);
		CREATE INDEX IF NOT EXISTS blob_refs_owner_id ON blob_refs(owner_id);
		CREATE INDEX IF NOT EXISTS tombstones_library_purge_seq ON tombstones(library_id, purge_seq);
		CREATE INDEX IF NOT EXISTS documents_pdf_blob ON documents(pdf_blob_id) WHERE pdf_blob_id IS NOT NULL;
		CREATE INDEX IF NOT EXISTS annotations_pdf_blob ON annotations(pdf_blob_id) WHERE pdf_blob_id IS NOT NULL;
		CREATE INDEX IF NOT EXISTS uploads_blob ON uploads(blob_id);
		CREATE INDEX IF NOT EXISTS blobs_gc ON blobs(library_id, unreferenced_at) WHERE unreferenced_at IS NOT NULL OR state='deleting';
		CREATE INDEX IF NOT EXISTS operations_object ON operations(object_id) WHERE object_id IS NOT NULL;
		CREATE INDEX IF NOT EXISTS revisions_object ON revisions(object_id);
		CREATE INDEX IF NOT EXISTS sync_snapshot_items_item ON sync_snapshot_items(item_id);
		INSERT INTO app_migrations(version) VALUES ('v4-performance-indexes') ON CONFLICT DO NOTHING;
	`); err != nil {
		return err
	}
	// Keep existing original-file references and the baseline fingerprint intact.
	if _, err = tx.Exec(ctx, `
		DO $migration$
		BEGIN
			IF NOT EXISTS (SELECT 1 FROM app_migrations WHERE version='v5-epub') THEN
				ALTER TABLE objects DROP CONSTRAINT objects_kind_check;
				ALTER TABLE objects ADD CONSTRAINT objects_kind_check CHECK (kind IN ('folder','md','pdf','epub'));
				INSERT INTO app_migrations(version) VALUES ('v5-epub');
			END IF;
		END $migration$;
	`); err != nil {
		return err
	}
	if _, err = tx.Exec(ctx, `
		CREATE TABLE IF NOT EXISTS external_sources (
			id UUID PRIMARY KEY,
			library_id UUID NOT NULL REFERENCES libraries(id),
			kind TEXT NOT NULL CHECK (kind IN ('opds', 'arxiv')),
			name TEXT NOT NULL,
			base_url TEXT NOT NULL,
			enabled BOOLEAN NOT NULL DEFAULT TRUE,
			builtin BOOLEAN NOT NULL DEFAULT FALSE,
			auth_type TEXT NOT NULL DEFAULT 'none' CHECK (auth_type IN ('none', 'basic', 'bearer')),
			auth_ciphertext BYTEA,
			options JSONB NOT NULL DEFAULT '{}'::jsonb,
			created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
			updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
		);
		CREATE INDEX IF NOT EXISTS external_sources_library ON external_sources(library_id, builtin DESC, created_at ASC);

		CREATE TABLE IF NOT EXISTS external_downloads (
			id UUID PRIMARY KEY,
			library_id UUID NOT NULL REFERENCES libraries(id),
			epoch UUID NOT NULL,
			source_id UUID REFERENCES external_sources(id) ON DELETE SET NULL,
			source_kind TEXT NOT NULL,
			source_name TEXT NOT NULL DEFAULT '',
			external_id TEXT NOT NULL,
			idempotency_key UUID,
			format TEXT NOT NULL CHECK (format IN ('pdf', 'epub')),
			download_url TEXT NOT NULL,
			filename TEXT NOT NULL,
			target_parent_id UUID NOT NULL,
			put_in_inbox BOOLEAN NOT NULL DEFAULT TRUE,
			metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
			state TEXT NOT NULL CHECK (state IN ('queued', 'downloading', 'validating', 'importing', 'completed', 'failed', 'cancelled')),
			bytes_downloaded BIGINT NOT NULL DEFAULT 0,
			total_bytes BIGINT,
			sha256 BYTEA,
			blob_id UUID,
			object_id UUID,
			error_code TEXT,
			error_message TEXT,
			retryable BOOLEAN NOT NULL DEFAULT FALSE,
			created_by_device_id UUID,
			created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
			updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
			completed_at TIMESTAMPTZ
		);
		CREATE INDEX IF NOT EXISTS external_downloads_library_state ON external_downloads(library_id, state, created_at DESC);
		CREATE INDEX IF NOT EXISTS external_downloads_library_created ON external_downloads(library_id, created_at DESC);
		CREATE UNIQUE INDEX IF NOT EXISTS external_downloads_idem ON external_downloads(library_id, epoch, idempotency_key) WHERE idempotency_key IS NOT NULL;
		INSERT INTO app_migrations(version) VALUES ('v6-external-sources') ON CONFLICT DO NOTHING;
	`); err != nil {
		return err
	}
	if _, err = tx.Exec(ctx, `
        CREATE TABLE IF NOT EXISTS personal_spaces (
            id UUID PRIMARY KEY, library_id UUID NOT NULL REFERENCES libraries(id),
            epoch UUID NOT NULL, seq BIGINT NOT NULL DEFAULT 0,
            invitation BYTEA, expires_at TIMESTAMPTZ
        );
        CREATE TABLE IF NOT EXISTS personal_devices (
            space UUID NOT NULL REFERENCES personal_spaces(id) ON DELETE CASCADE,
            device UUID NOT NULL, credential BYTEA NOT NULL, revoked BOOLEAN NOT NULL DEFAULT false,
            PRIMARY KEY(space, device)
        );
        CREATE TABLE IF NOT EXISTS personal_changes (
            space UUID NOT NULL REFERENCES personal_spaces(id) ON DELETE CASCADE,
            seq BIGINT NOT NULL, operation UUID NOT NULL, sealed BYTEA NOT NULL,
            PRIMARY KEY(space, seq), UNIQUE(space, operation)
        );
        ALTER TABLE personal_spaces ADD COLUMN IF NOT EXISTS wrapped BYTEA;
        ALTER TABLE personal_devices ADD COLUMN IF NOT EXISTS wrapped BYTEA;
        INSERT INTO app_migrations(version) VALUES ('v7-personal-spaces') ON CONFLICT DO NOTHING;
    `); err != nil {
		return err
	}
	return tx.Commit(ctx)
}
