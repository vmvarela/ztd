ALTER TABLE work_items ADD COLUMN external_ref TEXT
    CHECK (external_ref IS NULL OR CASE
        WHEN json_valid(external_ref) THEN json_type(external_ref) = 'object'
        ELSE 0
    END);
