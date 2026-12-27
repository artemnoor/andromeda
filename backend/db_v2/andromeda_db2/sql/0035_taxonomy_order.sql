-- Consumers read an entire version in ordinal order, including nested
-- categories. Keep gaps and positions in other versions. Never silently
-- renumber a published hierarchy (or a draft with an outstanding receipt).
ALTER TABLE cls.taxonomy_category
    ADD CONSTRAINT taxonomy_position UNIQUE (taxonomy_version_id, ordinal);
