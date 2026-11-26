-- Synthetic T3 V2 projections, shared by Mac and collector tests.
CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT, deleted_at TEXT);
CREATE TABLE orchestration_v2_projection_provider_threads (thread_id TEXT, owner_node_id TEXT, driver TEXT, payload_json TEXT);
INSERT INTO orchestration_v2_projection_threads VALUES
    ('claude', '  Fixture Claude thread  ', NULL),
    ('codex', 'Fixture Codex thread', NULL),
    ('conflict-a', 'Ambiguous thread', NULL),
    ('conflict-b', NULL, NULL),
    ('weak', 'Weak reference', NULL),
    ('child', 'Child reference', NULL),
    ('deleted', 'Deleted thread', 'fixture-date'),
    ('wrong-driver', 'Driver mismatch', NULL),
    ('blank', '  ', NULL),
    ('long', printf('%0257d', 0), NULL),
    ('control', 'Control' || char(0) || 'character', NULL),
    ('legacy', 'Legacy reference', NULL),
    ('opencode', 'Fixture OpenCode thread', NULL),
    ('oc-weak', 'Pending label', NULL),
    ('unobserved', 'Unobserved provider label', NULL);
INSERT INTO orchestration_v2_projection_provider_threads VALUES
    ('claude', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789001","strength":"strong"},"unused":"fixture-private-payload"}'),
    ('claude', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789001","strength":"strong"}}'),
    ('codex', NULL, 'codex', '{"nativeThreadRef":{"driver":"codex","nativeId":"12345678-abcd-4234-8234-123456789001","strength":"strong"}}'),
    ('conflict-a', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789002","strength":"strong"}}'),
    ('conflict-b', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789002","strength":"strong"}}'),
    ('weak', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789003","strength":"weak"}}'),
    ('child', 'fixture-child', 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789004","strength":"strong"}}'),
    ('deleted', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789005","strength":"strong"}}'),
    ('wrong-driver', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"codex","nativeId":"12345678-abcd-4234-8234-123456789006","strength":"strong"}}'),
    ('blank', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789007","strength":"strong"}}'),
    ('long', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789008","strength":"strong"}}'),
    ('control', NULL, 'claudeAgent', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"12345678-abcd-4234-8234-123456789009","strength":"strong"}}'),
    ('legacy', NULL, 'claudeAgent', '{"sessionId":"12345678-abcd-4234-8234-123456789010"}'),
    ('opencode', NULL, 'opencode', '{"nativeThreadRef":{"driver":"opencode","nativeId":"ses_fixtureAlpha123","strength":"strong"}}'),
    ('oc-weak', NULL, 'opencode', '{"nativeThreadRef":{"driver":"opencode","nativeId":"ses_pending","strength":"weak"}}'),
    ('unobserved', NULL, 'cursor', '{"nativeThreadRef":{"driver":"cursor","nativeId":"12345678-abcd-4234-8234-123456789001","strength":"strong"}}'),
    ('claude', NULL, 'claudeAgent', 'not json');
