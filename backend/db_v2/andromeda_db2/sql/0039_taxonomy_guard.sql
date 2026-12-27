-- The owner-only SECURITY DEFINER triggers open and close a transient
-- assembly marker. Application roles must never see or change it directly,
-- even if someone grants table privileges in a future migration.
ALTER TABLE cls.taxonomy_build ENABLE ROW LEVEL SECURITY;
